local _, ns = ...

local HoldingsRead = {}
ns.HoldingsRead = HoldingsRead

local BAG_FIRST, BAG_LAST = 0, 5 -- default bag ids; Init passes the ids of ns.Flavour
local ATTACHMENTS_MAX = 16
local STATUS_SOLD = 1

HoldingsRead.BANK_BAGS = { 6, 7, 8, 9, 10, 11, 12, 13, 14 }

local function NewStats(field)
    return { [field] = 0, skipped = 0, errors = 0 }
end

-- Returns the group key of an item, or nil if no key can be made.
local function KeyOf(resolver, itemID, link)
    if resolver then
        local ok, key = pcall(resolver.KeyFor, resolver, itemID, link)
        return ok and key or nil
    end
    return ns.ItemString.ToExactKey(link)
end

-- Returns the item id of a link, or nil.
local function ItemIDOf(link)
    local parsed = ns.ItemString.ParseLink(link)
    return parsed and parsed.itemID or nil
end

-- Adds count to the key of an item. Returns true if the item was counted.
local function Add(items, resolver, itemID, link, count)
    if type(link) ~= "string" or type(itemID) ~= "number" or ns.ScanKey.IsBattlePet(link) then
        return false
    end
    local key = KeyOf(resolver, itemID, link)
    if not key then
        return false
    end
    items[key] = (items[key] or 0) + (tonumber(count) or 1)
    return true
end

local function ReadBagList(api, resolver, bagIDs)
    local items, stats = {}, NewStats("slots")
    for _, bag in ipairs(bagIDs) do
        local ok, numSlots = pcall(api.numSlots, bag)
        if not ok then
            stats.errors = stats.errors + 1
        elseif type(numSlots) == "number" then
            for slot = 1, numSlots do
                stats.slots = stats.slots + 1
                local okInfo, info = pcall(api.itemInfo, bag, slot)
                if not okInfo then
                    stats.errors = stats.errors + 1
                elseif type(info) ~= "table"
                    or not Add(items, resolver, info.itemID, info.hyperlink, info.stackCount) then
                    stats.skipped = stats.skipped + 1
                end
            end
        end
    end
    return items, stats
end

