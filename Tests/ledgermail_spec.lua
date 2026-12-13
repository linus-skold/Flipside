local manifest = require("Tests.manifest")
local ns = {}
assert(loadfile(manifest.path("EventBus")))("Flipside", ns)
assert(loadfile(manifest.path("LedgerRecord")))("Flipside", ns)
assert(loadfile(manifest.path("LedgerBalance")))("Flipside", ns)
assert(loadfile(manifest.path("LedgerMoney")))("Flipside", ns)
assert(loadfile(manifest.path("LedgerMail")))("Flipside", ns)
assert(loadfile(manifest.path("MailHeaders")))("Flipside", ns)

local bus, clock, money, records, timers, subscribed, secrets, tracker, mail, inbox, fps, calls

local function after(seconds, fn)
    timers[#timers + 1] = { at = clock + seconds, fn = fn }
end

local function advance(seconds)
    clock = clock + seconds
    local due, rest = {}, {}
    for _, timer in ipairs(timers) do
        table.insert(timer.at <= clock and due or rest, timer)
    end
    timers = rest
    for _, timer in ipairs(due) do
        timer.fn()
    end
end

local function change(delta)
    money = money + delta
    bus:Emit("PLAYER_MONEY")
end

local STRINGS = {
    AUCTION_SOLD_MAIL_SUBJECT = "Sold: %s",
    AUCTION_EXPIRED_MAIL_SUBJECT = "Expired: %s",
    AUCTION_REMOVED_MAIL_SUBJECT = "Cancelled: %s",
    AUCTION_OUTBID_MAIL_SUBJECT = "Outbid: %s",
    AUCTION_WON_MAIL_SUBJECT = "Won: %s",
}

local function saleMail(buyer, bid, deposit, cut, count)
    return {
        sender = "AH", subject = "Sold: Linen Cloth", money = bid + deposit - cut, itemCount = 0,
        invoice = { type = "seller", itemName = "Linen Cloth", player = buyer, bid = bid, buyout = bid,
            deposit = deposit, consignment = cut, count = count or 20 },
    }
end

local function attach(overrides)
    local deps = {
        bus = bus,
        buffer = {
            Add = function(_, record)
                local ok, message = ns.LedgerRecord.Validate(record)
                if not ok then
                    return false, message
                end
                records[#records + 1] = record
                return true
            end,
        },
        tracker = tracker,
        api = {
            numItems = function()
                calls.numItems = calls.numItems + 1
                return #inbox
            end,
            header = function(index)
                calls.header = calls.header + 1
                return inbox[index]
            end,
            invoice = function(index)
                calls.invoice = calls.invoice + 1
                return inbox[index].invoice
            end,
        },
        now = function()
            return clock
        end,
        serverTime = function()
            return 1700000000 + math.floor(clock)
        end,
        character = function()
            return "Tester-Realm"
        end,
        after = after,
        isSecret = function(value)
            return secrets[value] == true
        end,
        strings = function(name)
            return STRINGS[name]
        end,
        itemKey = function(link)
            return "k:" .. tostring(link)
        end,
        itemKeyByName = function(name)
            return name == "Linen Cloth" and "2589" or nil
        end,
        fingerprints = fps,
    }
    for name, value in pairs(overrides or {}) do
        deps[name] = value
    end
    return ns.LedgerMail.Attach(deps)
end

local function newTracker()
    return ns.LedgerMoney.Attach({
        bus = bus,
        buffer = {
            Add = function(_, record)
                records[#records + 1] = record
                return true
            end,
        },
        getMoney = function()
            return money
        end,
        now = function()
            return clock
        end,
        serverTime = function()
            return 1700000000 + math.floor(clock)
        end,
        character = function()
            return "Tester-Realm"
        end,
        after = after,
        setting = function()
            return false
        end,
        itemKey = function(input)
            return tostring(input)
        end,
    })
end

local function bySource(source)
    local list = {}
    for _, record in ipairs(records) do
        if record.source == source then
            list[#list + 1] = record
        end
    end
    return list
end

local function open()
    bus:Emit("MAIL_SHOW")
    advance(0.4)
end

describe("LedgerMail", function()
    before_each(function()
        subscribed = {}
        bus = ns.EventBus.New({
            onFirstSubscriber = function(event)
                subscribed[#subscribed + 1] = event
            end,
        })
        clock, money, records, timers, secrets, inbox, fps = 100, 100000, {}, {}, {}, {}, {}
        calls = { invoice = 0, numItems = 0, header = 0 }
        tracker = newTracker()
        mail = attach()
    end)

    describe("the first read of a visit", function()
        it("does not read the inbox inside the MAIL_SHOW event", function()
            inbox[1] = saleMail("Rich", 9500, 100, 550)
            bus:Emit("MAIL_SHOW")
            assert.are.equal(0, calls.invoice, "no invoice read")
            assert.are.equal(0, mail:Stats().reads, "no full read")
        end)

        it("writes the sale record when the money comes before the first full read", function()
            inbox[1] = saleMail("Rich", 9500, 100, 550)
            bus:Emit("MAIL_SHOW")
            inbox[1].money = 0
            change(9050)
            advance(0.4)
            advance(2)
            assert.are.equal(1, #bySource("ahSale"))
            assert.are.equal(0, #bySource("mailMoney"))
            assert.are.equal("Rich", bySource("ahSale")[1].counterparty)
        end)

        it("writes the first-sight record of a returned mail at the first full read", function()
            inbox[1] = { sender = "AH", subject = "Expired: Linen Cloth", money = 0, itemCount = 1,
                itemLink = "link:1", itemQuantity = 5 }
            bus:Emit("MAIL_SHOW")
            advance(0.4)
            assert.are.equal(1, #bySource("ahExpired"))
        end)

        it("reads the inbox at the close when the close comes before the first full read", function()
            inbox[1] = saleMail("Rich", 9500, 100, 550)
            bus:Emit("MAIL_SHOW")
            inbox[1].money = 0
            change(9050)
            bus:Emit("MAIL_CLOSED")
            advance(2)
            assert.are.equal(1, #bySource("ahSale"))
            assert.are.equal(0, #bySource("mailMoney"))
        end)

        it("pairs the baseline mail when the inbox reads empty at the close", function()
            inbox[1] = saleMail("Rich", 9500, 100, 550)
            bus:Emit("MAIL_SHOW")
            change(9050)
            inbox[1] = nil
            bus:Emit("MAIL_CLOSED")
            advance(2)
            assert.are.equal(1, #bySource("ahSale"))
            assert.are.equal(0, #bySource("mailMoney"))
        end)

        it("reads once after the debounce and writes the first-sight record", function()
            inbox[1] = saleMail("Rich", 9500, 100, 550)
            bus:Emit("MAIL_SHOW")
            advance(0.4)
            assert.are.equal(1, mail:Stats().reads)
            inbox[1].money = 0
            bus:Emit("MAIL_INBOX_UPDATE")
            advance(0.4)
            change(9050)
            advance(2)
            assert.are.equal(1, #bySource("ahSale"))
        end)

        it("reports a slow scheduled read", function()
            local now, lines = 0, {}
            inbox[1] = saleMail("Rich", 9500, 100, 550)
            attach({
                clock = function()
                    return now
                end,
                slow = function(label, ms)
                    lines[#lines + 1] = { label, ms }
                end,
                api = {
                    numItems = function()
                        now = now + 30
                        return #inbox
                    end,
                    header = function(index)
                        return inbox[index]
                    end,
                    invoice = function(index)
                        return inbox[index].invoice
                    end,
                },
            })
            bus:Emit("MAIL_SHOW")
            advance(0.4)
            assert.are.equal("ledger mail read", lines[1][1])
            assert.is_true(lines[1][2] >= 25)
        end)
    end)

    describe("an invoice that needs the mail text", function()
        local textCalls

        -- The invoice shows only after text(index), as in the client. The subject matches no pattern.
        local function hiddenMail(invoice)
            textCalls = 0
            local entry = { sender = "AH", subject = "Mystery", money = 9050, itemCount = 0, hidden = invoice }
            inbox[1] = entry
            mail = attach({
                api = {
                    numItems = function()
                        return #inbox
                    end,
                    header = function(index)
                        return inbox[index]
                    end,
                    invoice = function(index)
                        return inbox[index].invoice
                    end,
                    text = function(index)
                        textCalls = textCalls + 1
                        inbox[index].invoice = inbox[index].hidden
                    end,
                },
            })
        end

        it("gives an ahSale record when the invoice is there after the text read", function()
            hiddenMail({ type = "seller", itemName = "Linen Cloth", player = "Rich", bid = 9500, buyout = 9500,
                deposit = 100, consignment = 550, count = 20 })
            open()
            assert.are.equal(1, textCalls)
            inbox[1].money = 0
            change(9050)
            advance(2)
            assert.are.equal(1, #records)
            assert.are.equal("ahSale", records[1].source)
            assert.are.equal(9050, records[1].money)
            assert.are.equal("Rich", records[1].counterparty)
            assert.are.equal(0, #bySource("mailMoney"))
        end)

        it("still gives mailMoney when there is no invoice and no subject match", function()
            hiddenMail(nil)
            open()
            assert.is_true(textCalls >= 1)
            inbox[1].money = 0
            change(9050)
            advance(2)
            assert.are.equal(0, #bySource("ahSale"))
            assert.are.equal(1, #bySource("mailMoney"))
        end)

        it("does not read the text while a client mail command is in flight, then reads it", function()
            local busy = true
            hiddenMail({ type = "seller", itemName = "Linen Cloth", player = "Rich", bid = 9500, buyout = 9500,
                deposit = 100, consignment = 550, count = 20 })
            mail = attach({
                busy = function()
                    return busy
                end,
                api = {
                    numItems = function()
                        return #inbox
                    end,
                    header = function(index)
                        return inbox[index]
                    end,
                    invoice = function(index)
                        return inbox[index].invoice
                    end,
                    text = function(index)
                        textCalls = textCalls + 1
                        inbox[index].invoice = inbox[index].hidden
                    end,
                },
            })
            open()
            assert.are.equal(0, textCalls)
            advance(0.4)
            assert.are.equal(0, textCalls, "it still waits while the command is in flight")
            busy = false
            advance(0.4)
            assert.are.equal(1, textCalls)
        end)

        it("does not read the text again when an index shifts", function()
            local reads = 0
            inbox[1] = { sender = "A", subject = "One", money = 100, itemCount = 0 }
            inbox[2] = { sender = "B", subject = "Two", money = 200, itemCount = 0 }
            mail = attach({
                api = {
                    numItems = function()
                        return #inbox
                    end,
                    header = function(index)
                        return inbox[index]
                    end,
                    invoice = function(index)
                        return inbox[index].invoice
                    end,
                    text = function()
                        reads = reads + 1
                    end,
                },
            })
            open()
            assert.are.equal(2, reads)
            table.remove(inbox, 1)
            bus:Emit("MAIL_INBOX_UPDATE")
            advance(0.4)
            assert.are.equal(2, reads)
        end)

        it("does not read the text of a mail without money", function()
            hiddenMail({ type = "seller", itemName = "Linen Cloth", player = "Rich" })
            inbox[1].money = 0
            open()
            assert.are.equal(0, textCalls)
        end)
    end)

    describe("a sale invoice", function()
        it("gives one ahSale record and no mailMoney when the update comes first", function()
            inbox[1] = saleMail("Rich", 9500, 100, 550)
            open()
            bus:Emit("MAIL_SHOW")
            advance(0.4)
            inbox[1].money = 0
            bus:Emit("MAIL_INBOX_UPDATE")
            advance(0.4)
            change(9050)
            advance(2)
            assert.are.equal(1, #records)
            local sale = records[1]
            assert.are.equal("ahSale", sale.source)
            assert.are.equal("sale", sale.type)
            assert.are.equal(9050, sale.money)
            assert.are.equal(9500, sale.bid)
            assert.are.equal(550, sale.cut)
            assert.are.equal(100, sale.deposit)
            assert.are.equal("Rich", sale.counterparty)
            assert.are.equal("2589", sale.item)
            assert.are.equal(20, sale.qty)
            assert.are.equal("seller", sale.invoiceType)
            assert.is_truthy(sale.fp)
            assert.are.equal(0, #bySource("mailMoney"))
        end)

        it("gives the same result when the money change comes first", function()
            inbox[1] = saleMail("Rich", 9500, 100, 550)
            open()
            change(9050)
            assert.are.equal(0, #records)
            inbox[1].money = 0
            bus:Emit("MAIL_INBOX_UPDATE")
            advance(0.4)
            advance(2)
            assert.are.equal(1, #records)
            assert.are.equal("ahSale", records[1].source)
            assert.are.equal(9050, records[1].money)
        end)

        it("matches the update that is read after the money change", function()
            inbox[1] = saleMail("Rich", 9500, 100, 550)
            open()
            inbox[1].money = 0
            change(9050)
            advance(0.4)
            assert.are.equal(1, #records)
            assert.are.equal("ahSale", records[1].source)
            advance(3)
            assert.are.equal(1, #records)
        end)

        it("counts the sale once in the balance graph at the real value", function()
            inbox[1] = saleMail("Rich", 9500, 100, 550)
            open()
            inbox[1].money = 0
            change(9050)
            advance(2)
            local store = {
                Records = function()
                    return {}
                end,
                Sums = function()
                    return {}
                end,
            }
            for _, record in ipairs(records) do
                record.char = "Tester-Realm"
            end
            local events = ns.LedgerBalance.Events(store, "Tester-Realm", nil, records)
            local total = 0
            for _, event in ipairs(events) do
                total = total + event.delta
            end
            assert.are.equal(9050, total)
            assert.are.equal(1, #events)
        end)

        it("pays two sales taken at once with one money change", function()
            inbox[1] = saleMail("Rich", 9500, 100, 550)
            inbox[2] = saleMail("Poor", 2000, 50, 100)
            open()
            inbox[1].money, inbox[2].money = 0, 0
            change(9050 + 1950)
            advance(2)
            assert.are.equal(2, #bySource("ahSale"))
            assert.are.equal(0, #bySource("mailMoney"))
        end)

        it("writes a sale from the mail money when the client gives no invoice", function()
            inbox[1] = { sender = "AH", subject = "Sold: Linen Cloth", money = 800, itemCount = 0 }
            open()
            inbox[1].money = 0
            change(800)
            advance(0.4)
            assert.are.equal(1, #records)
            assert.are.equal("ahSale", records[1].source)
            assert.are.equal(800, records[1].money)
            assert.are.equal("2589", records[1].item)
            assert.are.equal(1, mail:Stats().noInvoice)
        end)

        it("keeps the item name when no key is found", function()
            local item = saleMail("Rich", 100, 10, 5)
            item.invoice.itemName = "Strange Thing"
            inbox[1] = item
            open()
            inbox[1].money = 0
            change(105)
            advance(0.4)
            assert.are.equal("Strange Thing", records[1].itemName)
            assert.is_nil(records[1].item)
        end)

        it("writes a late sale and claims the money after 10 seconds", function()
            inbox[1] = saleMail("Rich", 9500, 100, 550)
            open()
            inbox[1].money = 0
            bus:Emit("MAIL_INBOX_UPDATE")
            advance(0.4)
            advance(11)
            assert.are.equal(1, #bySource("ahSale"))
            bus:Emit("MAIL_SHOW")
            advance(0.4)
            change(9050)
            advance(3)
            assert.are.equal(0, #bySource("mailMoney"))
            assert.are.equal(1, #records)
        end)
    end)

    describe("duplicates", function()
        it("writes no second record after an index shift", function()
            inbox[1] = saleMail("Rich", 9500, 100, 550)
            inbox[2] = saleMail("Poor", 2000, 50, 100)
            open()
            inbox[1].money = 0
            change(9050)
            table.remove(inbox, 1)
            bus:Emit("MAIL_INBOX_UPDATE")
            advance(0.4)
            advance(2)
            bus:Emit("MAIL_INBOX_UPDATE")
            advance(0.4)
            assert.are.equal(1, #records)
        end)

        it("writes no second record after a reload", function()
            inbox[1] = { sender = "AH", subject = "Expired: Linen Cloth", money = 0, itemCount = 1, itemQuantity = 5,
                itemLink = "linen" }
            open()
            assert.are.equal(1, #bySource("ahExpired"))
            bus = ns.EventBus.New()
            tracker = newTracker()
            mail = attach()
            open()
            assert.are.equal(1, #bySource("ahExpired"))
            assert.are.equal(1, mail:Stats().duplicates)
        end)

        it("does not write the sale again when the paid mail stays after a reload", function()
            inbox[1] = saleMail("Rich", 9500, 100, 550)
            open()
            inbox[1].money = 0
            change(9050)
            advance(0.4)
            bus = ns.EventBus.New()
            tracker = newTracker()
            mail = attach()
            open()
            advance(2)
            assert.are.equal(1, #records)
        end)

        it("removes fingerprints older than 31 days", function()
            local now = 1700000000 + 100
            fps = { old = now - 32 * 86400, fresh = now - 30 * 86400 }
            bus = ns.EventBus.New()
            tracker = newTracker()
            mail = attach()
            assert.is_nil(fps.old)
            assert.is_truthy(fps.fresh)
        end)
    end)

    describe("other Auction House mail", function()
        it("records an expired auction once, without money", function()
            inbox[1] = { sender = "AH", subject = "Expired: Linen Cloth", money = 0, itemCount = 1, itemQuantity = 5,
                itemLink = "linen" }
            open()
            bus:Emit("MAIL_INBOX_UPDATE")
            advance(0.4)
            assert.are.equal(1, #records)
            assert.are.equal("expired", records[1].type)
            assert.are.equal("ahExpired", records[1].source)
            assert.are.equal(0, records[1].money)
            assert.are.equal("k:linen", records[1].item)
            assert.are.equal(5, records[1].qty)
        end)

        it("records a cancelled auction", function()
            inbox[1] = { sender = "AH", subject = "Cancelled: Linen Cloth", money = 0, itemCount = 1, itemQuantity = 5,
                itemLink = "linen" }
            open()
            assert.are.equal("ahCancelled", records[1].source)
            assert.are.equal("cancelled", records[1].type)
        end)

        it("gives a buyer invoice no money record", function()
            inbox[1] = { sender = "AH", subject = "Won: Linen Cloth", money = 0, itemCount = 1, itemQuantity = 20,
                itemLink = "linen", invoice = { type = "buyer", itemName = "Linen Cloth", player = "Seller",
                    bid = 9000, buyout = 9000, deposit = 0, consignment = 0, count = 20 } }
            open()
            table.remove(inbox, 1)
            bus:Emit("MAIL_INBOX_UPDATE")
            advance(0.4)
            advance(3)
            assert.are.equal(0, #records)
        end)

        it("gives a pending sale invoice no record", function()
            inbox[1] = { sender = "AH", subject = "Sold: Linen Cloth", money = 0, itemCount = 0,
                invoice = { type = "seller_temp_invoice", itemName = "Linen Cloth", player = "Rich", bid = 5,
                    buyout = 5, deposit = 1, consignment = 1, count = 1 } }
            open()
            assert.are.equal(0, #records)
        end)

        it("records an outbid refund as ahOutbidRefund", function()
            inbox[1] = { sender = "AH", subject = "Outbid: Linen Cloth", money = 700, itemCount = 0 }
            open()
            inbox[1].money = 0
            change(700)
            advance(0.4)
            assert.are.equal(1, #records)
            assert.are.equal("ahOutbidRefund", records[1].source)
            assert.are.equal("income", records[1].type)
        end)
    end)

    describe("money from players", function()
        it("stays mailMoney when the update comes first", function()
            inbox[1] = { sender = "Friend", subject = "Gift", money = 300, itemCount = 0 }
            open()
            inbox[1].money = 0
            change(300)
            advance(2)
            assert.are.equal(1, #records)
            assert.are.equal("mailMoney", records[1].source)
            assert.are.equal(300, records[1].money)
        end)

        it("stays mailMoney when no update comes", function()
            inbox[1] = { sender = "Friend", subject = "Gift", money = 300, itemCount = 0 }
            open()
            change(300)
            advance(2)
            assert.are.equal(1, #records)
            assert.are.equal("mailMoney", records[1].source)
        end)
    end)

    describe("safety", function()
        it("skips a mail with a secret value", function()
            secrets["Secret Sender"] = true
            inbox[1] = { sender = "Secret Sender", subject = "Gift", money = 300, itemCount = 0 }
            open()
            assert.is_true(mail:Stats().skipped >= 1)
            change(300)
            advance(2)
            assert.are.equal("mailMoney", records[1].source)
        end)

        it("listens only to mail events and installs no hook", function()
            local original = _G.hooksecurefunc
            _G.hooksecurefunc = function()
                error("hook installed")
            end
            inbox[1] = saleMail("Rich", 9500, 100, 550)
            open()
            _G.hooksecurefunc = original
            local allowed = {}
            for _, event in ipairs(ns.LedgerMail.EVENTS) do
                allowed[event] = true
            end
            for _, event in ipairs(subscribed) do
                if event:find("MAIL", 1, true) then
                    assert.is_true(allowed[event], event)
                end
                assert.are_not.equal("COMBAT_LOG_EVENT_UNFILTERED", event)
            end
        end)

        it("has no hook and no GetInboxText call in the code", function()
            local handle = assert(io.open(manifest.path("LedgerMail"), "rb"))
            local source = handle:read("*a")
            handle:close()
            local code = {}
            for line in source:gmatch("[^\n]+") do
                if not line:match("^%s*%-%-") then
                    code[#code + 1] = line
                end
            end
            local joined = table.concat(code, "\n")
            assert.is_nil(joined:find("hooksecurefunc", 1, true))
            assert.is_nil(joined:find("GetInboxText", 1, true))
            assert.is_nil(joined:find("RegisterEvent", 1, true))
        end)

        it("reads no invoice when the flavour turns it off and still finds a sale", function()
            bus = ns.EventBus.New()
            tracker = newTracker()
            mail = attach({ invoices = false })
            inbox[1] = saleMail("Rich", 9500, 100, 550)
            open()
            inbox[1].money = 0
            change(9050)
            advance(0.4)
            assert.are.equal(0, calls.invoice)
            assert.are.equal("ahSale", records[1].source)
        end)

        it("makes the pattern from a client format text", function()
            assert.are.equal("Axe (x)", ("Won: Axe (x)"):match(ns.LedgerMail.FormatToPattern("Won: %s")))
            assert.is_nil(ns.LedgerMail.FormatToPattern(nil))
        end)
    end)

    describe("the shared header snapshot", function()
        local snapshot, rawCalls

        before_each(function()
            bus = ns.EventBus.New({})
            rawCalls = 0
            snapshot = ns.MailHeaders.New(function(index)
                rawCalls = rawCalls + 1
                return inbox[index]
            end, bus)
            tracker = newTracker()
            mail = attach({
                api = {
                    numItems = function()
                        return #inbox
                    end,
                    header = function(index)
                        calls.header = calls.header + 1
                        return inbox[index]
                    end,
                    headerCached = function(index)
                        return (snapshot.Read(index))
                    end,
                    invoice = function(index)
                        return inbox[index].invoice
                    end,
                },
            })
        end)

        it("gives one header pass for a burst of MAIL_INBOX_UPDATE with the other readers", function()
            for index = 1, 3 do
                inbox[index] = saleMail("Buyer" .. index, 1000 * index, 10, 5)
                inbox[index].subject = "Sold: Item " .. index
                inbox[index].invoice.itemName = "Item " .. index
            end
            open()
            inbox[2].money = 0
            calls.header = 0
            local before = rawCalls
            for _ = 1, 5 do
                bus:Emit("MAIL_INBOX_UPDATE")
            end
            -- The capture and the inbox list read the same headers after the same burst.
            for index = 1, 3 do
                snapshot.Read(index)
            end
            advance(0.4)
            for index = 1, 3 do
                snapshot.Read(index)
            end
            assert.are.equal(3, rawCalls - before, "one client read for each mail")
            -- Pass 1 of the ledger read is live: one read for each mail, once for the debounced read.
            assert.are.equal(3, calls.header, "live reads do not grow with the events of the burst")
            inbox[2].money = 5
            calls.header = 0
            for _ = 1, 20 do
                bus:Emit("MAIL_INBOX_UPDATE")
            end
            advance(0.4)
            assert.are.equal(3, calls.header, "20 events give the same count")
        end)

        it("reads pass 1 live, so a cached header cannot pair with the invoice of another mail", function()
            inbox[1] = saleMail("Old", 1000, 10, 5)
            open()
            bus:Emit("MAIL_INBOX_UPDATE")
            snapshot.Read(1) -- another reader fills the cache with the old mail
            inbox[1] = saleMail("New", 2000, 10, 5)
            inbox[2] = saleMail("Other", 3000, 10, 5)
            inbox[2].subject = "Sold: Item 2"
            calls.header = 0
            advance(0.4)
            assert.is_true(calls.header >= #inbox, "pass 1 reads each header live")
            local seen = {}
            for _, record in ipairs(records) do
                seen[#seen + 1] = record.counterparty
            end
            for _, name in ipairs(seen) do
                assert.are_not.equal("Old", name)
            end
        end)

        it("reads live in the read in one piece at the close", function()
            inbox[1] = saleMail("Rich", 9500, 100, 550)
            open()
            local before = rawCalls
            inbox[1].money = 0
            bus:Emit("MAIL_INBOX_UPDATE")
            bus:Emit("MAIL_CLOSED")
            assert.is_true(calls.header > 0, "the sync read reads live")
            assert.are.equal(before, rawCalls)
        end)
    end)
    describe("the cost of a read", function()
        local function fiveSales()
            for index = 1, 5 do
                inbox[index] = saleMail("Buyer" .. index, 1000 * index, 10, 5)
                inbox[index].subject = "Sold: Item " .. index
                inbox[index].invoice.itemName = "Item " .. index
            end
            open()
        end

        it("does not read the inbox at PLAYER_MONEY", function()
            fiveSales()
            inbox[1].money = 0
            local reads, headers, numItems = mail:Stats().reads, calls.header, calls.numItems
            change(1005)
            assert.are.equal(reads, mail:Stats().reads)
            assert.are.equal(headers, calls.header)
            assert.are.equal(numItems, calls.numItems)
            assert.are.equal(0, #records)
            advance(0.4)
            assert.are.equal(reads + 1, mail:Stats().reads)
            assert.are.equal(1, #bySource("ahSale"))
            assert.are.equal("Buyer1", records[1].counterparty)
        end)

        it("gives one full read for a burst of money takes and the right record for each", function()
            fiveSales()
            local reads = mail:Stats().reads
            for index = 1, 5 do
                inbox[index].money = 0
                bus:Emit("MAIL_INBOX_UPDATE")
                change(1000 * index + 5)
                advance(0.01)
            end
            advance(0.4)
            advance(2)
            assert.are.equal(reads + 1, mail:Stats().reads)
            assert.are.equal(5, #bySource("ahSale"))
            assert.are.equal(0, #bySource("mailMoney"))
            for _, record in ipairs(bySource("ahSale")) do
                assert.is_truthy(record.counterparty:match("^Buyer%d$"))
            end
        end)

        it("makes no full read when the header signature is the same", function()
            fiveSales()
            local reads, invoices = mail:Stats().reads, calls.invoice
            bus:Emit("MAIL_INBOX_UPDATE")
            advance(0.4)
            bus:Emit("MAIL_INBOX_UPDATE")
            advance(0.4)
            assert.are.equal(reads, mail:Stats().reads)
            assert.are.equal(invoices, calls.invoice)
            assert.is_true(mail:Stats().unchanged >= 2)
            inbox[2].money = 0
            bus:Emit("MAIL_INBOX_UPDATE")
            advance(0.4)
            assert.are.equal(reads + 1, mail:Stats().reads)
        end)

        it("reads the invoice only of the changed mail (cache miss), the others hit", function()
            fiveSales()
            local stats = mail:Stats()
            assert.are.equal(5, stats.cacheMisses)
            assert.are.equal(0, stats.cacheHits)
            local invoices = calls.invoice
            inbox[2].money = 0
            bus:Emit("MAIL_INBOX_UPDATE")
            advance(0.4)
            stats = mail:Stats()
            assert.are.equal(invoices + 1, calls.invoice)
            assert.are.equal(4, stats.cacheHits)
            assert.are.equal(6, stats.cacheMisses)
        end)

        it("reads no invoice for the mails that stay after one mail is taken and deleted", function()
            fiveSales()
            local invoices = calls.invoice
            change(3005)
            table.remove(inbox, 3)
            bus:Emit("MAIL_INBOX_UPDATE")
            advance(0.4)
            advance(2)
            assert.are.equal(invoices, calls.invoice)
            assert.are.equal(4, mail:Stats().cacheHits)
            local sales = bySource("ahSale")
            assert.are.equal(1, #sales)
            assert.are.equal("Buyer3", sales[1].counterparty)
            assert.are.equal(0, #bySource("mailMoney"))
            -- The shifted mails give no new record at the next read.
            inbox[3].money = 0
            bus:Emit("MAIL_INBOX_UPDATE")
            advance(0.4)
            change(4005)
            advance(2)
            assert.are.equal(2, #bySource("ahSale"))
            assert.are.equal("Buyer4", bySource("ahSale")[2].counterparty)
        end)

        it("does not cache mails with the same header, so each keeps its own invoice", function()
            inbox[1] = saleMail("Rich", 9500, 100, 550)
            inbox[2] = saleMail("Poor", 9500, 100, 550)
            open()
            assert.are.equal(0, mail:Stats().cacheHits)
            assert.are.equal(0, mail:Stats().cacheMisses)
            local invoices = calls.invoice
            inbox[1].money = 0
            bus:Emit("MAIL_INBOX_UPDATE")
            advance(0.4)
            assert.are.equal(invoices + 2, calls.invoice)
            assert.are.equal(0, mail:Stats().cacheHits)
        end)

        it("drops the cache of a gone mail and on MAIL_SHOW and MAIL_CLOSED", function()
            fiveSales()
            table.remove(inbox, 5)
            bus:Emit("MAIL_INBOX_UPDATE")
            advance(0.4)
            local hits = mail:Stats().cacheHits
            assert.are.equal(4, hits)
            -- A mail that comes back with the same header is a miss.
            inbox[5] = saleMail("Buyer5", 5000, 10, 5)
            inbox[5].subject = "Sold: Item 5"
            inbox[5].invoice.itemName = "Item 5"
            local invoices = calls.invoice
            bus:Emit("MAIL_INBOX_UPDATE")
            advance(0.4)
            assert.are.equal(invoices + 1, calls.invoice)
            bus:Emit("MAIL_CLOSED")
            open()
            assert.are.equal(0, mail:Stats().cacheHits - (hits + 4))
            local misses = mail:Stats().cacheMisses
            bus:Emit("MAIL_CLOSED")
            open()
            assert.are.equal(misses + 5, mail:Stats().cacheMisses)
        end)

        it("writes the sale when the mailbox closes before the scheduled read", function()
            fiveSales()
            inbox[3].money = 0
            change(3005)
            inbox = {}
            bus:Emit("MAIL_CLOSED")
            advance(0.4)
            advance(2)
            assert.are.equal(1, #bySource("ahSale"))
            assert.are.equal("Buyer3", bySource("ahSale")[1].counterparty)
            assert.are.equal(0, #bySource("mailMoney"))
        end)

        it("writes no sale for a mail that stays when the mailbox closes", function()
            fiveSales()
            inbox[3].money = 0
            change(3005)
            inbox = {}
            bus:Emit("MAIL_CLOSED")
            advance(15)
            assert.are.equal(1, #bySource("ahSale"))
            assert.are.equal(1, #records)
        end)

        it("reads the text of a mail once", function()
            local textCalls = 0
            inbox[1] = { sender = "AH", subject = "Mystery", money = 9050, itemCount = 0 }
            inbox[2] = { sender = "Bob", subject = "Gift", money = 300, itemCount = 0 }
            mail = attach({
                api = {
                    numItems = function()
                        return #inbox
                    end,
                    header = function(index)
                        return inbox[index]
                    end,
                    invoice = function(index)
                        return inbox[index].invoice
                    end,
                    text = function()
                        textCalls = textCalls + 1
                    end,
                },
            })
            open()
            assert.are.equal(2, textCalls)
            inbox[2].money = 0
            bus:Emit("MAIL_INBOX_UPDATE")
            advance(0.4)
            assert.are.equal(2, textCalls)
        end)
    end)

    describe("a won-auction mail", function()
        local textCalls, filled

        local function wonMail(invoice)
            textCalls, filled = 0, {}
            inbox[1] = { sender = "AH", subject = "Won: Linen Cloth", money = 0, itemCount = 1, hidden = invoice }
            mail = attach({
                api = {
                    numItems = function()
                        return #inbox
                    end,
                    header = function(index)
                        return inbox[index]
                    end,
                    invoice = function(index)
                        return inbox[index].invoice
                    end,
                    text = function(index)
                        textCalls = textCalls + 1
                        inbox[index].invoice = inbox[index].hidden
                    end,
                },
                fillSeller = function(item, qty, seller)
                    filled[#filled + 1] = { item = item, qty = qty, seller = seller }
                    return true
                end,
            })
        end

        local BUYER_INVOICE = { type = "buyer", itemName = "Linen Cloth", player = "Poor", bid = 900, buyout = 900,
            deposit = 0, consignment = 0, count = 5 }

        it("reads the text and gives the seller to the purchase", function()
            wonMail(BUYER_INVOICE)
            open()
            assert.are.equal(1, textCalls)
            assert.are.same({ { item = "2589", qty = 5, seller = "Poor" } }, filled)
            assert.are.equal(1, mail:Stats().sellers)
            assert.are.equal(0, #records)
        end)

        it("fills once for the same mail on a later visit", function()
            wonMail(BUYER_INVOICE)
            open()
            bus:Emit("MAIL_CLOSED")
            inbox[1].invoice = nil
            open()
            assert.are.equal(1, #filled)
        end)

        it("does nothing when the invoice names no seller", function()
            wonMail({ type = "buyer", itemName = "Linen Cloth", count = 5 })
            open()
            assert.are.equal(0, #filled)
        end)

        it("does nothing when the item name has no key", function()
            wonMail({ type = "buyer", itemName = "Unknown Thing", player = "Poor", count = 1 })
            open()
            assert.are.equal(0, #filled)
        end)

        it("does not fill from a sale invoice", function()
            wonMail(nil)
            inbox[1].subject = "Sold: Linen Cloth"
            inbox[1].hidden = saleMail("Rich", 9500, 100, 550).invoice
            open()
            assert.are.equal(0, #filled)
        end)
    end)

    describe("a read in steps", function()
        local function expiredMails(total)
            for index = 1, total do
                inbox[index] = { sender = "AH", subject = "Expired: Item " .. index, money = 0, itemCount = 1,
                    itemLink = "link:" .. index, itemQuantity = index }
            end
        end

        local function steps(total)
            for _ = 1, total do
                advance(0.01)
            end
        end

        -- The records as sorted texts, so that two runs can be compared.
        local function recordTexts()
            local texts = {}
            for _, record in ipairs(records) do
                texts[#texts + 1] = table.concat({ record.source, tostring(record.item), tostring(record.itemName),
                    tostring(record.qty) }, "|")
            end
            table.sort(texts)
            return texts
        end

        it("reads only READS_PER_STEP invoices in the first frame of the read", function()
            expiredMails(30)
            open()
            assert.are.equal(ns.LedgerMail.READS_PER_STEP, calls.invoice)
            assert.are.equal(0, #records)
            assert.is_true(mail:HasPending())
        end)

        it("gives the same records as a read in one piece", function()
            expiredMails(30)
            open()
            steps(10)
            assert.are.equal(30, calls.invoice)
            assert.are.equal(30, #bySource("ahExpired"))
            local sliced = recordTexts()
            local per = ns.LedgerMail.READS_PER_STEP
            ns.LedgerMail.READS_PER_STEP = 1000
            -- A second run on a new bus, so that the first reader does not listen.
            bus = ns.EventBus.New({})
            records, timers, fps = {}, {}, {}
            tracker = newTracker()
            mail = attach()
            open()
            ns.LedgerMail.READS_PER_STEP = per
            assert.are.same(sliced, recordTexts())
            assert.is_false(mail:HasPending())
        end)

        it("writes no record twice when the read ends and a later read follows", function()
            expiredMails(30)
            open()
            steps(10)
            inbox[31] = { sender = "AH", subject = "Expired: Item 31", money = 0, itemCount = 1,
                itemLink = "link:31" }
            bus:Emit("MAIL_INBOX_UPDATE")
            advance(0.4)
            steps(3)
            assert.are.equal(31, #bySource("ahExpired"))
        end)

        it("goes on when a burst comes during the read and checks the inbox after it", function()
            expiredMails(30)
            open()
            bus:Emit("MAIL_INBOX_UPDATE")
            advance(0.4)
            assert.are.equal(0, #records, "the debounced read does not replace the read in steps")
            steps(10)
            assert.are.equal(30, calls.invoice, "each invoice is read once")
            assert.are.equal(30, #bySource("ahExpired"))
            assert.is_true(mail:HasPending(), "a read after the end is scheduled")
            advance(0.4)
            assert.are.equal(30, calls.invoice, "the inbox did not change: no new read")
            assert.are.equal(30, #bySource("ahExpired"))
            assert.is_true(mail:Stats().unchanged >= 1)
            assert.is_false(mail:HasPending())
        end)

        it("reads a new mail that comes during the steps with the read after them", function()
            expiredMails(30)
            open()
            inbox[31] = { sender = "AH", subject = "Expired: Item 31", money = 0, itemCount = 1,
                itemLink = "link:31" }
            bus:Emit("MAIL_INBOX_UPDATE")
            advance(0.4)
            steps(10)
            assert.are.equal(30, #bySource("ahExpired"))
            advance(0.4)
            steps(3)
            assert.are.equal(31, #bySource("ahExpired"))
            assert.are.equal(31, calls.invoice, "only the new mail is read")
        end)

        it("never reads or caches the invoice of the wrong mail when the indexes shift between steps", function()
            for index = 1, 12 do
                inbox[index] = saleMail("Buyer" .. index, 1000 * index, 10, 5)
                inbox[index].subject = "Sold: Item " .. index
                inbox[index].invoice.itemName = "Item " .. index
            end
            open()
            assert.are.equal(8, calls.invoice)
            table.remove(inbox, 1)
            steps(1)
            assert.are.equal(8, calls.invoice, "the header check stops the read before the call")
            assert.are.equal(1, mail:Stats().stale)
            advance(0.4)
            steps(3)
            assert.are.equal(11, #inbox)
            -- Item 9 now sits at index 8. Its invoice must be the invoice of Buyer9.
            assert.are.equal("Sold: Item 9", inbox[8].subject)
            inbox[8].money = 0
            change(9005)
            advance(0.4)
            advance(2)
            assert.are.equal(1, #bySource("ahSale"))
            assert.are.equal("Buyer9", bySource("ahSale")[1].counterparty)
        end)

        it("reads the rest in one piece when the mailbox closes before the read ends", function()
            expiredMails(30)
            open()
            bus:Emit("MAIL_CLOSED")
            assert.are.equal(30, calls.invoice)
            assert.are.equal(30, #bySource("ahExpired"))
            steps(10)
            assert.are.equal(30, calls.invoice, "no step runs after the close")
            assert.are.equal(30, #bySource("ahExpired"))
        end)

        it("pairs the baseline with a gain when the inbox is empty at a close in the read", function()
            for index = 1, 12 do
                inbox[index] = saleMail("Buyer" .. index, 1000 * index, 10, 5)
                inbox[index].subject = "Sold: Item " .. index
                inbox[index].invoice.itemName = "Item " .. index
            end
            open()
            inbox[3].money = 0
            change(3005)
            inbox = {}
            bus:Emit("MAIL_CLOSED")
            advance(2)
            assert.are.equal(1, #bySource("ahSale"))
            assert.are.equal("Item 3", bySource("ahSale")[1].itemName)
            assert.are.equal(0, #bySource("mailMoney"))
        end)

        it("reports each slow step", function()
            local now, lines = 0, {}
            expiredMails(20)
            attach({
                clock = function()
                    return now
                end,
                slow = function(label)
                    lines[#lines + 1] = label
                end,
                api = {
                    numItems = function()
                        return #inbox
                    end,
                    header = function(index)
                        return inbox[index]
                    end,
                    invoice = function()
                        now = now + 30
                        return nil
                    end,
                },
            })
            open()
            steps(5)
            assert.is_true(#lines >= 3)
            assert.are.equal("ledger mail read", lines[3])
        end)
    end)

    describe("the taken event", function()
        it("fires once with the amount when the player takes the money of a mail", function()
            local taken = {}
            bus:Subscribe(ns.LedgerMail.EVENT_TAKEN, "spec", function(_, amount)
                taken[#taken + 1] = amount
            end)
            inbox[1] = { sender = "Bob", subject = "Gold", money = 5000, itemCount = 0 }
            open()
            assert.are.equal(0, #taken)
            inbox[1].money = 0
            change(5000)
            advance(2)
            assert.are.same({ 5000 }, taken)
        end)

        it("does not fire for a money change without a mail", function()
            local taken = {}
            bus:Subscribe(ns.LedgerMail.EVENT_TAKEN, "spec", function(_, amount)
                taken[#taken + 1] = amount
            end)
            inbox[1] = { sender = "Bob", subject = "Items", money = 0, itemCount = 1 }
            open()
            change(-30)
            advance(2)
            assert.are.equal(0, #taken)
        end)
    end)
end)