local _, ns = ...

-- The perf counter (SPEC 7.5, /flip perf). When it is on, it sums the time of the event handlers and of the timer
-- callbacks for each label. Once each second, while there was activity, it writes one line for each of the slowest
-- labels: "perf <label> n=<count> ms=<total> max=<max>". When it is off, it costs one flag test for each timer.
local Perf = {}
ns.Perf = Perf

-- The number of labels that one report writes.
Perf.TOP = 5
-- The seconds between two reports.
Perf.INTERVAL = 1

local Counter = {}
Counter.__index = Counter

-- deps: clock() (milliseconds), after(seconds, fn) (the client timer), write(line), onChange(on) (optional: the
-- bus sets or clears its time hook here), stack() (optional: the caller of a timer, as a short text).
function Perf.New(deps)
    return setmetatable({ _deps = deps, _on = false, _sums = {}, _waiting = false }, Counter)
end

function Counter:Enabled()
    return self._on
end

-- Set the state. A change to off drops the sums that were not written.
function Counter:Set(on)
    on = on and true or false
    if on == self._on then
        return
    end
    self._on = on
    if not on then
        self._sums = {}
    end
    if self._deps.onChange then
        self._deps.onChange(on)
    end
end

function Counter:Toggle()
    self:Set(not self._on)
    return self._on
end

-- Write the slowest labels and clear the sums.
function Counter:Flush()
    self._waiting = false
    local list = {}
    for label, sum in pairs(self._sums) do
        list[#list + 1] = { label = label, n = sum.n, ms = sum.ms, max = sum.max }
    end
    self._sums = {}
    table.sort(list, function(a, b)
        if a.ms ~= b.ms then
            return a.ms > b.ms
        end
        return a.label < b.label
    end)
    for index = 1, math.min(Perf.TOP, #list) do
        local row = list[index]
        self._deps.write(string.format("perf %s n=%d ms=%.1f max=%.1f", row.label, row.n, row.ms, row.max))
    end
end

-- Add one measure. A report follows in INTERVAL seconds.
function Counter:Record(label, ms)
    if not self._on then
        return
    end
    local sum = self._sums[label]
    if not sum then
        sum = { n = 0, ms = 0, max = 0 }
        self._sums[label] = sum
    end
    sum.n = sum.n + 1
    sum.ms = sum.ms + ms
    if ms > sum.max then
        sum.max = ms
    end
    if not self._waiting then
        self._waiting = true
        self._deps.after(Perf.INTERVAL, function()
            self:Flush()
        end)
    end
end

-- A timer like the client timer. With the counter on, it times the callback and counts it under the place that
-- scheduled it. With the counter off, it passes fn on unchanged.
function Counter:After(seconds, fn)
    if not self._on or type(fn) ~= "function" then
        return self._deps.after(seconds, fn)
    end
    local label = "timer " .. tostring(self._deps.stack and self._deps.stack() or "?")
    local clock = self._deps.clock
    return self._deps.after(seconds, function(...)
        local started = clock()
        local ok, err = pcall(fn, ...)
        self:Record(label, clock() - started)
        if not ok then
            error(err, 0)
        end
    end)
end
