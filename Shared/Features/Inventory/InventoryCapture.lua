local _, ns = ...

-- Reads bags, bank, mail and own auctions into the holdings when the client events say they changed.

local InventoryCapture = {}
ns.InventoryCapture = InventoryCapture

local DEBOUNCE_SECONDS = 0.5
local OWNER = "Flipside.InventoryCapture"
-- A read or a step that takes this many milliseconds or more goes to deps.slow (SPEC 7.5).
InventoryCapture.SLOW_MS = 25
local TAKE_ENDED = "Flipside.MailTakeEnded"
-- The reads that wait while a mail take is in progress.
local WAITS_FOR_TAKE = { bags = true, mail = true }

-- deps: bus, holdings, holdingsRead, api, resolver, after, report.
-- Optional deps: ownedEvent (default: Forever name), bagIDs and bankIDs (lists of container ids), take (a MailTake:
-- while it is active, the bag and mail reads wait and run once when the take ends), clock() -> milliseconds and
-- slow(label, ms) (a read or a step of 25 ms or more goes to slow).
-- api: { container = { numSlots, itemInfo }, mail = { numItems, header, itemLink, itemInfo }, auctions = { owned } }.
function InventoryCapture.Attach(deps)
    local capture = { bankOpen = false }
    local api = deps.api or {}
    local reported = {}
    local pending = {}
    local skipped = {}

    local function report(kind, message)
        if reported[kind] or not deps.report then
            return
        end
        reported[kind] = true
        deps.report("inventory " .. kind .. " failed: " .. tostring(message))
    end

    -- Read one location and save it. Returns true if the read and the save had no error.
    local function read(kind, location, reader, readerApi, ...)
        if not readerApi then
            return false
        end
        local ok, items, stats = pcall(reader, readerApi, deps.resolver, ...)
        if not ok then
            report(kind, items)
            return false
        end
        local clean = true
        if stats and stats.errors and stats.errors > 0 then
            clean = false
            report(kind, stats.errors .. " client calls failed")
        end
        local okSet, err = pcall(deps.holdings.SetLocation, deps.holdings, location, items)
        if not okSet then
            report(kind, err)
            return false
        end
        return clean
    end

    -- A cheap text of the inbox headers: the count, and for each mail the sender, subject, money, item count,
    -- first item quantity and first item link.
    -- Returns nil if the client gives no header function or a call fails.
    local function mailSignature()
        local mailApi = api.mail
        if not (mailApi and mailApi.header) then
            return nil
        end
        -- The signature uses the shared header snapshot. The steps of the read use mailApi.header (live).
        local readHeader = mailApi.headerCached or mailApi.header
        local okNum, count = pcall(mailApi.numItems)
        if not okNum then
            return nil
        end
        count = tonumber(count) or 0
        local parts = { count }
        for index = 1, count do
            local okHeader, _, _, sender, subject, money, _, _, itemCount, _, _, _, _, _, quantity, link =
                pcall(readHeader, index)
            if not okHeader or (sender == nil and subject == nil) then
                return nil
            end
            parts[#parts + 1] = table.concat({ tostring(sender), tostring(subject), tostring(money),
                tostring(itemCount), tostring(quantity), tostring(link) }, "\31")
        end
        return table.concat(parts, "\30")
    end

    function capture.ReadBags()
        read("bags", "bags", deps.holdingsRead.Bags, api.container, deps.bagIDs)
    end

    function capture.ReadBank()
        read("bank", "bank", deps.holdingsRead.Bank, api.container,
            deps.bankIDs or deps.holdingsRead.BANK_BAGS)
    end

    -- Run fn. If deps.clock and deps.slow exist and fn takes SLOW_MS or more, report the label and the time (SPEC 7.5).
    local function timed(label, fn)
        local clock = deps.clock
        if type(clock) ~= "function" or not deps.slow then
            fn()
            return
        end
        local started = clock()
        fn()
        local elapsed = clock() - started
        if elapsed >= InventoryCapture.SLOW_MS then
            pcall(deps.slow, label, elapsed)
        end
    end

    -- The mail read in steps. job = { co, store, signature } while it runs. mailGen changes at each cancel, so that
    -- a timer of an old job does nothing. The cache keeps the attachment result of each mail (key of its header).
    local mailGen = 0
    capture.mailCache = {}

    local schedule

    -- Stop a mail read that is in steps. The results of that read are lost: the indexes can have shifted since it
    -- started (a MAIL_INBOX_UPDATE event, a take), so no result is safe for the cache.
    local function cancelMail()
        mailGen = mailGen + 1
    end

    -- A new mailbox visit, or the end of one: the cache of the mail results is empty.
    local function resetMail()
        cancelMail()
        capture.mailCache = {}
    end

    -- The end of a mail read: save the location, then keep the cache and the signature of a clean read.
    local function finishMail(job, items, stats)
        local clean = true
        if stats and stats.errors and stats.errors > 0 then
            clean = false
            report("mail", stats.errors .. " client calls failed")
        end
        local okSet, err = pcall(deps.holdings.SetLocation, deps.holdings, "mail", items)
        if not okSet then
            report("mail", err)
            return
        end
        capture.mailCache = job.store
        if clean then
            capture.mailSignature = job.signature
        end
    end

    local function stepMail(gen, job)
        if gen ~= mailGen then
            return
        end
        if deps.take and deps.take.IsActive() then
            -- A take changes the mails: stop, and read again when the take ends.
            cancelMail()
            skipped.mail = capture.ReadMail
            return
        end
        timed("mail holdings read", function()
            local ok, items, stats = coroutine.resume(job.co)
            if not ok then
                report("mail", debug.traceback(job.co, tostring(items)))
            elseif coroutine.status(job.co) == "suspended" then
                deps.after(0, function()
                    stepMail(gen, job)
                end)
            elseif stats and stats.stale then
                -- The indexes shifted between two steps: drop the result and read again after the delay.
                schedule("mail", function()
                    capture.ReadMail()
                end)
            else
                finishMail(job, items, stats)
            end
        end)
    end

    -- Skips the attachment read and the save if the inbox headers are the same as at the last clean read.
    -- A read of many mails with attachments runs in steps of one frame each. A mail whose header is the same as at
    -- the last read keeps its result (no client call).
    function capture.ReadMail()
        cancelMail()
        local signature = mailSignature()
        if signature and signature == capture.mailSignature then
            return
        end
        capture.mailSignature = nil
        local mailApi = api.mail
        if not mailApi then
            return
        end
        local job = { store = {}, signature = signature }
        local reader = deps.holdingsRead.Mail
        job.co = coroutine.create(function()
            return reader(mailApi, deps.resolver, {
                cache = capture.mailCache,
                store = job.store,
                yield = function()
                    if coroutine.running() == job.co then
                        coroutine.yield()
                        return true
                    end
                    return false
                end,
            })
        end)
        stepMail(mailGen, job)
    end

    function capture.ReadAuctions()
        read("auctions", "auctions", deps.holdingsRead.Auctions, api.auctions)
    end

    -- Run the read once after the delay, however many events come in the meantime.
    -- While a mail take is active, the bag and mail reads wait: the last one runs once when the take ends.
    -- label is the name of the read in the perf line when it takes long (SPEC 7.5).
    schedule = function(kind, fn, label)
        if pending[kind] then
            return
        end
        pending[kind] = true
        deps.after(DEBOUNCE_SECONDS, function()
            pending[kind] = false
            if WAITS_FOR_TAKE[kind] and deps.take and deps.take.IsActive() then
                skipped[kind] = fn
                return
            end
            if label then
                timed(label, fn)
            else
                fn()
            end
        end)
    end

    local function readBagsAndOpenBank()
        capture.ReadBags()
        if capture.bankOpen then
            capture.ReadBank()
        end
    end

    deps.bus:Subscribe("BAG_UPDATE_DELAYED", OWNER, function()
        schedule("bags", readBagsAndOpenBank, "bag holdings read")
    end)
    deps.bus:Subscribe("BANKFRAME_OPENED", OWNER, function()
        capture.bankOpen = true
        timed("bank holdings read", capture.ReadBank)
    end)
    deps.bus:Subscribe("BANKFRAME_CLOSED", OWNER, function()
        capture.bankOpen = false
    end)
    deps.bus:Subscribe("PLAYERBANKSLOTS_CHANGED", OWNER, function()
        if capture.bankOpen then
            schedule("bank", function()
                if capture.bankOpen then
                    capture.ReadBank()
                end
            end, "bank holdings read")
        end
    end)
    deps.bus:Subscribe("MAIL_INBOX_UPDATE", OWNER, function()
        -- An update can shift the indexes: a read in steps ends here, and the debounced read starts again.
        -- The read of the mail times its own steps ("mail holdings read").
        cancelMail()
        schedule("mail", function()
            capture.ReadMail()
        end)
    end)
    -- A new visit and the close empty the cache of the mail results. A read in steps ends at the close and keeps the
    -- last saved mail location. A debounced read that is already scheduled can still start after the close.
    deps.bus:Subscribe("MAIL_SHOW", OWNER, resetMail)
    deps.bus:Subscribe("MAIL_CLOSED", OWNER, resetMail)
    deps.bus:Subscribe(deps.ownedEvent or "OWNED_AUCTIONS_UPDATED", OWNER, function()
        schedule("auctions", function()
            capture.ReadAuctions()
        end, "auction holdings read")
    end)

    deps.bus:Subscribe(TAKE_ENDED, OWNER, function()
        local run = skipped
        skipped = {}
        for kind in pairs(WAITS_FOR_TAKE) do
            if run[kind] then
                run[kind]()
            end
        end
    end)

    schedule("bags", readBagsAndOpenBank, "bag holdings read")
    return capture
end
