local _, ns = ...

-- The mail reader of the ledger (SPEC 5.8 points 5 and 6). It reads the inbox with read-only calls on MAIL_SHOW and
-- MAIL_INBOX_UPDATE and keeps a snapshot. For a mail with money and no invoice it reads the mail text through
-- api.text first (that call marks the mail as read), then reads the invoice again. It adds no hook and registers
-- no restricted event. When the money tracker sees a gain in the mail context, this module matches it with a mail
-- whose money went down, and writes the sale, refund or mail money record.
local LedgerMail = {}
ns.LedgerMail = LedgerMail

local OWNER = "Flipside.LedgerMail"

-- The wait before the inbox is read again after an event (seconds). Many events come together.
LedgerMail.DEBOUNCE_SECONDS = 0.3
-- A mail whose money went down waits this long for its money change (seconds). Then a sale invoice counts alone.
LedgerMail.PENDING_SECONDS = 10
-- The days that a fingerprint stays saved.
LedgerMail.FINGERPRINT_DAYS = 31
-- The most mails that one read looks at.
LedgerMail.MAX_MAILS = 100
-- A scheduled read that takes this many milliseconds or more goes to deps.slow (SPEC 7.5). A read of many mails is
-- cut in steps of one frame each: this is the most mails whose invoice (and text) one step reads.
LedgerMail.SLOW_MS = 25
LedgerMail.READS_PER_STEP = 8

local SECONDS_PER_DAY = 86400

-- Subject kind -> name of the client global string with the subject format. A global that is missing turns
-- the kind off; the invoice type does not need it.
LedgerMail.SUBJECT_GLOBALS = {
    sold = "AUCTION_SOLD_MAIL_SUBJECT",
    expired = "AUCTION_EXPIRED_MAIL_SUBJECT",
    cancelled = "AUCTION_REMOVED_MAIL_SUBJECT",
    outbid = "AUCTION_OUTBID_MAIL_SUBJECT",
    won = "AUCTION_WON_MAIL_SUBJECT",
}

-- Events that this module listens to. It listens to nothing else.
LedgerMail.EVENTS = { "MAIL_SHOW", "MAIL_CLOSED", "MAIL_INBOX_UPDATE" }

-- The bus event after the player takes the money of one mail. The argument is the copper amount.
LedgerMail.EVENT_TAKEN = "Flipside.MailMoneyTaken"

local Mail = {}
Mail.__index = Mail

-- Returns a Lua pattern for a client format text such as "Expired: %s", or nil.
local function formatToPattern(format)
    if type(format) ~= "string" or format == "" then
        return nil
    end
    local marked = format:gsub("%%%d*%$?s", "\1")
    local escaped = marked:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0")
    return "^" .. escaped:gsub("\1", "(.+)") .. "$"
end
LedgerMail.FormatToPattern = formatToPattern

-- A hash of a text as 8 hex digits. Two seeds give a longer fingerprint.
local function hash(text, seed)
    local h = seed
    for i = 1, #text do
        h = (h * 33 + text:byte(i)) % 4294967296
    end
    return string.format("%08x", h)
end

-- Returns a whole non-negative number, or nil.
local function count(value)
    if type(value) == "number" and value >= 0 and value < math.huge and value == value then
        return math.floor(value)
    end
    return nil
end

local function text(value)
    if type(value) == "string" and value ~= "" then
        return value
    end
    return nil
end

function Mail:_Secret(value)
    return self._isSecret ~= nil and self._isSecret(value) == true
end

-- Returns true if a field of the table is a secret value.
function Mail:_AnySecret(fields)
    if fields == nil then
        return false
    end
    for _, value in pairs(fields) do
        if self:_Secret(value) then
            return true
        end
    end
    return false
end

function Mail:_Note(name, ...)
    if self._tracker and self._tracker.Note then
        self._tracker:Note(name, ...)
    end
end

-- Returns a copy of the counters.
function Mail:Stats()
    local copy = {}
    for name, value in pairs(self._stats) do
        copy[name] = value
    end
    return copy
end

-- Returns the subject kind (sold, expired, cancelled, outbid or won) and the item name in it, or nil.
function Mail:_SubjectKind(subject)
    if type(subject) ~= "string" then
        return nil
    end
    for kind, pattern in pairs(self._patterns) do
        local name = subject:match(pattern)
        if name then
            return kind, name
        end
    end
    return nil