-- Reads the bags. api = { numSlots(bag), itemInfo(bag, slot) }. bagIDs is optional.
function HoldingsRead.Bags(api, resolver, bagIDs)
    if not bagIDs then
        bagIDs = {}
        for bag = BAG_FIRST, BAG_LAST do
            bagIDs[#bagIDs + 1] = bag
        end
    end
    return ReadBagList(api, resolver, bagIDs)
end

-- Reads the bank bags. The bank must be open.
function HoldingsRead.Bank(api, resolver, bagIDs)
    return ReadBagList(api, resolver, bagIDs or HoldingsRead.BANK_BAGS)
end

-- The most mails with attachments that one step of a mail read looks at (see opts.yield of HoldingsRead.Mail).
HoldingsRead.MAIL_READS_PER_STEP = 10

-- The text of the header fields of a mail. Two equal texts mean the same mail for the cache of HoldingsRead.Mail.
local function MailKey(sender, subject, money, itemCount, quantity, link)
    return table.concat({ tostring(sender), tostring(subject), tostring(money), tostring(itemCount),
        tostring(quantity), tostring(link) }, "\31")
end

-- Reads the header of a mail. Returns the key and the item count, or nil if the header is not readable.
-- The results of GetInboxHeaderInfo: 3 sender, 4 subject, 5 money, 8 item count, 14 first item quantity, 15 first
-- item link (the same on Forever and TBC).
local function HeaderKey(api, index)
    local ok, _, _, sender, subject, money, _, _, itemCount, _, _, _, _, _, quantity, link = pcall(api.header, index)
    if ok and (sender ~= nil or subject ~= nil) and type(itemCount) == "number" then
        return MailKey(sender, subject, money, itemCount, quantity, link), itemCount
    end
    return nil
end

-- Reads the attachments of one mail into mine (key -> count). expected is the item count of the header, or nil.
-- Returns the number of attachments found, the skipped count and the error count.
local function ReadAttachments(api, resolver, index, expected, mine)
    local found, skipped, errors = 0, 0, 0
    for attachment = 1, ATTACHMENTS_MAX do
        if expected and found >= expected then
            break
        end
        local okLink, link = pcall(api.itemLink, index, attachment)
        if not okLink then
            errors = errors + 1
        elseif type(link) == "string" then
            found = found + 1
            local okInfo, _, _, _, count = pcall(api.itemInfo, index, attachment)
            if not okInfo then
                errors = errors + 1
            elseif not Add(mine, resolver, ItemIDOf(link), link, count) then
                skipped = skipped + 1
            end
        end
    end
    return found, skipped, errors
end

-- Reads mail attachments. api = { numItems(), itemLink(index, attachment), itemInfo(index, attachment),
-- header(index) (optional, GetInboxHeaderInfo) }.
-- With api.header, a mail with an item count of 0 has no attachment read, and the read of a mail stops when it has
-- found as many attachments as the header says. opts (optional) = { cache, store, yield }: cache is the store of the
-- last read (key of the header fields -> { items, skipped }); a mail with a unique key and the same header fields
-- takes its result from the cache; store gets the results of this read (the caller keeps it as the next cache);
-- yield() is called after MAIL_READS_PER_STEP mails that needed a read, so that the caller can split the read; it
-- returns true if the read went on in a later step. Before each read of a later step, the header of the mail must
-- still give the key of pass 1; if not, the read ends with stats.stale = true.
function HoldingsRead.Mail(api, resolver, opts)
    local items, stats = {}, NewStats("rows")
    local okNum, numMails = pcall(api.numItems)
    if not okNum then
        stats.errors = 1
        return items, stats
    end
    local total = tonumber(numMails) or 0
    local cache, store = opts and opts.cache, opts and opts.store
    local keys, expecteds, keyCount = {}, {}, {}
    if api.header then
        for index = 1, total do
            local key, itemCount = HeaderKey(api, index)
            if key then
                keys[index], expecteds[index] = key, itemCount
                keyCount[key] = (keyCount[key] or 0) + 1
            end
        end
    end
    local reads = 0
    local stepped = false
    for index = 1, total do
        stats.rows = stats.rows + 1
        local expected = expecteds[index]
        local key = keys[index]
        local unique = key ~= nil and keyCount[key] == 1
        local entry = unique and cache and cache[key] or nil
        if entry then
            for itemKey, count in pairs(entry.items) do
                items[itemKey] = (items[itemKey] or 0) + count
            end
            stats.skipped = stats.skipped + entry.skipped
            if store then
                store[key] = entry
            end
        elseif expected ~= 0 then
            -- After a step the indexes can have shifted. A mail that is not the one of pass 1 ends the read:
            -- stats.stale is true, and the caller discards the result and reads again.
            if stepped and key and HeaderKey(api, index) ~= key then
                stats.stale = true
                return items, stats
            end
            local mine = {}
            local found, skipped, errors = ReadAttachments(api, resolver, index, expected, mine)
            for itemKey, count in pairs(mine) do
                items[itemKey] = (items[itemKey] or 0) + count
            end
            stats.skipped = stats.skipped + skipped
            stats.errors = stats.errors + errors
            -- A mail with a missing attachment link or a failed call is read again at the next read.
            if store and unique and errors == 0 and expected and found >= expected then
                store[key] = { items = mine, skipped = skipped }
            end
            reads = reads + 1
            if opts and opts.yield and reads >= HoldingsRead.MAIL_READS_PER_STEP then
                reads = 0
                stepped = opts.yield() and true or stepped
            end
        end
    end
    return items, stats
end

-- Reads the own auctions. api = { owned() } returns OwnedAuctionInfo rows.
function HoldingsRead.Auctions(api, resolver)
    local items, stats = {}, NewStats("rows")
    local ok, rows = pcall(api.owned)
    if not ok then
        stats.errors = 1
        return items, stats
    end
    for _, row in ipairs(type(rows) == "table" and rows or {}) do
        stats.rows = stats.rows + 1
        if type(row) ~= "table" or row.status == STATUS_SOLD then
            stats.skipped = stats.skipped + 1
        else
            local link = row.itemLink
            local itemID = type(link) == "string" and ItemIDOf(link) or nil
            if not itemID and type(row.itemKey) == "table" then
                itemID = row.itemKey.itemID
                link = type(itemID) == "number" and ("item:" .. string.format("%d", itemID)) or nil
            end
            if not Add(items, resolver, itemID, link, row.quantity) then
                stats.skipped = stats.skipped + 1
            end
        end
    end
    return items, stats
end
