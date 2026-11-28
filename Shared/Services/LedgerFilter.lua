local _, ns = ...

-- The character, server and date range filter of the ledger pages (SPEC 5.8, 5.8a). Pure: no frame code.
-- filter: { char = name or "all", range = key, realm = server or nil }. realm is set only with the server filter (TBC).
local LedgerFilter = {}
ns.LedgerFilter = LedgerFilter

LedgerFilter.ALL = "all"
LedgerFilter.UNKNOWN_REALM = "?"

-- The store options of a filter: { char = name or nil, fromTime = number or nil }. rangeStart(range, now) gives the
-- first second of the range (LedgerPage.RangeStart).
function LedgerFilter.StoreOptions(filter, now, rangeStart)
    local char = filter.char
    if char == LedgerFilter.ALL then
        char = nil
    end
    return { char = char, fromTime = rangeStart(filter.range, now) }
end

-- Returns a function that says if a character counts: with a chosen character only that one, else every character
-- of the server filter (or every character if the filter has no server). realmOf(char) gives the server.
function LedgerFilter.KeepChar(filter, realmOf)
    return function(char)
        if filter.char ~= LedgerFilter.ALL then
            return char == filter.char
        end
        return filter.realm == nil or realmOf(char) == filter.realm
    end
end

-- A text that changes when the filter changes.
function LedgerFilter.Signature(filter)
    return table.concat({ tostring(filter.char), tostring(filter.realm), tostring(filter.range) }, "|")
end

-- Builds the items of the server and character drop-downs. It changes filter.realm and filter.char to a valid
-- choice (a saved choice with no records falls back to the defaults). args:
--   characters: the known characters, current: the current character, currentRealm, realmOf(char),
--   charText(char): the text of a character, realmText(realm): the text of a server (optional).
-- Returns { realmItems (nil without the server filter), charItems }.
function LedgerFilter.Lists(filter, args)
    local ALL = LedgerFilter.ALL
    local result = {}
    if filter.realm == nil then
        local items = { { value = ALL, text = "All characters" } }
        local seen = { [ALL] = true }
        local function add(name)
            if name and not seen[name] then
                seen[name] = true
                items[#items + 1] = { value = name, text = args.charText(name) }
            end
        end
        add(args.current)
        for _, name in ipairs(args.characters or {}) do
            add(name)
        end
        add(filter.char)
        result.charItems = items
        return result
    end
    local byRealm, realms = {}, {}
    local function addRealm(realm)
        if not byRealm[realm] then
            byRealm[realm] = {}
            realms[#realms + 1] = realm
        end
        return byRealm[realm]
    end
    local currentRealm = args.currentRealm
    if currentRealm then
        addRealm(currentRealm)
    end
    for _, name in ipairs(args.characters or {}) do
        local list = addRealm(args.realmOf(name))
        list[#list + 1] = name
    end
    local unknown = LedgerFilter.UNKNOWN_REALM
    table.sort(realms, function(a, b)
        if (a == currentRealm) ~= (b == currentRealm) then
            return a == currentRealm
        end
        if (a == unknown) ~= (b == unknown) then
            return b == unknown
        end
        return a < b
    end)
    if not byRealm[filter.realm] then
        filter.realm = currentRealm or realms[1] or unknown
        filter.char = ALL
    end
    local realmItems = {}
    for _, realm in ipairs(realms) do
        local text = realm
        if args.realmText then
            text = args.realmText(realm) or realm
        end
        realmItems[#realmItems + 1] = { value = realm, text = text }
    end
    local charItems = { { value = ALL, text = "All" } }
    local found = filter.char == ALL
    for _, name in ipairs(byRealm[filter.realm] or {}) do
        found = found or name == filter.char
        charItems[#charItems + 1] = { value = name, text = args.charText(name) }
    end
    if not found then
        filter.char = ALL
    end
    result.realmItems, result.charItems = realmItems, charItems
    return result
end
