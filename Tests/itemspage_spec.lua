local manifest = require("Tests.manifest")
local mock = require("Tests.wow_mock")

local KIT = { "Theme", "Window", "Widgets", "MoneyInput", "Tabs", "List", "Columns", "Combat", "Graph" }
local CORE = {
    "EventBus", "ItemString", "SettingsDB", "LedgerRecord", "LedgerBuffer", "LedgerStore", "LedgerLoader",
    "LedgerBalance", "LedgerCsv", "LedgerItemTotal", "LedgerItemStats", "LedgerFilter",
}

local DAY = 86400
local NOW = 400 * DAY + 7200
local ME, ALT = "Me-Realm", "Alt-Realm"
local GREEN, RED = "|cff40ff40", "|cffff4040"

local function load()
    local ns = {}
    for _, name in ipairs(KIT) do
        assert(loadfile(manifest.path(name)))("Flipside", ns)
    end
    for _, name in ipairs(CORE) do
        assert(loadfile(manifest.path(name)))("Flipside", ns)
    end
    for _, name in ipairs({ "RowTooltip", "LedgerPage", "LinkInsert", "ItemsPage", "MainWindow" }) do
        assert(loadfile(manifest.path(name)))("Flipside", ns)
    end
    return ns
end

-- The ledger: item 100 has every kind of record, 101 is a loss, 102 is old (outside 30 days).
local function seed()
    local function rec(fields)
        fields.char = fields.char or ME
        fields.item = fields.item or ""
        fields.qty = fields.qty or 0
        fields.money = fields.money or 0
        return fields
    end
    local mine = {
        rec({ time = NOW - 3600, type = "sale", source = "ahSale", item = "100", qty = 2, money = 5000, cut = 100 }),
        rec({ time = NOW - 3500, type = "purchase", source = "ahPurchase", item = "100", qty = 1, money = 1000 }),
        rec({ time = NOW - 7200, type = "post", source = "ahPost", item = "100", qty = 3, buyout = 9000,
            deposit = 90 }),
        rec({ time = NOW - 7100, type = "expense", source = "ahDeposit", item = "100", qty = 3, money = 90 }),
        rec({ time = NOW - 3000, type = "expired", source = "ahExpired", item = "100", qty = 1 }),
        rec({ time = NOW - 20 * DAY, type = "sale", source = "ahSale", item = "101", qty = 1, money = 700 }),
        rec({ time = NOW - 20 * DAY, type = "purchase", source = "ahPurchase", item = "101", qty = 2, money = 1500 }),
        rec({ time = NOW - 100 * DAY, type = "sale", source = "ahSale", item = "102", qty = 1, money = 400 }),
        rec({ time = NOW - 1300, type = "loot", source = "loot", item = "300", qty = 3 }),
    }
    local other = {
        { time = NOW - 2 * DAY, char = ALT, type = "sale", source = "ahSale", item = "100", qty = 1, money = 1000 },
    }
    return { records = { EU = { standard = { [ME] = mine, [ALT] = other } } } }
end

