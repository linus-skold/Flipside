local _, ns = ...

-- The Items page of the Flipside window (SPEC 5.8a). The user searches for an item and sees the own stats of it:
-- bought, posted, sold, unsold, deposits and the net result. It only reads the ledger store.

local ItemsPage = {}
ns.ItemsPage = ItemsPage

local ALL = "all"
local OWNER = "Flipside.ItemsPage"
-- The page shares the saved filter of the Ledger page.
local KEY_CHAR, KEY_RANGE, KEY_REALM = "ledger.view.char", "ledger.view.range", "ledger.view.realm"
local DEFAULT_RANGE = "30"
local LOADING_TEXT = "Loading ledger..."
local COMBAT_TEXT = "Loading ledger... It loads when combat ends."
local BUILDING_TEXT = "Reading the records..."
local FAILED_TEXT = "The item list did not build."
local NO_LEDGER_TEXT = "The ledger is not available this session."
local EMPTY_TEXT = "No auction records for this filter."
local NO_MATCH_TEXT = "No item with records matches the search."
local HINT_TEXT = "Select an item in the list."
local SEARCH_HINT = "Search by name, item link or item ID"
local UNKNOWN_ICON = "Interface\\Icons\\INV_Misc_QuestionMark"
local MARKET_SOURCE = "scanmarket"
local RECENT_SOURCE = "scanrecent"
local LIST_WIDTH = 290
local FILTER_HEIGHT = 28
local SEARCH_HEIGHT = 26
local HEADER_HEIGHT = 18
local ROW_HEIGHT = 18
local COLUMN_WIDTH = 224
local LABEL_WIDTH = 112
local LINE_HEIGHT = 15
local HEADING_HEIGHT = 20
local HEADING_GAP = 8
local ICON_SIZE = 36

local GREEN, RED, GOLD = "|cff40ff40", "|cffff4040", "|cffffd100"

local function money(copper)
    if copper < 0 then
        return "-" .. GetMoneyString(-copper)
    end
    return GetMoneyString(copper)
end

-- The text of a signed money result: green above 0, red below 0.
function ItemsPage.SignedText(copper, format)
    format = format or money
    if copper > 0 then
        return GREEN .. format(copper) .. "|r"
    elseif copper < 0 then
        return RED .. format(copper) .. "|r"
    end
    return format(0)
end

local function countText(value)
    return type(value) == "number" and tostring(value) or "-"
end

