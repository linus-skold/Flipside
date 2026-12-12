local _, ns = ...

-- A cache for the inbox header reads of the client. The mail ledger, the inventory capture and the inbox list read all
-- headers after the same MAIL_INBOX_UPDATE burst. They read through one snapshot, so the client is called once for
-- each mail in a burst. The cache is empty again after MAIL_INBOX_UPDATE, MAIL_SHOW and MAIL_CLOSED. A read that must
-- be live (the stale-index check between two steps of a sliced job) calls the client function itself.
local MailHeaders = {}
ns.MailHeaders = MailHeaders

local OWNER = "Flipside.MailHeaders"
MailHeaders.EVENTS = { "MAIL_INBOX_UPDATE", "MAIL_SHOW", "MAIL_CLOSED" }

local function pack(...)
    return { n = select("#", ...), ... }
end

-- header(index) is GetInboxHeaderInfo. bus is optional: with it, the cache clears on the events above.
-- Returns { Read, Live, Invalidate, calls }. Read(index) gives all results of header(index) from the cache.
-- calls is the count of client calls so far. A failed call is not cached.
function MailHeaders.New(header, bus)
    local snapshot = { calls = 0 }
    local cache = {}

    function snapshot.Invalidate()
        cache = {}
    end

    function snapshot.Read(index)
        local row = cache[index]
        if row == nil then
            row = pack(header(index))
            snapshot.calls = snapshot.calls + 1
            cache[index] = row
        end
        return unpack(row, 1, row.n)
    end

    -- A live read: calls the client and writes the result in the cache, so the readers after it see it.
    function snapshot.Live(index)
        local row = pack(header(index))
        snapshot.calls = snapshot.calls + 1
        cache[index] = row
        return unpack(row, 1, row.n)
    end

    if bus then
        for _, event in ipairs(MailHeaders.EVENTS) do
            bus:Subscribe(event, OWNER, snapshot.Invalidate)
        end
    end
    return snapshot
end