end

-- Returns a cheap text of the header fields of all mails (no text read, no invoice read), or nil if the inbox
-- cannot be read or a field is a secret value. Two equal texts mean that the inbox did not change.
-- A header read for pass 1, the signature and the baseline. api.headerCached (one read for each MAIL_INBOX_UPDATE
-- burst, shared with the other mail readers) is used when it exists. A read that must be live (live is true) and the
-- stale checks between two steps use api.header.
function Mail:_Header(index, live)
    local api = self._api
    if live or not api.headerCached then
        return api.header(index)
    end
    return api.headerCached(index)
end

function Mail:_Signature(live)
    local api = self._api
    local total = api.numItems()
    if self:_Secret(total) or type(total) ~= "number" then
        return nil
    end
    local parts = { tostring(total) }
    for index = 1, math.min(total, LedgerMail.MAX_MAILS) do
        local header = self:_Header(index, live)
        if type(header) ~= "table" then
            parts[#parts + 1] = "-"
        else
            if self:_AnySecret(header) then
                return nil
            end
            parts[#parts + 1] = table.concat({
                tostring(header.sender), tostring(header.subject), tostring(header.money), tostring(header.itemCount),
                tostring(header.itemQuantity), tostring(header.itemLink),
            }, "\30")
        end
    end
    return table.concat(parts, "\31")
end

-- The cache key of a header: the fields that tell one mail from another.
local function headerKey(header)
    return table.concat({ tostring(header.sender), tostring(header.subject), tostring(header.money),
        tostring(header.itemCount), tostring(header.itemQuantity), tostring(header.itemLink) }, "\31")
end

-- End the step of a sliced read. It does nothing outside the read coroutine, or when the read must run in one piece.
-- Returns true if the step ended (the read goes on in a later frame).
function Mail:_Yield()
    if self._co and not self._sync and coroutine.running() == self._co then
        coroutine.yield()
        return true
    end
    return false
end

-- Read the inbox. Returns the list of entries, or nil if the read is not possible. In the read coroutine it ends
-- the step after READS_PER_STEP mails that need an invoice read.
function Mail:_Read()
    local api = self._api
    local total = api.numItems()
    if self:_Secret(total) or type(total) ~= "number" then
        self._stats.skipped = self._stats.skipped + 1
        return nil
    end
    self._stats.reads = self._stats.reads + 1
    local list = {}
    local seen = {}
    -- Pass 1: the cheap header reads and the cache keys. A key that two mails share is not cached, because the
    -- mails cannot be told apart when the indexes shift.
    local last = math.min(total, LedgerMail.MAX_MAILS)
    local headers, keys, keyCount = {}, {}, {}
    for index = 1, last do
        -- Pass 1 reads live: the invoice and text reads of step 1 have no stale check,
        -- so the header must be the live one.
        local header = self:_Header(index, true)
        headers[index] = header
        if type(header) == "table" and not self:_AnySecret(header) then
            local key = headerKey(header)
            keys[index] = key
            keyCount[key] = (keyCount[key] or 0) + 1
        end
    end
    local oldCache, newCache = self._cache, {}
    -- A cancelled read keeps the results that it has (see _Cancel).
    self._partial = newCache
    local reads = 0
    local stepped = false
    for index = 1, last do
        local header = headers[index]
        if type(header) == "table" then
            local key = keys[index]
            local rec = key and keyCount[key] == 1 and oldCache[key] or nil
            local invoice
            if not rec and self._invoices then
                reads = reads + 1
                -- After the first step the indexes can have shifted. A client call for an index needs the same
                -- mail as in pass 1. If it is not, stop: the results that are checked stay, a new read follows.
                if stepped and key then
                    local now = api.header(index)
                    if type(now) ~= "table" or self:_AnySecret(now) or headerKey(now) ~= key then
                        self._stats.stale = self._stats.stale + 1
                        for cacheKey, kept in pairs(newCache) do
                            oldCache[cacheKey] = kept
                        end
                        self._deferred = true
                        return nil
                    end
                end
            end
            if rec then
                self._stats.cacheHits = self._stats.cacheHits + 1
                invoice = rec.invoice
                newCache[key] = rec
            else
                if key and keyCount[key] == 1 then
                    self._stats.cacheMisses = self._stats.cacheMisses + 1
                end
                invoice = self._invoices and api.invoice(index) or nil
            end
            -- A mail with money, or a won-auction mail (it names the seller), needs the text read first.
            if not rec and self._invoices and invoice == nil and api.text and not self:_AnySecret(header)
                and ((count(header.money) and header.money > 0) or self:_SubjectKind(header.subject) == "won") then
                -- The client gives the invoice only after the mail text is read (this marks the mail as read).
                -- One read for each mail is enough, so the result is cached by the identity of the mail.
                -- The identity has no index: the indexes shift when the client takes and deletes mails, and a
                -- second text read of the same mail during a take can give "Internal mail database error".
                local identity = table.concat({ tostring(header.sender), tostring(header.subject),
                    tostring(header.money), tostring(header.itemCount) }, "\31")
                seen[identity] = (seen[identity] or 0) + 1
                identity = identity .. "\31" .. seen[identity]
                if not self._textRead[identity] then
                    if self._busy and self._busy() then
                        -- A client mail command is in flight (for example Open All). Read again after it.
                        self._stats.deferred = self._stats.deferred + 1
                        self._deferred = true
                        return nil
                    end
                    self._textRead[identity] = true
                    api.text(index)
                    invoice = api.invoice(index)
                end
            end
            if self:_AnySecret(header) or self:_AnySecret(invoice) then
                self._stats.skipped = self._stats.skipped + 1
            else
                -- Keep the result for the next read. A missing invoice of a mail that may still get one is not kept.
                if not rec and key and keyCount[key] == 1
                    and (invoice ~= nil or not ((count(header.money) and header.money > 0)
                        or self:_SubjectKind(header.subject) == "won")) then
                    rec = { invoice = invoice }
                    newCache[key] = rec
                end
                list[#list + 1] = {
                    rec = rec,
                    index = index,
                    sender = text(header.sender) or "",
                    subject = text(header.subject) or "",
                    money = count(header.money) or 0,
                    itemCount = count(header.itemCount) or 0,
                    qty = count(header.itemQuantity),
                    link = text(header.itemLink),
                    invoice = type(invoice) == "table" and invoice or nil,
                }
            end
            if reads >= LedgerMail.READS_PER_STEP then
                reads = 0
                stepped = self:_Yield() or stepped
            end
        end
    end
    -- Mails that left the inbox leave the cache.
    self._cache = newCache
    return list
