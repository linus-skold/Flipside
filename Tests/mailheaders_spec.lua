local manifest = require("Tests.manifest")

describe("MailHeaders", function()
    local ns, bus, calls, snapshot

    before_each(function()
        ns = {}
        for _, name in ipairs({ "EventBus", "MailHeaders" }) do
            assert(loadfile(manifest.path(name)))("Flipside", ns)
        end
        bus = ns.EventBus.New({})
        calls = 0
        snapshot = ns.MailHeaders.New(function(index)
            calls = calls + 1
            return "icon", nil, "Sender" .. index, "Subject" .. index
        end, bus)
    end)

    it("reads each mail once for all readers and keeps all results, also a nil in the middle", function()
        for _ = 1, 3 do
            local icon, nothing, sender, subject = snapshot.Read(2)
            assert.are.equal("icon", icon)
            assert.is_nil(nothing)
            assert.are.equal("Sender2", sender)
            assert.are.equal("Subject2", subject)
        end
        assert.are.equal(1, calls)
        assert.are.equal(1, snapshot.calls)
    end)

    it("reads again after MAIL_INBOX_UPDATE, MAIL_SHOW and MAIL_CLOSED", function()
        for _, event in ipairs({ "MAIL_INBOX_UPDATE", "MAIL_SHOW", "MAIL_CLOSED" }) do
            local before = calls
            snapshot.Read(1)
            snapshot.Read(1)
            assert.are.equal(before + 1, calls, event)
            bus:Emit(event)
        end
    end)

    it("writes a live read into the cache", function()
        local state = "unread"
        local live = ns.MailHeaders.New(function()
            return state
        end)
        assert.are.equal("unread", live.Read(1))
        state = "read"
        assert.are.equal("unread", live.Read(1))
        assert.are.equal("read", live.Live(1))
        local before = live.calls
        assert.are.equal("read", live.Read(1))
        assert.are.equal(before, live.calls, "the cached read after a live read makes no client call")
    end)

    it("does not cache a failed call", function()
        local fail = true
        local failing = ns.MailHeaders.New(function()
            if fail then
                error("boom")
            end
            return "ok"
        end)
        assert.has_error(function() failing.Read(1) end)
        fail = false
        assert.are.equal("ok", failing.Read(1))
    end)
end)