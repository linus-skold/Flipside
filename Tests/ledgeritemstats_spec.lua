local manifest = require("Tests.manifest")

local DAY = 86400
local NOW = 400 * DAY + 7200
local ME, ALT = "Me-Realm", "Alt-Realm"

describe("LedgerItemStats", function()
    local ns, Stats

    before_each(function()
        ns = {}
        for _, name in ipairs({ "ItemString", "LedgerRecord", "LedgerItemTotal", "LedgerItemStats" }) do
            assert(loadfile(manifest.path(name)))("Flipside", ns)
        end
        Stats = ns.LedgerItemStats
    end)

    local function rec(fields)
        fields.char = fields.char or ME
        fields.time = fields.time or NOW - 60
        return fields
    end

    local function sale(item, qty, money, extra)
        return rec({ type = "sale", source = "ahSale", item = item, qty = qty, money = money, cut = (extra or {}).cut,
            deposit = (extra or {}).deposit, char = (extra or {}).char })
    end

    local function buy(item, qty, money)
        return rec({ type = "purchase", source = "ahPurchase", item = item, qty = qty, money = money })
    end

    local function keysOf(entries)
        local out = {}
        for _, entry in ipairs(entries) do
            out[#out + 1] = entry.key
        end
        return out
    end

    describe("Build", function()
        it("groups the records by item in one pass and sorts by net, highest first", function()
            local entries = Stats.Build({
                sale("100", 2, 5000),
                buy("100", 1, 1000),
                sale("101", 1, 300),
                buy("102", 1, 900),
            })
            assert.are.same({ "100", "101", "102" }, keysOf(entries))
            assert.are.equal(4000, entries[1].net)
            assert.are.equal(300, entries[2].net)
            assert.are.equal(-900, entries[3].net)
            assert.are.equal(100, entries[1].itemID)
        end)

        it("gives each entry the same net as LedgerItemTotal for that item", function()
            local records = {
                rec({ type = "post", source = "ahPost", item = "100", qty = 1, deposit = 50 }),
                rec({ type = "expense", source = "ahDeposit", item = "100", qty = 1, money = 50 }),
                sale("100", 2, 950, { cut = 50, deposit = 10 }),
                buy("100", 3, 400),
                sale("101", 1, 70),
            }
            local entries = Stats.Build(records)
            for _, entry in ipairs(entries) do
                local direct = ns.LedgerItemTotal.Compute(records, nil, entry.key)
                assert.are.equal(direct.net, entry.net)
                assert.are.same(direct, entry.total)
            end
        end)

        it("leaves out records that are not auction records, and logs, and records with no item", function()
            local entries = Stats.Build({
                rec({ type = "loot", source = "loot", item = "300", qty = 3 }),
                rec({ type = "expense", source = "repair", money = 200 }),
                rec({ type = "log", item = "100", qty = 1, action = "post next" }),
                rec({ type = "sale", source = "ahSale", item = "", qty = 1, money = 5 }),
                sale("100", 1, 10),
            })
            assert.are.same({ "100" }, keysOf(entries))
        end)

        it("keeps an item that has only expired or cancelled records", function()
            local entries = Stats.Build({
                rec({ type = "expired", source = "ahExpired", item = "100", qty = 2 }),
                rec({ type = "cancelled", source = "ahCancelled", item = "101", qty = 1 }),
            })
            assert.are.equal(2, #entries)
            assert.are.equal(0, entries[1].net)
        end)

        it("counts the post records of an item", function()
            local entries = Stats.Build({
                rec({ type = "post", source = "ahPost", item = "100", qty = 5, deposit = 10 }),
                rec({ type = "post", source = "ahPost", item = "100", qty = 5, deposit = 10 }),
            })
            assert.are.equal(2, entries[1].posts)
            assert.are.equal(10, entries[1].total.postedQty)
        end)

        it("keeps a variant key apart from the plain item", function()
            local entries = Stats.Build({ sale("100", 1, 10), sale("100#s5", 1, 20) })
            assert.are.equal(2, #entries)
            assert.are.equal(100, entries[1].itemID)
            assert.are.equal(100, entries[2].itemID)
        end)

        it("skips characters that keepChar refuses", function()
            local entries = Stats.Build({
                sale("100", 1, 10, { char = ME }),
                sale("100", 1, 90, { char = ALT }),
            }, { keepChar = function(char)
                return char == ALT
            end })
            assert.are.equal(1, #entries)
            assert.are.equal(90, entries[1].net)
        end)

        it("takes the item name of a record", function()
            local entries = Stats.Build({
                rec({ type = "sale", source = "ahSale", item = "100", qty = 1, money = 5, itemName = "Linen" }),
            })
            assert.are.equal("Linen", entries[1].name)
        end)

        it("returns an empty list for no records", function()
            assert.are.same({}, Stats.Build({}))
            assert.are.same({}, Stats.Build(nil))
        end)

        it("calls the checkpoint for a job, and calls Compute once for each item", function()
            local records = {}
            for index = 1, 450 do
                records[index] = sale(tostring(100 + index % 90), 1, 10)
            end
            local units, calls = 0, 0
            local real = ns.LedgerItemTotal.Compute
            ns.LedgerItemTotal.Compute = function(...)
                calls = calls + 1
                return real(...)
            end
            local entries = Stats.Build(records, { checkpoint = function(count)
                units = units + count
            end })
            assert.are.equal(90, #entries)
            assert.are.equal(90, calls)
            assert.is_true(units >= 400)
        end)
    end)

    describe("ParseQuery", function()
        it("reads an empty text as all", function()
            assert.are.equal("all", Stats.ParseQuery("   ").kind)
            assert.are.equal("all", Stats.ParseQuery(nil).kind)
        end)

        it("reads a number as an item ID", function()
            assert.are.same({ kind = "id", itemID = 2589 }, Stats.ParseQuery(" 2589 "))
        end)

        it("reads an item link as an item ID", function()
            local link = "|cffffffff|Hitem:2589::::::::60:::::|h[Linen Cloth]|h|r"
            assert.are.same({ kind = "id", itemID = 2589 }, Stats.ParseQuery(link))
            assert.are.same({ kind = "id", itemID = 2589 }, Stats.ParseQuery("item:2589:0:0"))
        end)

        it("reads other text as a lower case name", function()
            assert.are.same({ kind = "name", text = "linen cl" }, Stats.ParseQuery("Linen Cl"))
        end)
    end)

    describe("Filter", function()
        local entries
        local names = { [100] = "Linen Cloth", [101] = "Wool Cloth", [102] = "Iron Bar" }

        before_each(function()
            entries = Stats.Build({ sale("100", 1, 30), sale("101", 1, 20), sale("102", 1, 10), sale("100#s5", 1, 5) })
        end)

        local function nameOf(entry)
            return names[entry.itemID]
        end

        it("returns all entries for an empty search", function()
            assert.are.equal(4, #Stats.Filter(entries, "", nameOf))
        end)

        it("matches a part of the name, ignoring case", function()
            assert.are.same({ "100", "101", "100#s5" }, keysOf(Stats.Filter(entries, "CLOTH", nameOf)))
            assert.are.same({ "102" }, keysOf(Stats.Filter(entries, "iron", nameOf)))
        end)

        it("matches an item link and an item ID, with the variants of the item", function()
            assert.are.same({ "100", "100#s5" }, keysOf(Stats.Filter(entries, "100", nameOf)))
            local link = "|cff1eff00|Hitem:102::::::::60:::::|h[Iron Bar]|h|r"
            assert.are.same({ "102" }, keysOf(Stats.Filter(entries, link, nameOf)))
        end)

        it("returns nothing for a text with no match", function()
            assert.are.same({}, Stats.Filter(entries, "silk", nameOf))
            assert.are.same({}, Stats.Filter(entries, "999", nameOf))
        end)

        it("matches the name of the record or the fallback text when the client has no name", function()
            local plain = Stats.Build({
                rec({ type = "sale", source = "ahSale", item = "7", qty = 1, money = 5, itemName = "Mystery" }),
                sale("8", 1, 5),
            })
            assert.are.same({ "7" }, keysOf(Stats.Filter(plain, "myst")))
            assert.are.same({ "8" }, keysOf(Stats.Filter(plain, "item 8")))
        end)
    end)

    describe("Sort", function()
        local entries

        before_each(function()
            entries = Stats.Build({ sale("100", 1, 30), sale("101", 1, 20), buy("102", 1, 10), sale("103", 1, 20) })
        end)

        local names = { [100] = "bravo", [101] = "Alpha", [102] = "charlie", [103] = "Delta" }
        local function nameOf(entry)
            return names[entry.itemID]
        end

        it("sorts by net in both directions, with the key as the tie break", function()
            assert.are.same({ "100", "101", "103", "102" }, keysOf(Stats.Sort(entries, "net", true)))
            assert.are.same({ "102", "101", "103", "100" }, keysOf(Stats.Sort(entries, "net", false)))
        end)

        it("sorts by name, ignoring case", function()
            assert.are.same({ "101", "100", "102", "103" }, keysOf(Stats.Sort(entries, "name", false, nameOf)))
            assert.are.same({ "103", "102", "100", "101" }, keysOf(Stats.Sort(entries, "name", true, nameOf)))
        end)

        it("does not change the list that it gets", function()
            local before = keysOf(entries)
            Stats.Sort(entries, "name", true, nameOf)
            assert.are.same(before, keysOf(entries))
        end)
    end)

    describe("Detail", function()
        it("gives the averages and the margin per item", function()
            local total = ns.LedgerItemTotal.Compute({
                buy("100", 4, 400),
                sale("100", 2, 380, { cut = 20 }),
            }, nil, "100")
            local detail = Stats.Detail(total)
            assert.are.equal(100, detail.avgBought)
            assert.are.equal(190, detail.avgSoldNet)
            assert.are.equal(200, detail.avgSoldGross)
            assert.are.equal(400, detail.gross)
            assert.are.equal(90, detail.margin)
        end)

        it("gives no margin when one side is missing", function()
            local onlySold = Stats.Detail(ns.LedgerItemTotal.Compute({ sale("100", 1, 50) }, nil, "100"))
            assert.is_nil(onlySold.avgBought)
            assert.is_nil(onlySold.margin)
            local onlyBought = Stats.Detail(ns.LedgerItemTotal.Compute({ buy("100", 1, 50) }, nil, "100"))
            assert.is_nil(onlyBought.avgSoldNet)
            assert.is_nil(onlyBought.margin)
        end)

        it("gives a negative margin for a loss", function()
            local detail = Stats.Detail(ns.LedgerItemTotal.Compute({ buy("100", 1, 500), sale("100", 1, 300) }, nil,
                "100"))
            assert.are.equal(-200, detail.margin)
        end)

        it("gives no average for an unknown sold quantity", function()
            local detail = Stats.Detail(ns.LedgerItemTotal.Compute({
                rec({ type = "sale", source = "ahSale", item = "100", money = 50 }),
            }, nil, "100"))
            assert.is_nil(detail.avgSoldNet)
        end)
    end)

    describe("Prices", function()
        it("gives both prices, the difference and the percent", function()
            local prices = Stats.Prices("100", function()
                return 50
            end, function()
                return 60
            end)
            assert.are.equal(50, prices.market)
            assert.are.equal(60, prices.recent)
            assert.are.equal(10, prices.diff)
            assert.are.equal(20, prices.percent)
        end)

        it("gives a negative difference", function()
            local prices = Stats.Prices("100", function()
                return 80
            end, function()
                return 60
            end)
            assert.are.equal(-20, prices.diff)
            assert.are.equal(-25, prices.percent)
        end)

        it("gives no difference when a price is missing or a reader fails", function()
            local prices = Stats.Prices("100", function()
                return nil
            end, function()
                return 60
            end)
            assert.is_nil(prices.market)
            assert.are.equal(60, prices.recent)
            assert.is_nil(prices.diff)
            prices = Stats.Prices("100", function()
                error("boom")
            end, nil)
            assert.is_nil(prices.market)
            assert.is_nil(prices.recent)
        end)

        it("gives no percent when the market price is 0", function()
            local prices = Stats.Prices("100", function()
                return 0
            end, function()
                return 5
            end)
            assert.are.equal(5, prices.diff)
            assert.is_nil(prices.percent)
        end)
    end)

    describe("Stock", function()
        local holdings = {
            Count = function(_, key)
                assert.are.equal("100", key)
                return { total = 12, characters = {
                    { name = ME, bags = 3, bank = 2, mail = 1, auctions = 4 },
                    { name = ALT, bags = 1, bank = 0, mail = 0, auctions = 0 },
                } }
            end,
        }

        it("counts bags, bank and mail of every character, not the auctions", function()
            local stock = Stats.Stock("100", holdings, function()
                return 50
            end)
            assert.are.equal(7, stock.qty)
            assert.are.equal(50, stock.unit)
            assert.are.equal(350, stock.value)
        end)

        it("counts only the characters that keepChar accepts", function()
            local stock = Stats.Stock("100", holdings, function()
                return 10
            end, function(name)
                return name == ALT
            end)
            assert.are.equal(1, stock.qty)
            assert.are.equal(10, stock.value)
        end)

        it("gives the quantity and no value when the market price is missing", function()
            local stock = Stats.Stock("100", holdings, function()
                return nil
            end)
            assert.are.equal(7, stock.qty)
            assert.is_nil(stock.unit)
            assert.is_nil(stock.value)
        end)

        it("does not stop on an error of the price reader", function()
            local stock = Stats.Stock("100", holdings, function()
                error("boom")
            end)
            assert.are.equal(7, stock.qty)
            assert.is_nil(stock.value)
        end)

        it("values the stock at the recent price too", function()
            local stock = Stats.Stock("100", holdings, function()
                return 50
            end, nil, function()
                return 60
            end)
            assert.are.equal(60, stock.recent)
            assert.are.equal(420, stock.recentValue)
        end)

        it("gives no recent value when the recent price is missing", function()
            local stock = Stats.Stock("100", holdings, function()
                return 50
            end, nil, function()
                return nil
            end)
            assert.is_nil(stock.recent)
            assert.is_nil(stock.recentValue)
            assert.are.equal(350, stock.value)
        end)

        it("gives nil without holdings", function()
            assert.is_nil(Stats.Stock("100", nil, nil))
        end)
    end)
end)