end

-- Sets entry.kind: sale, pendingSale, purchase, expired, cancelled, outbid or other.
function Mail:_Classify(entry)
    local invoice = entry.invoice
    local subjectKind, name = self:_SubjectKind(entry.subject)
    entry.subjectName = name
    if invoice then
        local invoiceType = invoice.type
        if invoiceType == "seller" then
            entry.kind = "sale"
        elseif invoiceType == "seller_temp_invoice" then
            entry.kind = "pendingSale"
        elseif invoiceType == "buyer" then
            entry.kind = "purchase"
        else
            entry.kind = "other"
            self._stats.unknownInvoice = self._stats.unknownInvoice + 1
        end
        if not entry.matched then
            self:_Note("invoice", entry.index, tostring(invoiceType), tostring(invoice.itemName),
                tostring(invoice.player), tostring(invoice.bid), tostring(invoice.buyout), tostring(invoice.deposit),
                tostring(invoice.consignment), tostring(invoice.count))
        end
        return
    end
    if subjectKind == "expired" or subjectKind == "cancelled" or subjectKind == "outbid" then
        entry.kind = subjectKind
    elseif subjectKind == "sold" then
        -- The sale subject is known but the client gave no invoice fields.
        entry.kind = "sale"
        if entry.money > 0 and not entry.matched then
            self._stats.noInvoice = self._stats.noInvoice + 1
            self:_Note("noinvoice", entry.index, entry.subject, entry.money)
        end
    elseif subjectKind == "won" then
        entry.kind = "purchase"
    else
        entry.kind = "other"
    end
end

