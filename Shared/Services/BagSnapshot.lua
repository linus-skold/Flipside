local _, ns = ...

-- A cache for the container reads of the client. The inventory capture, the auto rules and the mailing view read the
-- bags after the same BAG_UPDATE_DELAYED burst. They read through one snapshot, so the client is called once for each
-- bag and slot in a burst. The cache is empty again after BAG_UPDATE_DELAYED. ITEM_LOCK_CHANGED (bag, slot) clears only
-- that slot, because the lock flag is the only data that it changes. The event comes many times in one mail take.
local BagSnapshot = {}
ns.BagSnapshot = BagSnapshot

local OWNER = "Flipside.BagSnapshot"
BagSnapshot.EVENTS = { "BAG_UPDATE_DELAYED", "ITEM_LOCK_CHANGED" }

-- api: { numSlots(bag), itemInfo(bag, slot) }. bus is optional: with it, the cache clears on the events above.
-- Returns { numSlots, itemInfo, Invalidate, calls } where numSlots and itemInfo have the signature of the api.
-- calls is the count of client calls so far.
function BagSnapshot.New(api, bus)
    local snapshot = { calls = 0 }
    local counts, infos = {}, {}

    function snapshot.Invalidate()
        counts, infos = {}, {}
    end

    function snapshot.numSlots(bag)
        local count = counts[bag]
        if count == nil then
            count = api.numSlots(bag) or 0
            snapshot.calls = snapshot.calls + 1
            counts[bag] = count
        end
        return count
    end

    function snapshot.itemInfo(bag, slot)
        local bagInfos = infos[bag]
        if not bagInfos then
            bagInfos = {}
            infos[bag] = bagInfos
        end
        local info = bagInfos[slot]
        if info == nil then
            info = api.itemInfo(bag, slot) or false
            snapshot.calls = snapshot.calls + 1
            bagInfos[slot] = info
        end
        return info or nil
    end

    -- bag and slot of the event. An event with a bag and no slot is an equipment slot: it changes no bag data.
    local function onLock(_, bag, slot)
        if bag == nil then
            snapshot.Invalidate()
        elseif slot ~= nil and infos[bag] then
            infos[bag][slot] = nil
        end
    end

    if bus then
        bus:Subscribe("BAG_UPDATE_DELAYED", OWNER, snapshot.Invalidate)
        bus:Subscribe("ITEM_LOCK_CHANGED", OWNER, onLock)
    end
    return snapshot
end