-- Builds the sections of the detail pane. entry: an entry of LedgerItemStats. stock: the result of
-- LedgerItemStats.Stock, or nil. prices: the result of LedgerItemStats.Prices, or nil.
-- Returns an array of { title, column (1 or 2), rows = { { label, value } } }.
-- Net profit or loss is exactly the net of LedgerItemTotal: sold - bought - deposits lost - deposits active.
function ItemsPage.Sections(entry, stock, format, prices)
    format = format or money
    local total = entry.total
    local detail = ns.LedgerItemStats.Detail(total)
    local function m(value)
        return value ~= nil and format(value) or "-"
    end
    local sections = {
        { title = "Bought", column = 1, rows = {
            { "Quantity", countText(total.boughtQty) },
            { "Total spent", m(total.boughtMoney) },
            { "Average per item", m(detail.avgBought) },
        } },
        { title = "Posted", column = 1, rows = {
            { "Quantity", countText(total.postedQty) },
            { "Auctions", countText(entry.posts) },
        } },
        { title = "Sold", column = 1, rows = {
            { "Quantity", countText(total.soldQty) },
            { "Gross", m(detail.gross) },
            { "AH cut", m(total.cut) },
            { "Net income", m(total.soldMoney) },
            { "Average per item", m(detail.avgSoldNet) },
        } },
        { title = "Unsold", column = 2, rows = {
            { "Expired", countText(total.expiredQty) },
            { "Cancelled", countText(total.cancelledQty) },
        } },
        { title = "Deposits", column = 2, rows = {
            { "Lost", m(total.deposits) },
            { "Still active", m(total.activeDeposits) },
        } },
    }
    local result = { { "Net profit or loss", ItemsPage.SignedText(total.net, format) } }
    if detail.margin ~= nil then
        result[#result + 1] = { "Margin per item", ItemsPage.SignedText(detail.margin, format) }
    end
    sections[#sections + 1] = { title = "Result", column = 2, rows = result }
    if stock then
        sections[#sections + 1] = { title = "Unsold stock", column = 2, rows = {
            { "In bags, bank, mail", tostring(stock.qty) },
            { "Value at market", m(stock.value) },
            { "Value at recent", m(stock.recentValue) },
        } }
    end
    if prices then
        local rows = {
            { "Market price", m(prices.market) },
            { "Recent price", m(prices.recent) },
        }
        if prices.diff ~= nil then
            local text = ItemsPage.SignedText(prices.diff, format)
            if prices.percent ~= nil then
                local sign = prices.percent > 0 and "+" or ""
                text = text .. " (" .. sign .. prices.percent .. "%)"
            end
            rows[#rows + 1] = { "Recent vs market", text }
        end
        sections[#sections + 1] = { title = "Prices", column = 1, rows = rows }
    end
    return sections
end

local function now(deps)
    return (deps.now or GetServerTime)()
end

-- Build the page in the content frame.
-- deps: ledgerLoader (Ensure, Store), bus, db, character, itemCache, now, after(seconds, fn), runJob(name, fn),
-- holdings (Count), formulaRun (Evaluate).
function ItemsPage.Build(content, deps)
    local Kit = ns.Kit
    local LedgerFilter, LedgerItemStats, LedgerPage = ns.LedgerFilter, ns.LedgerItemStats, ns.LedgerPage
    local page = { sortKey = "net", sortDesc = true, query = "", generation = 0 }
    local loader = deps.ledgerLoader
    local requested = {}
    local failure

    local function readSetting(key, default)
        local value = deps.db and deps.db:Get("character", key)
        if value == nil or value == "" then
            return default
        end
        return value
    end
    local function saveSetting(key, value)
        if deps.db then
            deps.db:Set("character", key, value)
        end
    end
    local realmFilter = (ns.Flavour or {}).ledgerRealmFilter == true
    local currentRealm = deps.character and LedgerPage.RealmOf(deps.character) or nil
    page.filter = {
        char = readSetting(KEY_CHAR, realmFilter and ALL or deps.character or ALL),
        range = tostring(readSetting(KEY_RANGE, DEFAULT_RANGE)),
        realm = realmFilter and readSetting(KEY_REALM, currentRealm or LedgerFilter.UNKNOWN_REALM) or nil,
    }

    local function store()
        return loader and loader:Store() or nil
    end

    -- The item data of the client: nil until the item cache has it.
    local function infoOf(entry)
        if not (deps.itemCache and entry.itemID) then
            return nil
        end
        local info = deps.itemCache:Get(entry.itemID)
        if info then
            return info
        end
        if not requested[entry.itemID] then
            requested[entry.itemID] = true
            deps.itemCache:Request(entry.itemID, function()
                if deps.after and not page.redrawQueued then
                    page.redrawQueued = true
                    deps.after(0.2, function()
                        page.redrawQueued = false
                        page.DrawList()
                    end)
                end
            end)
        end
        return nil
    end

    local function nameOf(entry)
        local info = infoOf(entry)
        return info and info.name or nil
    end

    -- The shown name of an entry in the colour of its quality.
    local function itemText(entry)
        local info = infoOf(entry)
        local name = LedgerItemStats.NameText(entry, nameOf)
        if info then
            return Kit.QualityText(info.quality, name)
        end
        return name
    end

    -- Filters ------------------------------------------------------------------------------------------------

    page.status = Kit.Label(content, LOADING_TEXT, "normal")
    local function showStatus(text)
        page.status:SetText(text or "")
    end

    local function characterList()
        local current = store()
        return current and current:Characters() or {}
    end

    local function refreshCharacters()
        local lists = LedgerFilter.Lists(page.filter, {
            characters = characterList(),
            current = deps.character,
            currentRealm = currentRealm,
            realmOf = LedgerPage.RealmOf,
            charText = realmFilter and LedgerPage.NameOf or LedgerPage.CharText,
            realmText = function(realm)
                if realm == LedgerFilter.UNKNOWN_REALM then
                    return "Unknown"
                elseif realm == currentRealm and type(_G.GetRealmName) == "function" then
                    return _G.GetRealmName() or realm
                end
                return realm
            end,
        })
        if page.realmDropdown and lists.realmItems then
            page.realmDropdown:SetItems(lists.realmItems)
            page.realmDropdown:SetValue(page.filter.realm)
        end
        page.charDropdown:SetItems(lists.charItems)
        page.charDropdown:SetValue(page.filter.char)
    end

    local function onFilterChange()
        page.Refresh()
    end

    if realmFilter then
        page.realmDropdown = Kit.Dropdown(content, 150, {
            items = {},
            value = page.filter.realm,
            onChange = function(value)
                page.filter.realm, page.filter.char = value, ALL
                saveSetting(KEY_REALM, value)
                saveSetting(KEY_CHAR, ALL)
                onFilterChange()
            end,
        })
        page.realmDropdown:SetPoint("TOPLEFT", content, "TOPLEFT", 0, 0)
    end
    page.charDropdown = Kit.Dropdown(content, realmFilter and 150 or 190, {
        items = { { value = ALL, text = realmFilter and "All" or "All characters" } },
        value = page.filter.char,
        onChange = function(value)
            page.filter.char = value
            saveSetting(KEY_CHAR, value)
            onFilterChange()
        end,
    })
    if realmFilter then
        page.charDropdown:SetPoint("LEFT", page.realmDropdown, "RIGHT", 8, 0)
    else
        page.charDropdown:SetPoint("TOPLEFT", content, "TOPLEFT", 0, 0)
    end
    local rangeItems = {}
    for _, range in ipairs(LedgerPage.RANGES) do
        rangeItems[#rangeItems + 1] = { value = range.value, text = range.text }
    end
    page.rangeDropdown = Kit.Dropdown(content, 110, {
        items = rangeItems,
        value = page.filter.range,
        onChange = function(value)
            page.filter.range = value
            saveSetting(KEY_RANGE, value)
            onFilterChange()
        end,
    })
    page.rangeDropdown:SetPoint("LEFT", page.charDropdown, "RIGHT", 8, 0)
    page.status:SetPoint("LEFT", page.rangeDropdown, "RIGHT", 12, 0)
    page.status:SetJustifyH("LEFT")

    -- Left pane: search box and item list ---------------------------------------------------------------------

    local left = CreateFrame("Frame", nil, content)
    left:SetWidth(LIST_WIDTH)
    left:SetPoint("TOPLEFT", content, "TOPLEFT", 0, -FILTER_HEIGHT - 4)
    left:SetPoint("BOTTOMLEFT", content, "BOTTOMLEFT", 0, 0)
    page.search = Kit.Input(left, LIST_WIDTH - 8, function(text)
        page.SetQuery(text)
    end, nil, { placeholder = SEARCH_HINT })
    page.search:SetPoint("TOPLEFT", left, "TOPLEFT", 6, 0)
    page.search:SetScript("OnTextChanged", function(box, userInput)
        if userInput then
            page.SetQuery(box:GetText())
        end
    end)
    if ns.LinkInsert then
        ns.LinkInsert.Attach(page.search)
    end

    page.columns = {
        { key = "name", title = "Item", sortable = true, get = itemText },
        { key = "net", title = "Net", width = 100, number = true, owned = true, sortable = true },
    }
    local columnOptions = { gap = 6 }
    page.list = Kit.CreateList(left, {
        rowHeight = ROW_HEIGHT,
        inset = true,
        retainScroll = true,
        initRow = function(row, data)
            if not row.cells then
                row.cells = Kit.CreateColumnCells(row, page.columns, columnOptions)
                row.net = Kit.Money(row, function(copper)
                    return ItemsPage.SignedText(copper)
                end)
                row.cells.net = row.net
                row.selected = Kit.SelectionTexture(row)
                row:SetScript("OnClick", function(self)
                    if self.data then
                        page.Select(self.data.key)
                    end
                end)
            end
            Kit.LayoutColumnLabels(row.cells, row, page.columns, columnOptions)
            row.data = data
            row.cells.name:SetText(Kit.ColumnText(page.columns[1], data))
            row.net:SetCopper(data.net)
            row.selected:SetShown(data.key == page.selectedKey)
            if ns.RowTooltip then
                ns.RowTooltip.Link(row, { key = data.key, itemID = data.itemID })
            end
        end,
    })
    local edge = page.list.contentInsets
    page.header = Kit.CreateColumnHeader(left, page.columns, { gap = 6, left = edge.left, right = edge.right })
    page.header.frame:SetHeight(HEADER_HEIGHT)
    page.header.frame:SetPoint("TOPLEFT", left, "TOPLEFT", 0, -SEARCH_HEIGHT)
    page.header.frame:SetPoint("TOPRIGHT", left, "TOPRIGHT", 0, -SEARCH_HEIGHT)
    page.list.frame:SetPoint("TOPLEFT", left, "TOPLEFT", 0, -SEARCH_HEIGHT - HEADER_HEIGHT - 2)
    page.list.frame:SetPoint("BOTTOMRIGHT", left, "BOTTOMRIGHT", 0, 0)
    page.empty = Kit.Label(left, "", "disabled")
    page.empty:SetPoint("CENTER", page.list.frame, "CENTER", 0, 0)
    page.empty:SetWidth(LIST_WIDTH - 40)
    page.empty:SetJustifyH("CENTER")
    page.empty:Hide()
    Kit.MakeHeaderSortable(page.header, page.columns, function(key)
        if page.sortKey == key then
            page.sortDesc = not page.sortDesc
        else
            page.sortKey, page.sortDesc = key, key == "net"
        end
        page.DrawList()
    end)

    -- Right pane: the stats of the selected item ---------------------------------------------------------------

    local right = CreateFrame("Frame", nil, content)
    right:SetPoint("TOPLEFT", content, "TOPLEFT", LIST_WIDTH + 14, -FILTER_HEIGHT - 4)
    right:SetPoint("BOTTOMRIGHT", content, "BOTTOMRIGHT", 0, 0)
    page.icon = right:CreateTexture(nil, "ARTWORK")
    page.icon:SetSize(ICON_SIZE, ICON_SIZE)
    page.icon:SetPoint("TOPLEFT", right, "TOPLEFT", 0, 0)
    page.title = Kit.Label(right, "", "title")
    page.title:SetPoint("TOPLEFT", page.icon, "TOPRIGHT", 8, -2)
    page.title:SetJustifyH("LEFT")
    page.scope = Kit.Label(right, "", "small")
    page.scope:SetPoint("TOPLEFT", page.title, "BOTTOMLEFT", 0, -2)
    page.scope:SetJustifyH("LEFT")
    page.hint = Kit.Label(right, HINT_TEXT, "disabled")
    page.hint:SetPoint("TOPLEFT", right, "TOPLEFT", 0, -4)
    page.fields = {}

    local function field(index)
        local item = page.fields[index]
        if not item then
            item = { label = Kit.Label(right, "", "small"), value = Kit.Label(right, "", "normal") }
            item.label:SetJustifyH("LEFT")
            item.value:SetJustifyH("LEFT")
            item.label:SetWidth(LABEL_WIDTH)
            item.value:SetWidth(COLUMN_WIDTH - LABEL_WIDTH - 4)
            page.fields[index] = item
        end
        return item
    end

    local function place(item, column, y)
        local x = (column - 1) * COLUMN_WIDTH
        item.label:ClearAllPoints()
        item.label:SetPoint("TOPLEFT", right, "TOPLEFT", x, -y)
        item.value:ClearAllPoints()
        item.value:SetPoint("LEFT", item.label, "RIGHT", 4, 0)
        item.label:Show()
        item.value:Show()
    end

    -- Shows the lines of the sections. Returns the number of fields in use.
    local function drawSections(sections)
        local used = 0
        local y = { ICON_SIZE + 14, ICON_SIZE + 14 }
        for _, section in ipairs(sections) do
            local column = section.column
            if y[column] > ICON_SIZE + 14 then
                y[column] = y[column] + HEADING_GAP
            end
            used = used + 1
            local heading = field(used)
            heading.label:SetText(GOLD .. section.title .. "|r")
            heading.value:SetText("")
            place(heading, column, y[column])
            y[column] = y[column] + HEADING_HEIGHT
            for _, row in ipairs(section.rows) do
                used = used + 1
                local line = field(used)
                line.label:SetText(row[1])
                line.value:SetText(row[2])
                place(line, column, y[column])
                y[column] = y[column] + LINE_HEIGHT
            end
        end
        for index = used + 1, #page.fields do
            page.fields[index].label:Hide()
            page.fields[index].value:Hide()
        end
        return used
    end

    -- The scope text, for example "Last 30 days, Name".
    function page.ScopeText()
        local rangeText = tostring(page.filter.range)
        for _, range in ipairs(LedgerPage.RANGES) do
            if range.value == page.filter.range then
                rangeText = range.days == nil and "All time" or range.days == 1 and "Today" or "Last " .. range.text
            end
        end
        local who = page.filter.char == ALL and "all characters" or LedgerPage.CharText(page.filter.char)
        return rangeText .. ", " .. who
    end

    local function reader(source)
        return function(key)
            if not deps.formulaRun then
                return nil
            end
            return (deps.formulaRun:Evaluate(source, key))
        end
    end

    local function stockOf(entry)
        local keep = LedgerFilter.KeepChar(page.filter, LedgerPage.RealmOf)
        return LedgerItemStats.Stock(entry.key, deps.holdings, reader(MARKET_SOURCE), keep, reader(RECENT_SOURCE))
    end

    local function pricesOf(entry)
        return LedgerItemStats.Prices(entry.key, reader(MARKET_SOURCE), reader(RECENT_SOURCE))
    end

    function page.DrawDetail()
        local entry = page.selectedEntry
        if not entry then
            page.icon:Hide()
            page.title:SetText("")
            page.scope:SetText("")
            page.hint:Show()
            drawSections({})
            return
        end
        page.hint:Hide()
        local info = infoOf(entry)
        page.icon:SetTexture(info and info.icon or UNKNOWN_ICON)
        page.icon:Show()
        page.title:SetText(itemText(entry))
        page.scope:SetText(page.ScopeText())
        page.sections = ItemsPage.Sections(entry, stockOf(entry), money, pricesOf(entry))
        drawSections(page.sections)
    end

    -- The list ----------------------------------------------------------------------------------------------

    function page.Select(key)
        page.selectedKey = key
        page.selectedEntry = nil
        for _, entry in ipairs(page.cache and page.cache.entries or {}) do
            if entry.key == key then
                page.selectedEntry = entry
                break
            end
        end
        if not page.selectedEntry then
            page.selectedKey = nil
        end
        page.list:SetData(page.visible or {})
        page.DrawDetail()
    end

    -- Draws the list from the cache: the search text and the sort apply here, so they cost no new read.
    function page.DrawList()
        local cache = page.cache
        local entries = cache and cache.entries or {}
        local visible = LedgerItemStats.Filter(entries, page.query, nameOf)
        visible = LedgerItemStats.Sort(visible, page.sortKey, page.sortDesc, nameOf)
        page.visible = visible
        -- The selection stays if the item is in the list. A search with a match selects the first match.
        local found
        for _, entry in ipairs(visible) do
            if entry.key == page.selectedKey then
                found = entry
                break
            end
        end
        if not found and page.query ~= "" and #visible > 0 then
            found = visible[1]
        end
        page.selectedKey = found and found.key or nil
        page.selectedEntry = found
        page.list:SetData(visible)
        Kit.UpdateHeaderSort(page.header, page.sortKey, page.sortDesc)
        if #visible == 0 and cache then
            page.empty:SetText(#entries == 0 and EMPTY_TEXT or NO_MATCH_TEXT)
            page.empty:Show()
        else
            page.empty:Hide()
        end
        page.DrawDetail()
    end

    function page.SetQuery(text)
        text = tostring(text or "")
        if text == page.query then
            return
        end
        page.query = text
        if page.search:GetText() ~= text then
            page.search:SetText(text)
        end
        page.DrawList()
    end

    -- Reads the records and builds the entries in a job. The cache holds them for one filter signature, one store
    -- revision and one day, so a redraw and a tab switch cost nothing.
    function page.Refresh()
        local current = store()
        if not current then
            return
        end
        refreshCharacters()
        local filter = page.filter
        local at = now(deps)
        local signature = table.concat({
            LedgerFilter.Signature(filter), current:Revision(), math.floor(at / 86400),
        }, "|")
        if page.cache and page.cache.signature == signature then
            page.DrawList()
            return
        end
        if page.pending == signature then
            return
        end
        page.generation = page.generation + 1
        local generation = page.generation
        if page.job and page.job.Cancel then
            page.job:Cancel()
        end
        page.pending = signature
        showStatus(BUILDING_TEXT)
        local options = LedgerFilter.StoreOptions(filter, at, LedgerPage.RangeStart)
        local keep = LedgerFilter.KeepChar(filter, LedgerPage.RealmOf)
        local function work(job)
            local records = current:Records(options)
            local entries = LedgerItemStats.Build(records, {
                keepChar = keep,
                checkpoint = function(units)
                    if job and job.Checkpoint then
                        job:Checkpoint(units)
                    end
                end,
            })
            if generation ~= page.generation then
                return
            end
            page.cache = { signature = signature, entries = entries }
            page.pending, page.job = nil, nil
            showStatus("")
            page.DrawList()
        end
        if deps.runJob then
            page.job = deps.runJob("items-page", work)
            if page.job and page.job.OnDone then
                page.job:OnDone(function(_, status)
                    if status == "failed" and generation == page.generation then
                        page.pending, page.job = nil, nil
                        showStatus(FAILED_TEXT)
                    end
                end)
            end
        else
            work(nil)
        end
    end

    -- Load the ledger and draw. It never loads in combat: the loader waits for the end of combat.
    function page.Open()
        failure = nil
        if not store() then
            showStatus(LOADING_TEXT)
        end
        if loader then
            local ok, reason = loader:Ensure()
            if not ok and not store() then
                if reason == "combat" then
                    showStatus(COMBAT_TEXT)
                elseif reason ~= "busy" and reason ~= nil then
                    failure = tostring(reason)
                    showStatus(failure)
                end
            end
        else
            failure = NO_LEDGER_TEXT
            showStatus(failure)
        end
        if store() then
            page.Refresh()
        end
    end

    if deps.bus and ns.LedgerLoader then
        deps.bus:Subscribe(ns.LedgerLoader.EVENT_LOADED, OWNER, function()
            failure = nil
            page.Refresh()
        end)
        deps.bus:Subscribe(ns.LedgerLoader.EVENT_FAILED, OWNER, function(_, reason)
            failure = tostring(reason)
            if not store() then
                showStatus(failure)
            end
        end)
    end

    page.DrawDetail()
    page.Open()
    return page
end