-- The text that two equal mails share. It has no mail money for a mail with an invoice, because the money goes to 0.
function Mail._Base(entry)
    local invoice = entry.invoice
    local parts = { entry.sender, entry.subject }
    if invoice then
        for _, field in ipairs({ "type", "itemName", "player", "bid", "buyout", "deposit", "consignment", "count" }) do
            parts[#parts + 1] = tostring(invoice[field])
        end
    else
        parts[#parts + 1] = tostring(entry.money)
    end
    parts[#parts + 1] = tostring(entry.itemCount)
    parts[#parts + 1] = tostring(entry.qty)
    parts[#parts + 1] = tostring(entry.link)
    local joined = table.concat(parts, "\31")
    return hash(joined, 5381) .. hash(joined, 52711)
end

-- Give each new entry its fingerprint: the base and an occurrence number. A mail with money takes the lowest
-- number that is neither saved nor used, so a new mail equal to an old one is not lost. The other mails take their
-- place among equal mails.
function Mail:_Fingerprints(list)
    local used = {}
    for _, entry in ipairs(list) do
        if entry.fp then
            used[entry.fp] = true
        end
    end
    local seen = {}
    for _, entry in ipairs(list) do
        -- The base of a cached mail is computed once, while its invoice stays the same.
        local rec = entry.rec
        local base
        if rec and rec.base and rec.baseInvoice == entry.invoice then
            base = rec.base
        else
            base = self._Base(entry)
            if rec then
                rec.base, rec.baseInvoice = base, entry.invoice
            end
        end
        seen[base] = (seen[base] or 0) + 1
        if not entry.fp then
            local n = seen[base]
            if entry.money > 0 then
                n = 1
                while used[base .. ":" .. n] or self._fps[base .. ":" .. n] do
                    n = n + 1
                end
            else
                while used[base .. ":" .. n] do
                    n = n + 1
                end
            end
            entry.fp = base .. ":" .. n
            used[entry.fp] = true
        end
    end
end

-- Match the old snapshot with the new list. A new mail matches an old mail with the same sender and subject and
-- no less money. Sets entry.fp for the matches. Returns the drops: money that left a mail.
function Mail._Match(old, list)
    local drops = {}
    local taken = {}
    -- The old mails by sender and subject, in order, so a new mail looks only at mails with the same key.
    local byKey = {}
    for position, previous in ipairs(old) do
        local key = previous.sender .. "\31" .. previous.subject
        local bucket = byKey[key]
        if not bucket then
            bucket = {}
            byKey[key] = bucket
        end
        bucket[#bucket + 1] = position
    end
    for _, entry in ipairs(list) do
        local bucket = byKey[entry.sender .. "\31" .. entry.subject]
        -- An old mail with the same money is the best match; else the first one with no less money. This keeps
        -- the match right when a mail left the inbox between two reads.
        local found
        for _, position in ipairs(bucket or {}) do
            if not taken[position] and old[position].money == entry.money then
                found = position
                break
            end
        end
        for _, position in ipairs(bucket or {}) do
            if found then
                position = found
            end
            local previous = old[position]
            if not taken[position] and previous.money >= entry.money then
                taken[position] = true
                entry.fp = previous.fp
                entry.invoice = entry.invoice or previous.invoice
                entry.matched = true
                if previous.money > entry.money then
                    drops[#drops + 1] = { amount = previous.money - entry.money, entry = entry }
                end
                break
            end
        end
    end
    for position, previous in ipairs(old) do
        if not taken[position] and previous.money > 0 then
            drops[#drops + 1] = { amount = previous.money, entry = previous }
        end
    end
    return drops
end

function Mail:_ResolveName(name)
    if name and self._itemKeyByName then
        return self._itemKeyByName(name)
    end
    return nil
end

-- Write one record. Returns true if the buffer took it. A saved fingerprint blocks the record.
function Mail:_Write(fields, fp)
    if fp then
        if self._fps[fp] then
            self._stats.duplicates = self._stats.duplicates + 1
            return false
        end
        fields.fp = fp
    end
    local character = self._character()
    if not character then
        self._stats.skipped = self._stats.skipped + 1
        return false
    end
    fields.char = character
    fields.time = self._serverTime()
    fields.ctx = fields.ctx or self._tracker:Context("mail")
    local ok, message = self._buffer:Add(fields)
    if not ok then
        self._stats.rejected = self._stats.rejected + 1
        if self._report and not self._reported then
            self._reported = true
            self._report("a ledger mail record was rejected: " .. tostring(message))
        end
        return false
    end
    if fp then
        self._fps[fp] = fields.time
        if self._fpSet then
            self._fpSet(self._fps)
        end
    end
    self:_Note("record", fields.source, fields.type, fields.money, fields.ctx)
    return true
end

-- Set item, itemName and qty of a record from an item name and a quantity.
function Mail:_SetItem(fields, name, qty)
    local key = self:_ResolveName(name)
    if key then
        fields.item = key
        fields.qty = qty
    elseif name then
        fields.itemName = name
        fields.qty = qty
    end
end

-- Write the record for money that left a mail. amount is the copper that arrived.
function Mail:_Pay(drop)
    local entry, amount = drop.entry, drop.amount
    -- One event for each mail whose money the player took (no code uses it now; kept for later use).
    self._bus:Emit(LedgerMail.EVENT_TAKEN, amount)
    if entry.kind == "sale" then
        local invoice = entry.invoice
        local fields = { source = "ahSale", type = "sale", money = amount }
        local name = invoice and text(invoice.itemName) or entry.subjectName
        local qty = invoice and count(invoice.count) or nil
        self:_SetItem(fields, name, qty and qty > 0 and qty or 1)
        if invoice then
            fields.invoiceType = text(invoice.type)
            fields.counterparty = text(invoice.player)
            fields.bid = count(invoice.bid)
            fields.buyout = count(invoice.buyout)
            fields.deposit = count(invoice.deposit)
            fields.cut = count(invoice.consignment)
        end
        if self:_Write(fields, entry.fp) then
            self._stats.sales = self._stats.sales + 1
        end
    elseif entry.kind == "outbid" then
        local fields = { source = "ahOutbidRefund", type = "income", money = amount }
        self:_SetItem(fields, entry.subjectName, entry.qty)
        if self:_Write(fields, entry.fp) then
            self._stats.refunds = self._stats.refunds + 1
        end
    else
        local fields = { source = "mailMoney", type = "income", money = amount, counterparty = text(entry.sender) }
        if self:_Write(fields, entry.fp) then
            self._stats.mailMoney = self._stats.mailMoney + 1
        end
    end
end

-- A won-auction mail with a buyer invoice names the seller. The purchase record was written at the buy, so this
-- sets the seller on the newest unfilled purchase of the same item that is still in the buffer. Each mail does it once.
function Mail:_FillSeller(entry)
    local invoice = entry.invoice
    local seller = invoice and invoice.type == "buyer" and text(invoice.player) or nil
    if not seller or not self._fill or not entry.fp or self._fps[entry.fp] then
        return
    end
    local key = self:_ResolveName(text(invoice.itemName) or entry.subjectName)
    local qty = count(invoice.count)
    local filled = key and self._fill(key, qty, seller)
    -- Save the fingerprint even if nothing matched, so a later visit cannot fill an older purchase by mistake.
    self._fps[entry.fp] = self._serverTime()
    if self._fpSet then
        self._fpSet(self._fps)
    end
    if filled then
        self._stats.sellers = self._stats.sellers + 1
    end
    self:_Note("seller", entry.index, tostring(seller), tostring(filled == true))
end

-- A mail that returns an item (expired or cancelled auction) gives a record without money.
function Mail:_WriteReturned(entry)
    local expired = entry.kind == "expired"
    local fields = {
        source = expired and "ahExpired" or "ahCancelled", type = expired and "expired" or "cancelled", money = 0,
    }
    local key = entry.link and self._itemKey(entry.link) or nil
    if key then
        fields.item = key
        fields.qty = entry.qty or 1
    else
        self:_SetItem(fields, entry.subjectName, entry.qty or 1)
    end
    if self:_Write(fields, entry.fp) then
        local name = expired and "expired" or "cancelled"
        self._stats[name] = self._stats[name] + 1
    end
end

-- Returns the list of pending drops that match an amount (one drop with the amount, else all drops), or nil.
function Mail:_TakePending(amount)
    for position, drop in ipairs(self._pending) do
        if drop.amount == amount then
            table.remove(self._pending, position)
            return { drop }
        end
    end
    local total = 0
    for _, drop in ipairs(self._pending) do
        total = total + drop.amount
    end
    if #self._pending > 1 and total == amount then
        local all = self._pending
        self._pending = {}
        return all
    end
    return nil
end

-- Pair the mail gains that wait in the tracker with the pending drops.
function Mail:_Settle()
    if #self._pending == 0 then
        return
    end
    for _, amount in ipairs(self._tracker:HeldMail()) do
        local drops = self:_TakePending(amount)
        if drops and self._tracker:ReleaseHeldMail(amount) then
            for _, drop in ipairs(drops) do
                self:_Pay(drop)
            end
        elseif drops then
            -- The hold ended while we matched. Put the drops back.
            for _, drop in ipairs(drops) do
                self._pending[#self._pending + 1] = drop
            end
        end
    end
end

-- A drop that no money change matched is old. An invoice sale still counts, and the tracker gets a claim.
function Mail:_ExpirePending()
    local now = self._now()
    local keep = {}
    for _, drop in ipairs(self._pending) do
        if now - drop.time >= LedgerMail.PENDING_SECONDS then
            if drop.entry.kind == "sale" then
                self._tracker:Claim(drop.amount, "in")
                self._stats.late = self._stats.late + 1
                self:_Pay(drop)
            end
        else
            keep[#keep + 1] = drop
        end
    end
    self._pending = keep
end

-- Drop the snapshot, the signature and the caches (a new mailbox visit).
function Mail:_Reset()
    self:_Cancel(true)
    self._cheap = false
    self._snapshot = nil
    self._signature = nil
    self._textRead = {}
    self._cache = {}
end

-- Take a cheap snapshot of the headers (no invoice read, no text read, no fingerprint) as the baseline of a new
-- visit. A money gain before the first full read can then pair with the mail whose money went down: the full read
-- matches the baseline and finds the drop. No baseline (snapshot nil) if the inbox cannot be read.
function Mail:_Baseline()
    local api = self._api
    local total = api.numItems()
    if type(total) ~= "number" or self:_Secret(total) then
        return
    end
    local list = {}
    for index = 1, math.min(total, LedgerMail.MAX_MAILS) do
        local header = self:_Header(index)
        if type(header) == "table" then
            if self:_AnySecret(header) then
                return
            end
            list[#list + 1] = {
                index = index,
                sender = text(header.sender) or "",
                subject = text(header.subject) or "",
                money = count(header.money) or 0,
                itemCount = count(header.itemCount) or 0,
                qty = count(header.itemQuantity),
                link = text(header.itemLink),
            }
        end
    end
    self._snapshot = list
    self._cheap = true
end

-- Read the inbox, compare it with the snapshot, write the first-sight records and keep the drops. If reset is
-- true the old snapshot is dropped first (a new mailbox visit).
-- A read of many mails runs in steps of one frame each (see _Step). If sync is true, the read runs in one piece.
function Mail:Refresh(reset, sync)
    if reset then
        self:_Reset()
    end
    if self._co then
        if not sync then
            -- The read in steps goes on. Its checks keep it safe when the inbox changes. A new read follows it.
            self._again = true
            return
        end
        -- A read in one piece replaces a read in steps. The results of that read stay in the cache.
        self:_Cancel()
    end
    -- The header signature is cheap. If it is the same as at the last full read, the inbox did not change. The
    -- signature belongs to the headers of pass 1, so a change during the steps gives a new read at the end.
    -- A read after a money gain is live too: the gain can come before MAIL_INBOX_UPDATE, with the old cache.
    local live = sync == true or self._liveNext == true
    self._liveNext = false
    local signature = self:_Signature(live)
    if self._snapshot and signature and signature == self._signature then
        self._stats.unchanged = self._stats.unchanged + 1
        self:_Settle()
        return
    end
    self._deferred = false
    self._co = coroutine.create(function()
        return self:_Read()
    end)
    self._sync = sync == true
    self._live = live
    self:_Step(self._gen, signature)
end

-- Stop a read that is in steps. If discard is not true, the results that it has stay in the cache.
function Mail:_Cancel(discard)
    self._gen = self._gen + 1
    if self._co and self._partial and not discard then
        for key, rec in pairs(self._partial) do
            self._cache[key] = rec
        end
    end
    self._co, self._partial, self._again = nil, nil, false
end

-- Run one step of the read. If the read is not complete, the next step runs in the next frame.
function Mail:_Step(gen, signature)
    local co = self._co
    if gen ~= self._gen or not co then
        return
    end
    local ok, list = coroutine.resume(co)
    if not ok then
        self._co, self._partial = nil, nil
        error(debug.traceback(co, tostring(list)), 0)
    end
    if coroutine.status(co) == "suspended" then
        self._stats.steps = self._stats.steps + 1
        self._after(0, function()
            self:_Timed(function()
                self:_Step(gen, signature)
            end)
        end)
        return
    end
    self._co, self._partial = nil, nil
    self:_Apply(list, signature)
    -- An event came during the steps. The next read finds out whether the inbox changed (the signature).
    if self._again then
        self._again = false
        self:_Schedule()
    end
end

-- Run fn. If deps.clock and deps.slow exist and fn takes SLOW_MS or more, report it (SPEC 7.5).
function Mail:_Timed(fn)
    local clock = self._clock
    local started = clock and clock()
    fn()
    if started and self._slow then
        local elapsed = clock() - started
        if elapsed >= LedgerMail.SLOW_MS then
            pcall(self._slow, "ledger mail read", elapsed)
        end
    end
end

-- The end of a read: compare the list with the snapshot and write the records.
function Mail:_Apply(list, signature)
    if not list then
        self._signature = nil
        if self._deferred then
            self:_Schedule()
        end
        return
    end
    self._signature = signature or self:_Signature(self._live)
    local drops = self._snapshot and self._Match(self._snapshot, list) or {}
    if self._cheap then
        -- The baseline has only headers. Each mail is still new to the full read: it gets its first-sight records.
        for _, entry in ipairs(list) do
            entry.matched = nil
        end
        self._cheap = false
    end
    for _, entry in ipairs(list) do
        self:_Classify(entry)
    end
    self:_Fingerprints(list)
    for _, entry in ipairs(list) do
        if not entry.matched and (entry.kind == "expired" or entry.kind == "cancelled") then
            self:_WriteReturned(entry)
        end
    end
    for _, entry in ipairs(list) do
        if entry.kind == "purchase" then
            self:_FillSeller(entry)
        end
    end
    self._snapshot = list
    if #drops > 0 then
        local now = self._now()
        for _, drop in ipairs(drops) do
            drop.time = now
            if not drop.entry.kind then
                self:_Classify(drop.entry)
            end
            self._pending[#self._pending + 1] = drop
        end
        self._after(LedgerMail.PENDING_SECONDS + 0.1, function()
            self:_ExpirePending()
        end)
    end
    self:_Settle()
end

-- The money tracker calls this for a gain in the mail context. It does not read the inbox: the read is the
-- debounced one, so a burst of money takes gives one read. If no known drop matches, it returns false. The tracker
-- then holds the gain, and the scheduled read settles it. Returns true if the records are written.
function Mail:_OnGain(amount)
    local drops = self:_TakePending(amount)
    if not drops then
        self._liveNext = true
        self:_Schedule()
    end
    if not drops then
        return false
    end
    for _, drop in ipairs(drops) do
        self:_Pay(drop)
    end
    return true
end

-- True while a drop waits for its money change or a refresh is scheduled.
function Mail:HasPending()
    return #self._pending > 0 or self._scheduled == true or self._co ~= nil
end

function Mail:_Schedule()
    if self._scheduled then
        return
    end
    self._scheduled = true
    self._after(LedgerMail.DEBOUNCE_SECONDS, function()
        self._scheduled = false
        -- After the close the inbox reads empty, and the close handler has done the last read.
        if not self._closed then
            self:_Timed(function()
                self:Refresh()
            end)
        end
    end)
end

-- The mailbox closed. If a read was still scheduled, do it now when the client still gives the inbox. Else the
-- client emptied it: the last snapshot pairs the held gains with the mails whose money has the same amount.
-- Drops that no held gain claims are not pending (the mails were not taken). Then the snapshot ends.
function Mail:_Close()
    local snapshot = self._snapshot
    -- A read in steps counts as a scheduled read: the read ends in one piece now, with the results that it has.
    if (self._scheduled or self._co) and snapshot then
        local total = self._api.numItems()
        if type(total) == "number" and total > 0 and not self:_Secret(total) then
            self:Refresh(false, true)
        elseif #self._tracker:HeldMail() > 0 then
            local drops = self._Match(snapshot, {})
            local first = #self._pending + 1
            local now = self._now()
            for _, drop in ipairs(drops) do
                drop.time = now
                if not drop.entry.kind then
                    self:_Classify(drop.entry)
                end
                self._pending[#self._pending + 1] = drop
            end
            self:_Settle()
            for position = #self._pending, first, -1 do
                table.remove(self._pending, position)
            end
        end
    end
    self:_Cancel(true)
    self._snapshot = nil
    self._signature = nil
    self._textRead = {}
    self._cache = {}
    self._closed = true
end

-- Remove the fingerprints that are older than FINGERPRINT_DAYS.
function Mail:_Prune()
    local limit = self._serverTime() - LedgerMail.FINGERPRINT_DAYS * SECONDS_PER_DAY
    for fp, time in pairs(self._fps) do
        if type(time) ~= "number" or time < limit then
            self._fps[fp] = nil
        end
    end
end

-- deps: bus, buffer (Add), tracker (LedgerMoney: Context, Claim, SetMailMatcher, HeldMail, ReleaseHeldMail, Note),
-- api (numItems(), header(index) -> { sender, subject, money, itemCount, itemQuantity, itemLink }, headerCached(index)
-- optional: the same, from the shared header snapshot (a debounced read uses it; a sync read and a stale check do not),
-- invoice(index) -> { type, itemName, player, bid, buyout, deposit, consignment, count } or nil, text(index) optional:
-- reads the mail text so that the invoice becomes available), now (seconds),
-- serverTime, character (function), after, itemKey(link), fingerprints (a saved table of fingerprint -> time) and
-- saveFingerprints(table). Optional: isSecret, strings(name) -> client global string, itemKeyByName(name),
-- invoices (false turns the invoice read off), busy() (true while a client mail command is in flight: the text
-- read waits), report, fillSeller(item, qty, seller) -> true when it set the seller
-- on a purchase record that had none, clock() -> milliseconds and slow(label, ms): the scheduled read reports a
-- time of SLOW_MS or more.
function LedgerMail.Attach(deps)
    local patterns = {}
    for kind, globalName in pairs(LedgerMail.SUBJECT_GLOBALS) do
        local pattern = deps.strings and formatToPattern(deps.strings(globalName)) or nil
        if pattern then
            patterns[kind] = pattern
        end
    end
    local mail = setmetatable({
        _bus = deps.bus,
        _buffer = deps.buffer,
        _tracker = deps.tracker,
        _api = deps.api,
        _now = deps.now,
        _serverTime = deps.serverTime,
        _character = deps.character,
        _after = deps.after,
        _itemKey = deps.itemKey,
        _itemKeyByName = deps.itemKeyByName,
        _isSecret = type(deps.isSecret) == "function" and deps.isSecret or nil,
        _report = deps.report,
        _clock = type(deps.clock) == "function" and deps.clock or nil,
        _slow = deps.slow,
        _fps = deps.fingerprints or {},
        _fpSet = deps.saveFingerprints,
        _fill = deps.fillSeller,
        _busy = deps.busy,
        _invoices = deps.invoices ~= false,
        _patterns = patterns,
        _pending = {},
        _textRead = {},
        _cache = {},
        _gen = 0,
        _stats = {
            steps = 0, stale = 0, cacheHits = 0, cacheMisses = 0,
            sales = 0, sellers = 0, expired = 0, cancelled = 0, refunds = 0, mailMoney = 0, duplicates = 0, skipped = 0,
            rejected = 0, noInvoice = 0, unknownInvoice = 0, late = 0, unchanged = 0, reads = 0, deferred = 0,
        },
    }, Mail)
    mail:_Prune()

    local bus = deps.bus
    bus:Subscribe("MAIL_SHOW", OWNER, function()
        mail._closed = false
        -- The first full read of a visit can be long (up to MAX_MAILS invoices and text reads). It runs after the
        -- debounce, not inside the MAIL_SHOW frame. The old snapshot ends now. A header-only baseline stays, so
        -- that a money gain or a close before the read still finds the mail whose money went down.
        mail:_Reset()
        mail:_Baseline()
        mail:_Schedule()
    end)
    bus:Subscribe("MAIL_CLOSED", OWNER, function()
        -- The inbox reads empty after the close, so the snapshot ends here.
        mail:_Close()
    end)
    bus:Subscribe("MAIL_INBOX_UPDATE", OWNER, function()
        -- A read in steps goes on: it checks the header of each mail before a client call (a shift of the indexes
        -- stops it). The debounced read after it finds out whether the inbox changed.
        mail:_Schedule()
    end)
    deps.tracker:SetMailMatcher(function(amount)
        return mail:_OnGain(amount)
    end)
    return mail
end
