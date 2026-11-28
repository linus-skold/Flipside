local manifest = require("Tests.manifest")

local ME, ALT, FAR = "Me-Realm", "Alt-Realm", "Far-Other"

local function realmOf(char)
    return char:match("^[^-]+%-(.+)$") or "?"
end

describe("LedgerFilter", function()
    local ns, Filter

    before_each(function()
        ns = {}
        assert(loadfile(manifest.path("LedgerFilter")))("Flipside", ns)
        Filter = ns.LedgerFilter
    end)

    it("makes store options: all characters give no char", function()
        local options = Filter.StoreOptions({ char = "all", range = "7" }, 1000, function(range, now)
            return range == "7" and now - 5 or nil
        end)
        assert.is_nil(options.char)
        assert.are.equal(995, options.fromTime)
        local one = Filter.StoreOptions({ char = ME, range = "all" }, 1000, function()
            return nil
        end)
        assert.are.equal(ME, one.char)
        assert.is_nil(one.fromTime)
    end)

    it("keeps the chosen character only, or every character of the server", function()
        local one = Filter.KeepChar({ char = ME, range = "7" }, realmOf)
        assert.is_true(one(ME))
        assert.is_false(one(ALT))
        local everyone = Filter.KeepChar({ char = "all" }, realmOf)
        assert.is_true(everyone(ME))
        assert.is_true(everyone(FAR))
        local server = Filter.KeepChar({ char = "all", realm = "Realm" }, realmOf)
        assert.is_true(server(ME))
        assert.is_true(server(ALT))
        assert.is_false(server(FAR))
    end)

    it("makes a signature that changes with each part of the filter", function()
        local base = Filter.Signature({ char = "all", range = "7" })
        assert.are_not.equal(base, Filter.Signature({ char = ME, range = "7" }))
        assert.are_not.equal(base, Filter.Signature({ char = "all", range = "30" }))
        assert.are_not.equal(base, Filter.Signature({ char = "all", range = "7", realm = "Realm" }))
    end)

    describe("Lists", function()
        local function text(char)
            return "T:" .. char
        end

        it("lists all, the current character, the known ones and the chosen one without a server filter", function()
            local filter = { char = "Gone-Realm", range = "7" }
            local lists = Filter.Lists(filter, { characters = { ALT, ME }, current = ME, charText = text })
            assert.is_nil(lists.realmItems)
            local values = {}
            for _, item in ipairs(lists.charItems) do
                values[#values + 1] = item.value
            end
            assert.are.same({ "all", ME, ALT, "Gone-Realm" }, values)
            assert.are.equal("All characters", lists.charItems[1].text)
            assert.are.equal("T:" .. ME, lists.charItems[2].text)
        end)

        it("lists the servers with the current one first and the unknown one last", function()
            local filter = { char = "all", realm = "Realm", range = "7" }
            local lists = Filter.Lists(filter, {
                characters = { FAR, ME, ALT, "Old" }, current = ME, currentRealm = "Realm", realmOf = realmOf,
                charText = text,
            })
            local realms = {}
            for _, item in ipairs(lists.realmItems) do
                realms[#realms + 1] = item.value
            end
            assert.are.same({ "Realm", "Other", "?" }, realms)
            local chars = {}
            for _, item in ipairs(lists.charItems) do
                chars[#chars + 1] = item.value
            end
            assert.are.same({ "all", ME, ALT }, chars)
        end)

        it("falls back to the current server and all characters when the saved choice has no data", function()
            local filter = { char = FAR, realm = "Gone", range = "7" }
            Filter.Lists(filter, {
                characters = { ME }, current = ME, currentRealm = "Realm", realmOf = realmOf, charText = text,
            })
            assert.are.equal("Realm", filter.realm)
            assert.are.equal("all", filter.char)
        end)

        it("resets a chosen character that is not on the server", function()
            local filter = { char = FAR, realm = "Realm", range = "7" }
            Filter.Lists(filter, {
                characters = { ME, FAR }, current = ME, currentRealm = "Realm", realmOf = realmOf, charText = text,
            })
            assert.are.equal("all", filter.char)
        end)

        it("uses the server text function", function()
            local filter = { char = "all", realm = "Realm", range = "7" }
            local lists = Filter.Lists(filter, {
                characters = { ME }, current = ME, currentRealm = "Realm", realmOf = realmOf, charText = text,
                realmText = function(realm)
                    return "S:" .. realm
                end,
            })
            assert.are.equal("S:Realm", lists.realmItems[1].text)
        end)
    end)
end)
