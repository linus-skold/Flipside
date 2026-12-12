local _, ns = ...

local Holdings = {}
ns.Holdings = Holdings

local STORE_KEY = "holdings"
local VERSION = 1
local LOCATIONS = { "bags", "bank", "mail", "auctions" }
local IS_LOCATION = {}
for _, location in ipairs(LOCATIONS) do
    IS_LOCATION[location] = true
end

local H = {}
H.__index = H

local function IsCount(value)
    return type(value) == "number" and value > 0 and value % 1 == 0 and value ~= math.huge
end

-- Returns the stored value of a character, or an empty one if it is not valid.
function H:_Read(character)
    local stored = self._db:GetFor(character, STORE_KEY)
    if type(stored) ~= "table" or type(stored.locations) ~= "table" then
        return { version = VERSION, locations = {} }
    end
    return stored
end

local function Add(map, key, character, location, count)
    local byCharacter = map[key]
    if not byCharacter then
        byCharacter = {}
        map[key] = byCharacter
    end
    local counts = byCharacter[character]
    if not counts then
        counts = {}
        byCharacter[character] = counts
    end
    counts[location] = (counts[location] or 0) + count
end

-- Returns the class file of a stored value (for example MAGE), or nil for old data.
local function ClassOf(stored)
    local class = stored.class
    return type(class) == "string" and class:match("^%u+$") and class or nil
end

-- Builds the count maps of one character: { exact, base, seen, class }.
function H:_BuildCharacter(character)
    local sub = { exact = {}, base = {}, seen = {}, class = ClassOf(self:_Read(character)) }
    for _, location in ipairs(LOCATIONS) do
        local data = self:_Read(character).locations[location]
        if type(data) == "table" and type(data.items) == "table" then
            sub.seen[location] = data.seen
            for key, count in pairs(data.items) do
                local parsed = ns.ItemString.ParseKey(key)
                if parsed and IsCount(count) then
                    Add(sub.exact, key, character, location, count)
                    Add(sub.base, string.format("%d", parsed.itemID), character, location, count)
                end
            end
        end
    end
    return sub
end

-- Builds the count maps of all characters once. A change builds again only the maps of the character that changed.
function H:_Index()
    if self._index then
        return self._index
    end
    local index = { characters = {} }
    for _, character in ipairs(self._db:ListCharacters()) do
        index.characters[character] = self:_BuildCharacter(character)
    end
    self._index = index
    return index
end

-- The data of one character changed: build its maps again. With no index yet, the next Count builds all.
function H:_Rebuild(character)
    if self._index then
        self._index.characters[character] = self:_BuildCharacter(character)
    end
end

-- A character has no data any more: drop its maps.
function H:_Drop(character)
    if self._index then
        self._index.characters[character] = nil
    end
end
function Holdings.New(db, options)
    if type(db) ~= "table" then
        error("db must be a table", 2)
    end
    options = options or {}
    if type(options.character) ~= "string" or options.character == "" then
        error("options.character must be a string", 2)
    end
    if type(options.clock) ~= "function" then
        error("options.clock must be a function", 2)
    end
    return setmetatable({
        _db = db,
        _character = options.character,
        _clock = options.clock,
    }, H)
end

-- Replaces one location of the current character. Returns false if the DB is read-only.
function H:SetLocation(location, items)
    if not IS_LOCATION[location] then
        error("invalid location", 2)
    end
    if type(items) ~= "table" then
        error("items must be a table", 2)
    end
    local clean = {}
    for key, count in pairs(items) do
        if IsCount(count) and ns.ItemString.ParseKey(key) then
            clean[key] = count
        end
    end
    local current = self:_Read(self._character)
    local copy = { version = VERSION, locations = {} }
    for name, data in pairs(current.locations) do
        copy.locations[name] = data
    end
    copy.class = current.class
    copy.locations[location] = { seen = self._clock(), items = clean }
    local ok = self._db:SetFor(self._character, STORE_KEY, copy)
    self:_Rebuild(self._character)
    return ok
end

local function IsBaseKey(parsed)
    return parsed.suffixID == 0 and #parsed.bonusIDs == 0
end

function H:Count(key)
    local result = { total = 0, characters = {} }
    local parsed = ns.ItemString.ParseKey(key)
    if not parsed then
        return result
    end
    local index = self:_Index()
    local base = IsBaseKey(parsed)
    local lookup = base and string.format("%d", parsed.itemID) or key
    for character, sub in pairs(index.characters) do
        local counts = (base and sub.base or sub.exact)[lookup]
        counts = counts and counts[character]
        if counts then
            local entry = { name = character, class = sub.class, total = 0, bags = 0, bank = 0, mail = 0,
                auctions = 0, seen = {} }
            for _, location in ipairs(LOCATIONS) do
                local n = counts[location] or 0
                entry[location] = n
                entry.total = entry.total + n
                entry.seen[location] = sub.seen[location]
            end
            result.total = result.total + entry.total
            result.characters[#result.characters + 1] = entry
        end
    end
    table.sort(result.characters, function(a, b)
        if a.total ~= b.total then
            return a.total > b.total
        end
        return a.name < b.name
    end)
    return result
end

function H:CountInBags(key)
    local parsed = ns.ItemString.ParseKey(key)
    if not parsed then
        return 0
    end
    local sub = self:_Index().characters[self._character]
    if not sub then
        return 0
    end
    local base = IsBaseKey(parsed)
    local lookup = base and string.format("%d", parsed.itemID) or key
    local byCharacter = (base and sub.base or sub.exact)[lookup]
    local counts = byCharacter and byCharacter[self._character]
    return counts and counts.bags or 0
end

-- Saves the class file of the current character (from UnitClass). Returns false if it is not valid or not saved.
function H:SetClass(class)
    if type(class) ~= "string" or not class:match("^%u+$") then
        return false
    end
    local current = self:_Read(self._character)
    if current.class == class then
        return true
    end
    local copy = { version = VERSION, class = class, locations = {} }
    for name, data in pairs(current.locations) do
        copy.locations[name] = data
    end
    local ok = self._db:SetFor(self._character, STORE_KEY, copy)
    self:_Rebuild(self._character)
    return ok
end

-- Removes the holdings of one character; keeps its other keys.
function H:Forget(character)
    local ok = self._db:RemoveFor(character, STORE_KEY)
    -- The saved surname (CharacterName) would keep the character in the list.
    self._db:RemoveFor(character, ns.CharacterName and ns.CharacterName.SETTING_KEY or "surname")
    self:_Drop(character)
    return ok
end

function H:Characters()
    return self._db:ListCharacters()
end