describe("ItemsPage", function()
    local ns, bus, db, loader, saved, combat, loadResult, ensureCalls, page, initializers
    local info, requests, afterQueue, jobs, holdings

    local function setup()
        mock.reset()
        mock.serverBase = NOW
        mock.clock = 0
        local real = _G.ScrollUtil.InitScrollBoxListWithScrollBar
        initializers = {}
        _G.ScrollUtil.InitScrollBoxListWithScrollBar = function(box, bar, view)
            real(box, bar, view)
            initializers[box] = view
        end
        ns = load()
        combat, loadResult, ensureCalls = false, { true }, 0
        saved = seed()
        bus = ns.EventBus.New()
        db = ns.SettingsDB.New({}, {
            character = ME,
            schemaVersion = 1,
            defaults = { account = ns.LedgerRecord.Defaults() },
        })
        local buffer = ns.LedgerBuffer.New(db, {})
        local real_loader = ns.LedgerLoader.New({
            bus = bus,
            buffer = buffer,
            now = function()
                return NOW
            end,
            inCombat = function()
                return combat
            end,
            loadAddOn = function()
                return loadResult[1], loadResult[2]
            end,
            openStore = function()
                return ns.LedgerStore.New(saved, { region = "EU", ruleset = "standard" })
            end,
            setting = function(key)
                return db:Get("account", key)
            end,
        })
        real_loader:Attach()
        loader = {
            Ensure = function()
                ensureCalls = ensureCalls + 1
                return real_loader:Ensure()
            end,
            Store = function()
                return real_loader:Store()
            end,
        }
        info = {
            [100] = { name = "Linen Cloth", quality = 4, icon = "icon100" },
            [101] = { name = "Wool Cloth", quality = 4, icon = "icon101" },
            [102] = { name = "Iron Bar", quality = 4, icon = "icon102" },
        }
        requests, afterQueue, jobs = {}, {}, nil
        holdings = {
            Count = function()
                return { total = 9, characters = { { name = ME, bags = 4, bank = 1, mail = 0, auctions = 4 } } }
            end,
        }
    end

    local function build(extra)
        local deps = {
            ledgerLoader = loader,
            bus = bus,
            db = db,
            character = ME,
            now = function()
                return NOW
            end,
            itemCache = {
                Get = function(_, id)
                    return info[id]
                end,
                Request = function(_, id, callback)
                    requests[id] = callback
                end,
            },
            after = function(_, fn)
                table.insert(afterQueue, fn)
            end,
            holdings = holdings,
            formulaRun = {
                Evaluate = function(_, text, key)
                    if text == "scanrecent" then
                        return ({ ["100"] = 60, ["101"] = 40 })[key]
                    end
                    assert.are.equal("scanmarket", text)
                    return key == "100" and 50 or nil
                end,
            },
        }
        for k, v in pairs(extra or {}) do
            deps[k] = v
        end
        page = ns.ItemsPage.Build(CreateFrame("Frame", nil, UIParent), deps)
        return page
    end

    local function keys()
        local out = {}
        for _, entry in ipairs(page.list:GetData()) do
            out[#out + 1] = entry.key
        end
        return out
    end

    local function pick(dropdown, value)
        for _, item in ipairs(dropdown.menuItems) do
            if item.value == value then
                item.pick()
                return
            end
        end
        error("no menu item " .. tostring(value))
    end

    local function draw(data)
        local row = CreateFrame("Button", nil, UIParent)
        initializers[page.list.box].initializer(row, data)
        return row
    end

    local function valueOf(title, label)
        for _, section in ipairs(page.sections) do
            if section.title == title then
                for _, row in ipairs(section.rows) do
                    if row[1] == label then
                        return row[2]
                    end
                end
            end
        end
        error("no line " .. title .. " / " .. label)
    end

    after_each(function()
        mock.teardown()
    end)

    describe("registration and loading", function()
        before_each(setup)

        it("adds an Items tab after the Ledger tab", function()
            local win = ns.MainWindow.Create({
                ledgerLoader = loader, bus = bus, db = db, character = ME, now = function()
                    return NOW
                end,
                formulaRun = {},
            })
            local titles = {}
            for _, tab in ipairs(win.frame.Tabs) do
                titles[#titles + 1] = tab:GetText()
            end
            assert.are.equal("Ledger", titles[1])
            assert.are.equal("Items", titles[2])
            assert.are.equal("Groups", titles[3])
        end)

        it("loads the ledger when it opens, and again with Open", function()
            build()
            assert.are.equal(1, ensureCalls)
            page.Open()
            assert.are.equal(2, ensureCalls)
        end)

        it("shows the loading text while the ledger waits for combat, then draws", function()
            combat = true
            build()
            assert.are.equal("Loading ledger... It loads when combat ends.", page.status:GetText())
            assert.are.same({}, keys())
            combat = false
            bus:Emit("PLAYER_REGEN_ENABLED")
            assert.are.equal("", page.status:GetText())
            assert.are.same({ "100", "101" }, keys())
        end)

        it("shows the failure reason and an empty list", function()
            loadResult = { false, "the addon is disabled" }
            build()
            assert.are.equal("the addon is disabled", page.status:GetText())
            assert.are.same({}, keys())
        end)

        it("says that the ledger is missing without a loader", function()
            build({ ledgerLoader = false })
            assert.are.equal("The ledger is not available this session.", page.status:GetText())
        end)

        it("draws after the loaded event", function()
            loadResult = { false, "missing" }
            build()
            loadResult = { true }
            page.Open()
            assert.are.equal("", page.status:GetText())
            assert.are.same({ "100", "101" }, keys())
        end)
    end)

    describe("the item list", function()
        before_each(setup)

        it("lists the items of the current character in the range, sorted by net, highest first", function()
            build()
            assert.are.same({ "100", "101" }, keys())
            local data = page.list:GetData()
            assert.are.equal(3910, data[1].net)
            assert.are.equal(-800, data[2].net)
        end)

        it("leaves out items with no auction record", function()
            build()
            for _, key in ipairs(keys()) do
                assert.are_not.equal("300", key)
            end
        end)

        it("follows the character filter", function()
            build()
            pick(page.charDropdown, "all")
            assert.are.equal(4910, page.list:GetData()[1].net)
            pick(page.charDropdown, ALT)
            assert.are.same({ "100" }, keys())
            assert.are.equal(1000, page.list:GetData()[1].net)
        end)

        it("follows the date range", function()
            build()
            pick(page.rangeDropdown, "all")
            assert.are.same({ "100", "102", "101" }, keys())
            pick(page.rangeDropdown, "7")
            assert.are.same({ "100" }, keys())
        end)

        it("saves the filter in the shared Ledger page keys", function()
            build()
            pick(page.rangeDropdown, "7")
            pick(page.charDropdown, "all")
            assert.are.equal("7", db:Get("character", "ledger.view.range"))
            assert.are.equal("all", db:Get("character", "ledger.view.char"))
        end)

        it("sorts by name and by net from the header, and toggles the direction", function()
            build()
            pick(page.rangeDropdown, "all")
            local byName = page.header.buttons.name
            byName.scripts.OnClick(byName)
            assert.are.same({ "102", "100", "101" }, keys())
            byName.scripts.OnClick(byName)
            assert.are.same({ "101", "100", "102" }, keys())
            local byNet = page.header.buttons.net
            byNet.scripts.OnClick(byNet)
            assert.are.same({ "100", "102", "101" }, keys())
            byNet.scripts.OnClick(byNet)
            assert.are.same({ "101", "102", "100" }, keys())
            assert.are.equal("Net ^", page.header.labels.net:GetText())
        end)

        it("says so when the range has no record", function()
            saved = { records = { EU = { standard = { [ME] = {} } } } }
            build()
            assert.are.same({}, keys())
            assert.are.equal("No auction records for this filter.", page.empty:GetText())
            assert.is_true(page.empty:IsShown())
        end)

        it("draws a row with the coloured name and the net in colour", function()
            build()
            local data = page.list:GetData()
            local good = draw(data[1])
            assert.are.equal("|cffa335eeLinen Cloth|r", good.cells.name:GetText())
            assert.are.equal(GREEN .. "3910c|r", good.net:GetText())
            local bad = draw(data[2])
            assert.are.equal(RED .. "-800c|r", bad.net:GetText())
        end)

        it("shows the item tooltip of a row", function()
            build()
            local row = draw(page.list:GetData()[1])
            assert.is_function(row.scripts.OnEnter)
        end)

        it("selects an item on a click", function()
            build()
            local row = draw(page.list:GetData()[2])
            row.scripts.OnClick(row)
            assert.are.equal("101", page.selectedKey)
            assert.are.equal("Wool Cloth", page.title:GetText():match("Wool Cloth"))
        end)
    end)

    describe("search", function()
        before_each(function()
            setup()
            build()
            pick(page.rangeDropdown, "all")
        end)

        it("finds an item by a part of the name, ignoring case", function()
            page.SetQuery("CLOTH")
            assert.are.same({ "100", "101" }, keys())
            page.SetQuery("iron")
            assert.are.same({ "102" }, keys())
        end)

        it("finds an item by an item link", function()
            page.SetQuery("|cffffffff|Hitem:101::::::::60:::::|h[Wool Cloth]|h|r")
            assert.are.same({ "101" }, keys())
        end)

        it("finds an item by an item ID", function()
            page.SetQuery("102")
            assert.are.same({ "102" }, keys())
        end)

        it("selects the first match", function()
            page.SetQuery("cloth")
            assert.are.equal("100", page.selectedKey)
            page.SetQuery("wool")
            assert.are.equal("101", page.selectedKey)
        end)

        it("says so when no item matches, and a clear search brings the list back", function()
            page.SetQuery("silk")
            assert.are.same({}, keys())
            assert.are.equal("No item with records matches the search.", page.empty:GetText())
            assert.is_nil(page.selectedKey)
            page.SetQuery("")
            assert.are.same({ "100", "102", "101" }, keys())
            assert.is_false(page.empty:IsShown())
        end)

        it("searches while the user types", function()
            page.search:SetText("iron")
            page.search.scripts.OnTextChanged(page.search, true)
            assert.are.same({ "102" }, keys())
            page.search.scripts.OnTextChanged(page.search, false)
            assert.are.same({ "102" }, keys())
        end)

        it("searches on Enter", function()
            page.search:SetText("wool")
            page.search.scripts.OnEnterPressed(page.search)
            assert.are.same({ "101" }, keys())
        end)

        it("matches the names that the client gives later", function()
            info[102] = nil
            page.SetQuery("iron")
            assert.are.same({}, keys())
            page.SetQuery("item 102")
            assert.are.same({ "102" }, keys())
            assert.is_function(requests[102])
            info[102] = { name = "Iron Bar", quality = 1 }
            requests[102]()
            assert.are.equal(1, #afterQueue)
            afterQueue[1]()
            page.SetQuery("iron")
            assert.are.same({ "102" }, keys())
        end)
    end)

    describe("the stats of an item", function()
        before_each(function()
            setup()
            build()
        end)

        it("shows the hint before an item is selected", function()
            assert.is_true(page.hint:IsShown())
            assert.are.equal("", page.title:GetText())
        end)

        it("shows icon, name, scope and every part", function()
            page.Select("100")
            assert.is_false(page.hint:IsShown())
            assert.are.equal("icon100", page.icon.texture)
            assert.are.equal("|cffa335eeLinen Cloth|r", page.title:GetText())
            assert.are.equal("Last 30 days, " .. ME, page.scope:GetText())
            assert.are.equal("1", valueOf("Bought", "Quantity"))
            assert.are.equal("1000c", valueOf("Bought", "Total spent"))
            assert.are.equal("1000c", valueOf("Bought", "Average per item"))
            assert.are.equal("3", valueOf("Posted", "Quantity"))
            assert.are.equal("1", valueOf("Posted", "Auctions"))
            assert.are.equal("2", valueOf("Sold", "Quantity"))
            assert.are.equal("5100c", valueOf("Sold", "Gross"))
            assert.are.equal("100c", valueOf("Sold", "AH cut"))
            assert.are.equal("5000c", valueOf("Sold", "Net income"))
            assert.are.equal("2500c", valueOf("Sold", "Average per item"))
            assert.are.equal("1", valueOf("Unsold", "Expired"))
            assert.are.equal("0", valueOf("Unsold", "Cancelled"))
            assert.are.equal("90c", valueOf("Deposits", "Lost"))
            assert.are.equal("0c", valueOf("Deposits", "Still active"))
        end)

        it("shows the net as in LedgerItemTotal, and the margin per item", function()
            page.Select("100")
            local total = ns.LedgerItemTotal.ForStore(loader:Store(), { char = ME, fromTime = 371 * DAY }, "100")
            assert.are.equal(total.net, page.selectedEntry.net)
            assert.are.equal(GREEN .. "3910c|r", valueOf("Result", "Net profit or loss"))
            assert.are.equal(GREEN .. "1500c|r", valueOf("Result", "Margin per item"))
        end)

        it("shows a loss in red and no margin without a sale", function()
            page.Select("101")
            assert.are.equal(RED .. "-800c|r", valueOf("Result", "Net profit or loss"))
            -- Bought 2 for 1500 (750 each), sold 1 for 700.
            assert.are.equal(RED .. "-50c|r", valueOf("Result", "Margin per item"))
            pick(page.rangeDropdown, "all")
            page.Select("102")
            assert.has_error(function()
                valueOf("Result", "Margin per item")
            end)
        end)

        it("shows the unsold stock apart from the net", function()
            page.Select("100")
            assert.are.equal("5", valueOf("Unsold stock", "In bags, bank, mail"))
            assert.are.equal("250c", valueOf("Unsold stock", "Value at market"))
            assert.are.equal("300c", valueOf("Unsold stock", "Value at recent"))
            assert.are.equal(GREEN .. "3910c|r", valueOf("Result", "Net profit or loss"))
        end)

        it("shows the market price, the recent price and the signed difference", function()
            page.Select("100")
            assert.are.equal("50c", valueOf("Prices", "Market price"))
            assert.are.equal("60c", valueOf("Prices", "Recent price"))
            assert.are.equal(GREEN .. "10c|r (+20%)", valueOf("Prices", "Recent vs market"))
        end)

        it("shows a dash for a stock with no market price, and no difference", function()
            page.Select("101")
            assert.are.equal("5", valueOf("Unsold stock", "In bags, bank, mail"))
            assert.are.equal("-", valueOf("Unsold stock", "Value at market"))
            assert.are.equal("200c", valueOf("Unsold stock", "Value at recent"))
            assert.are.equal("-", valueOf("Prices", "Market price"))
            assert.are.equal("40c", valueOf("Prices", "Recent price"))
            assert.has_error(function()
                valueOf("Prices", "Recent vs market")
            end)
        end)

        it("shows the prices without holdings", function()
            setup()
            build({ holdings = false })
            page.Select("100")
            assert.are.equal("50c", valueOf("Prices", "Market price"))
            assert.are.equal("60c", valueOf("Prices", "Recent price"))
        end)

        it("shows no stock part without holdings", function()
            setup()
            build({ holdings = false })
            page.Select("100")
            for _, section in ipairs(page.sections) do
                assert.are_not.equal("Unsold stock", section.title)
            end
        end)

        it("counts the stock of the chosen character only", function()
            holdings.Count = function()
                return { total = 9, characters = {
                    { name = ME, bags = 4, bank = 1, mail = 0, auctions = 0 },
                    { name = ALT, bags = 10, bank = 0, mail = 0, auctions = 0 },
                } }
            end
            page.Select("100")
            assert.are.equal("5", valueOf("Unsold stock", "In bags, bank, mail"))
            pick(page.charDropdown, "all")
            page.Select("100")
            assert.are.equal("15", valueOf("Unsold stock", "In bags, bank, mail"))
        end)

        it("follows the filter: the same item has other totals for all characters", function()
            pick(page.charDropdown, "all")
            page.Select("100")
            assert.are.equal("6000c", valueOf("Sold", "Net income"))
            assert.are.equal("Last 30 days, all characters", page.scope:GetText())
        end)

        it("keeps the selected item when the list is sorted, and clears it when the item leaves the list", function()
            page.Select("101")
            local byName = page.header.buttons.name
            byName.scripts.OnClick(byName)
            assert.are.equal("101", page.selectedKey)
            pick(page.rangeDropdown, "7")
            assert.is_nil(page.selectedKey)
            assert.is_true(page.hint:IsShown())
        end)

        it("does not select an item that has no record", function()
            page.Select("999")
            assert.is_nil(page.selectedKey)
        end)
    end)

    describe("performance and cache", function()
        before_each(setup)

        local function countRecords()
            local current = loader:Store()
            local calls = 0
            local real = current.Records
            current.Records = function(...)
                calls = calls + 1
                return real(...)
            end
            return function()
                return calls
            end
        end

        it("reads the records once for a redraw, a search and a sort", function()
            build()
            local calls = countRecords()
            page.Refresh()
            page.SetQuery("wool")
            page.SetQuery("")
            local byName = page.header.buttons.name
            byName.scripts.OnClick(byName)
            page.Open()
            assert.are.equal(0, calls())
        end)

        it("reads again when the ledger gets a new record", function()
            build()
            local calls = countRecords()
            loader:Store():Move({ { time = NOW - 10, char = ME, type = "sale", source = "ahSale", item = "103", qty = 1,
                money = 50 } })
            page.Refresh()
            assert.are.equal(1, calls())
            assert.are.same({ "100", "103", "101" }, keys())
        end)

        it("reads again when the filter changes", function()
            build()
            local calls = countRecords()
            pick(page.rangeDropdown, "7")
            assert.are.equal(1, calls())
            pick(page.rangeDropdown, "30")
            assert.are.equal(2, calls())
        end)

        it("builds the list in a job and shows the list when the job ends", function()
            jobs = {}
            build({ runJob = function(name, fn)
                assert.are.equal("items-page", name)
                local job = {
                    Checkpoint = function() end,
                    OnDone = function() end,
                    Cancel = function(self)
                        self.cancelled = true
                    end,
                }
                table.insert(jobs, { run = fn, job = job })
                return job
            end })
            assert.are.equal(1, #jobs)
            assert.are.same({}, keys())
            assert.are.equal("Reading the records...", page.status:GetText())
            jobs[1].run(jobs[1].job)
            assert.are.same({ "100", "101" }, keys())
            assert.are.equal("", page.status:GetText())
        end)

        it("ignores an old job when the filter changed, and cancels it", function()
            jobs = {}
            build({ runJob = function(_, fn)
                local job = {
                    Checkpoint = function() end,
                    OnDone = function() end,
                    Cancel = function(self)
                        self.cancelled = true
                    end,
                }
                table.insert(jobs, { run = fn, job = job })
                return job
            end })
            pick(page.rangeDropdown, "7")
            assert.are.equal(2, #jobs)
            assert.is_true(jobs[1].job.cancelled)
            jobs[1].run(jobs[1].job)
            assert.are.same({}, keys())
            jobs[2].run(jobs[2].job)
            assert.are.same({ "100" }, keys())
        end)

        it("does not start a second job for the same filter while one runs", function()
            jobs = {}
            build({ runJob = function(_, fn)
                table.insert(jobs, fn)
                return { OnDone = function() end }
            end })
            page.Refresh()
            page.Refresh()
            assert.are.equal(1, #jobs)
        end)

        it("shows a message when the job fails", function()
            local done
            build({ runJob = function()
                return { OnDone = function(_, callback)
                    done = callback
                end }
            end })
            done({}, "failed")
            assert.are.equal("The item list did not build.", page.status:GetText())
        end)
    end)

    describe("server filter (TBC)", function()
        before_each(function()
            setup()
        end)

        it("shows a server drop-down and counts the characters of the server", function()
            saved.records.EU.standard["Far-Other"] = {
                { time = NOW - 100, char = "Far-Other", type = "sale", source = "ahSale", item = "100", qty = 1,
                    money = 77 },
            }
            ns.Flavour = { ledgerRealmFilter = true }
            build()
            assert.is_not_nil(page.realmDropdown)
            assert.are.equal("Realm", page.filter.realm)
            assert.are.equal("all", page.filter.char)
            assert.are.equal(4910, page.list:GetData()[1].net)
            pick(page.realmDropdown, "Other")
            assert.are.equal(77, page.list:GetData()[1].net)
        end)
    end)

    describe("Sections", function()
        before_each(setup)

        it("shows a dash for an unknown count", function()
            local entry = ns.LedgerItemStats.Build({
                { time = NOW, char = ME, type = "sale", source = "ahSale", item = "100", money = 5 },
            })[1]
            local sections = ns.ItemsPage.Sections(entry, nil, function(copper)
                return copper .. "c"
            end)
            assert.are.equal("Sold", sections[3].title)
            assert.are.equal("-", sections[3].rows[1][2])
        end)

        it("shows a recent price below the market price in red", function()
            local entry = ns.LedgerItemStats.Build({
                { time = NOW, char = ME, type = "sale", source = "ahSale", item = "100", money = 5 },
            })[1]
            local sections = ns.ItemsPage.Sections(entry, nil, function(copper)
                return copper .. "c"
            end, { market = 100, recent = 75, diff = -25, percent = -25 })
            local prices = sections[#sections]
            assert.are.equal("Prices", prices.title)
            assert.are.equal(RED .. "-25c|r (-25%)", prices.rows[3][2])
        end)

        it("gives a plain zero for a zero net", function()
            local entry = ns.LedgerItemStats.Build({
                { time = NOW, char = ME, type = "expired", source = "ahExpired", item = "100", qty = 1 },
            })[1]
            local sections = ns.ItemsPage.Sections(entry, nil, function(copper)
                return copper .. "c"
            end)
            assert.are.equal("0c", sections[6].rows[1][2])
        end)
    end)
end)
