local manifest = require("Tests.manifest")

describe("Perf", function()
    local ns, now, timers, lines, changes, perf

    local function advance()
        local due = timers
        timers = {}
        for _, timer in ipairs(due) do
            timer.fn()
        end
    end

    before_each(function()
        ns = {}
        for _, name in ipairs({ "EventBus", "Perf" }) do
            assert(loadfile(manifest.path(name)))("Flipside", ns)
        end
        now, timers, lines, changes = 0, {}, {}, {}
        perf = ns.Perf.New({
            clock = function()
                return now
            end,
            after = function(seconds, fn)
                timers[#timers + 1] = { seconds = seconds, fn = fn }
            end,
            write = function(line)
                lines[#lines + 1] = line
            end,
            onChange = function(on)
                changes[#changes + 1] = on
            end,
            stack = function()
                return "Shared/X.lua:7"
            end,
        })
    end)

    it("is off by default and toggles", function()
        assert.is_false(perf:Enabled())
        assert.is_true(perf:Toggle())
        assert.is_false(perf:Toggle())
        assert.are.same({ true, false }, changes)
    end)

    it("records nothing and sets no timer while it is off", function()
        perf:Record("a", 5)
        assert.are.equal(0, #timers)
        perf:Set(true)
        advance()
        assert.are.equal(0, #lines)
    end)

    it("writes one line for each of the top 5 labels once each second", function()
        perf:Set(true)
        for label = 1, 7 do
            for _ = 1, label do
                perf:Record("L" .. label, 2)
            end
        end
        perf:Record("L7", 9)
        assert.are.equal(1, #timers, "one report timer")
        assert.are.equal(1, timers[1].seconds)
        advance()
        assert.are.equal(5, #lines)
        assert.are.equal("perf L7 n=8 ms=23.0 max=9.0", lines[1])
        assert.are.equal("perf L6 n=6 ms=12.0 max=2.0", lines[2])
        advance()
        assert.are.equal(5, #lines, "no activity, no line")
        perf:Record("L1", 1)
        assert.are.equal(1, #timers, "a new report timer after activity")
    end)

    it("times the callbacks of the timer wrapper", function()
        local ran = 0
        perf:After(3, function()
            now = now + 4
            ran = ran + 1
        end)
        assert.are.equal(1, #timers)
        timers[1].fn()
        assert.are.equal(1, ran)
        assert.are.equal(0, #lines)
        perf:Set(true)
        timers = {}
        perf:After(3, function()
            now = now + 4
            ran = ran + 1
        end)
        local wrapped = timers[1]
        timers = {}
        wrapped.fn()
        advance()
        assert.are.equal(1, #lines)
        assert.are.equal("perf timer Shared/X.lua:7 n=1 ms=4.0 max=4.0", lines[1])
    end)

    it("passes an error of a timed callback on unchanged", function()
        perf:Set(true)
        timers = {}
        local problem = { text = "boom" }
        perf:After(1, function()
            error(problem, 0)
        end)
        local ok, err = pcall(timers[1].fn)
        assert.is_false(ok)
        assert.are.equal(problem, err)
    end)

    it("times every handler of the bus through the time hook", function()
        local bus = ns.EventBus.New({
            clock = function()
                return now
            end,
        })
        bus:Subscribe("EV", "Owner.A", function()
            now = now + 3
        end)
        perf = ns.Perf.New({
            clock = function()
                return now
            end,
            after = function(seconds, fn)
                timers[#timers + 1] = { seconds = seconds, fn = fn }
            end,
            write = function(line)
                lines[#lines + 1] = line
            end,
            onChange = function(on)
                bus:SetTimeHook(on and function(event, owner, ms)
                    perf:Record(event .. " " .. owner, ms)
                end or nil)
            end,
        })
        bus:Emit("EV")
        advance()
        assert.are.equal(0, #lines)
        perf:Set(true)
        bus:Emit("EV")
        bus:Emit("EV")
        advance()
        assert.are.same({ "perf EV Owner.A n=2 ms=6.0 max=3.0" }, lines)
        perf:Set(false)
        bus:Emit("EV")
        assert.are.equal(0, #timers)
    end)
end)