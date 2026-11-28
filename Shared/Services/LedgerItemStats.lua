local _, ns = ...

-- The stats of all items of the ledger (SPEC 5.8a, Items page). Pure: no frame code, no write.
-- One pass over the records groups them by item key. Then LedgerItemTotal.Compute runs once for each item, so the
-- cost is the size of the records, not the item count times the record count.
local LedgerItemStats = {}
ns.LedgerItemStats = LedgerItemStats

local RECORDS_PER_STEP = 200
local ITEMS_PER_STEP = 40

-- True for a record that Compute counts for an item: an auction record or a deposit or outbid money record.
local function relevant(record)
    local kind, source = record.type, record.source
    return kind == "sale" or kind == "purchase" or kind == "post" or kind == "expired" or kind == "cancelled"
        or source == "ahDeposit" or source == "ahDepositRefund" or source == "ahOutbidRefund"
end

local function itemIdOf(key)
    local parsed = ns.ItemString and ns.ItemString.ParseKey(key)
    return parsed and parsed.itemID or nil
end

-- Builds the entries of all items. records: full records (any order). options (all optional):
--   keepChar(char): false leaves out a record of that character (the server filter of TBC).
--   checkpoint(units): runs every few steps. A job gives it to yield (Job:Checkpoint).
-- Each entry: { key, itemID, name (the itemName of a record, or nil), posts (number of post records), total, net }.
-- The order is the net, highest first. A key with no relevant record has no entry.
function LedgerItemStats.Build(records, options)
    options = options or {}
    local keepChar, checkpoint = options.keepChar, options.checkpoint or function() end
    local groups, order = {}, {}
    local names = {}
    for index, record in ipairs(records or {}) do
        local key = record.item
        if type(key) == "string" and key ~= "" and record.type ~= "log" and relevant(record)
            and (keepChar == nil or keepChar(record.char)) then
            local list = groups[key]
            if not list then
                list = {}
                groups[key] = list
                order[#order + 1] = key
            end
            list[#list + 1] = record
            if not names[key] and type(record.itemName) == "string" and record.itemName ~= "" then
                names[key] = record.itemName
            end
        end
        if index % RECORDS_PER_STEP == 0 then
            checkpoint(RECORDS_PER_STEP)
        end
    end
    local entries = {}
    for index, key in ipairs(order) do
        local list = groups[key]
        local posts = 0
        for _, record in ipairs(list) do
            if record.type == "post" then
                posts = posts + 1
            end
        end
        local total = ns.LedgerItemTotal.Compute(list, nil, key)
        entries[#entries + 1] = {
            key = key, itemID = itemIdOf(key), name = names[key], posts = posts, total = total, net = total.net,
        }
        if index % ITEMS_PER_STEP == 0 then
            checkpoint(ITEMS_PER_STEP)
        end
    end
    return LedgerItemStats.Sort(entries, "net", true)
end

local function nameText(entry, nameOf)
    local name = nameOf and nameOf(entry) or nil
    if type(name) ~= "string" or name == "" then
        name = entry.name
    end
    if type(name) ~= "string" or name == "" then
        name = entry.itemID and ("Item " .. entry.itemID) or entry.key
    end
    return name
end
LedgerItemStats.NameText = nameText

-- Returns a sorted copy of the entries. by: "net" or "name". nameOf(entry) gives the shown name (optional).
-- The tie break is the key, so the order is stable.
function LedgerItemStats.Sort(entries, by, descending, nameOf)
    local copy = {}
    for index, entry in ipairs(entries) do
        copy[index] = entry
    end
    local lower = {}
    if by == "name" then
        for _, entry in ipairs(copy) do
            lower[entry] = nameText(entry, nameOf):lower()
        end
    end
    table.sort(copy, function(a, b)
        local x, y
        if by == "name" then
            x, y = lower[a], lower[b]
        else
            x, y = a.net, b.net
        end
        if x ~= y then
            if descending then
                return x > y
            end
            return x < y
        end
        return a.key < b.key
    end)
    return copy
end

-- Reads a search text. Returns { kind = "all" } for an empty text, { kind = "id", itemID } for an item link, an item
-- string or a number, and { kind = "name", text } (lower case) for other text.
function LedgerItemStats.ParseQuery(text)
    text = tostring(text or ""):match("^%s*(.-)%s*$")
    if text == "" then
        return { kind = "all" }
    end
    local linked = text:match("|Hitem:(%d+)") or text:match("^item:(%d+)")
    if linked then
        return { kind = "id", itemID = tonumber(linked) }
    end
    if text:match("^%d+$") then
        return { kind = "id", itemID = tonumber(text) }
    end
    return { kind = "name", text = text:lower() }
end

-- Returns the entries that match a search text, in the order of the entries. A name matches a part of the shown
-- name. An item ID matches every key of the item (a variant too).
function LedgerItemStats.Filter(entries, text, nameOf)
    local query = LedgerItemStats.ParseQuery(text)
    if query.kind == "all" then
        return entries
    end
    local kept = {}
    for _, entry in ipairs(entries) do
        if query.kind == "id" then
            if entry.itemID == query.itemID then
                kept[#kept + 1] = entry
            end
        elseif nameText(entry, nameOf):lower():find(query.text, 1, true) then
            kept[#kept + 1] = entry
        end
    end
    return kept
end

local function round(value)
    return math.floor(value + 0.5)
end

-- Returns the derived values of one total. A value is nil if its data is missing.
--   avgBought: money spent for each item bought.
--   avgSoldNet: money for each item sold, after the AH cut (Sold / sold quantity).
--   avgSoldGross: money for each item sold, before the AH cut.
--   gross: Sold + the AH cut.
--   margin: avgSoldNet - avgBought (only if both exist).
function LedgerItemStats.Detail(total)
    local detail = { gross = total.soldMoney + total.cut }
    if total.boughtQty > 0 then
        detail.avgBought = round(total.boughtMoney / total.boughtQty)
    end
    if type(total.soldQty) == "number" and total.soldQty > 0 then
        detail.avgSoldNet = round(total.soldMoney / total.soldQty)
        detail.avgSoldGross = round(detail.gross / total.soldQty)
    end
    if detail.avgBought and detail.avgSoldNet then
        detail.margin = detail.avgSoldNet - detail.avgBought
    end
    return detail
end

-- Reads one price with a reader (reader(key) gives copper or nil). An error of the reader gives nil.
local function readPrice(reader, key)
    if not reader then
        return nil
    end
    local ok, price = pcall(reader, key)
    if ok and type(price) == "number" then
        return price
    end
    return nil
end

-- Returns the market price and the recent price of an item: { market, recent, diff, percent }.
-- diff = recent - market and percent (rounded) are set only when both prices exist and market is not 0.
function LedgerItemStats.Prices(key, evaluateMarket, evaluateRecent)
    local prices = { market = readPrice(evaluateMarket, key), recent = readPrice(evaluateRecent, key) }
    if prices.market and prices.recent then
        prices.diff = prices.recent - prices.market
        if prices.market ~= 0 then
            prices.percent = round(prices.diff * 100 / prices.market)
        end
    end
    return prices
end

-- Returns the unsold stock of an item: { qty, unit, value, recent, recentValue } or nil if no holdings exist.
-- qty counts bags, bank and mail of the characters that keepChar(name) accepts (auctions are not stock: they are
-- on sale). unit is the market price of one item (evaluate(key) gives copper or nil). value = unit * qty.
-- recent is the recent price of one item (evaluateRecent(key)). recentValue = recent * qty.
function LedgerItemStats.Stock(key, holdings, evaluate, keepChar, evaluateRecent)
    if type(holdings) ~= "table" or type(holdings.Count) ~= "function" then
        return nil
    end
    local count = holdings:Count(key)
    local qty = 0
    for _, entry in ipairs(count and count.characters or {}) do
        if keepChar == nil or keepChar(entry.name) then
            qty = qty + (entry.bags or 0) + (entry.bank or 0) + (entry.mail or 0)
        end
    end
    local stock = { qty = qty }
    if qty > 0 then
        stock.unit = readPrice(evaluate, key)
        stock.value = stock.unit and stock.unit * qty or nil
        stock.recent = readPrice(evaluateRecent, key)
        stock.recentValue = stock.recent and stock.recent * qty or nil
    end
    return stock
end
