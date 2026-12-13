local manifest = require("Tests.manifest")
describe("InventoryCapture", function()
    local ns, bus, saved, timers, reports, bags, bankSlots, mail, owned, failBags, attachmentReads, taking,
        headerCached

    local function link(id)
        return "|cff1eff00|Hitem:" .. id .. "::::::::60:::::|h[x]|h|r"
    end

    local function rawHeader(i)
        local m = mail[i]
        local name = m.name or i
        return "pkg", "stat", "Sender" .. name, "Subject" .. name, m.money or 0, 0, 3, #m,
            false, false, false, false, false, m.qty, nil
    end

    local function attach(extra)
        local holdings = {
            SetLocation = function(_, location, items)
                saved[#saved + 1] = { location = location, items = items }
                return true
            end,
        }
        local deps = {
            bus = bus,
            holdings = holdings,
            holdingsRead = ns.HoldingsRead,
            api = {
                container = {
                    numSlots = function(bag)
                        if failBags then error("boom") end
                        local list = bag >= 6 and bankSlots[bag] or bags[bag]
                        return list and #list or 0
                    end,
                    itemInfo = function(bag, slot)
                        return (bag >= 6 and bankSlots[bag] or bags[bag])[slot]
                    end,
                },
                mail = {
                    headerCached = function(i)
                        return (headerCached or rawHeader)(i)
                    end,
                    numItems = function() return #mail end,
                    header = function(i)
                        return rawHeader(i)
                    end,
                    itemLink = function(i, a)
                        attachmentReads = attachmentReads + 1
                        return mail[i][a] and mail[i][a].link
                    end,
                    itemInfo = function(i, a) return "n", 0, "t", mail[i][a].count end,
                },
                auctions = { owned = function() return owned end },
            },
            resolver = ns.ScanKey.New({}),
            after = function(seconds, fn)
                timers[#timers + 1] = { seconds = seconds, fn = fn }
            end,
            report = function(message) reports[#reports + 1] = message end,
            take = { IsActive = function() return taking end },
        }
        for name, value in pairs(extra or {}) do
            deps[name] = value
        end
        return ns.InventoryCapture.Attach(deps)
    end

    local function run()
        local due = timers
        timers = {}
        for _, t in ipairs(due) do t.fn() end
    end

    local function last(location)
        for i = #saved, 1, -1 do
            if saved[i].location == location then return saved[i].items end
        end
    end

    before_each(function()
        ns = {}
        for _, name in ipairs({ "EventBus", "ItemString", "ScanKey", "HoldingsRead",
            "InventoryCapture" }) do
            assert(loadfile(manifest.path(name)))("Flipside", ns)
        end
        bus = ns.EventBus.New({})
        saved, timers, reports, failBags, attachmentReads, taking = {}, {}, {}, false, 0, false
        headerCached = nil
        bags = { [0] = { { itemID = 10, hyperlink = link(10), stackCount = 4 } } }
        bankSlots = { [6] = { { itemID = 20, hyperlink = link(20), stackCount = 2 } } }
        mail = { { { link = link(30), count = 5 } } }
        owned = { { itemLink = link(40), quantity = 7, status = 0 } }
        attach()
    end)

    it("reads the bags once at login after the delay", function()
        assert.are.equal(0.5, timers[1].seconds)
        assert.are.equal(0, #saved)
        run()
        assert.are.equal(1, #saved)
        assert.are.equal(4, last("bags")["10"])
    end)

    it("reads the bags once for a burst of events", function()
        run()
        saved = {}
        for _ = 1, 5 do bus:Emit("BAG_UPDATE_DELAYED") end
        assert.are.equal(1, #timers)
        run()
        assert.are.equal(1, #saved)
        bags[0][1].stackCount = 9
        bus:Emit("BAG_UPDATE_DELAYED")
        run()
        assert.are.equal(9, last("bags")["10"])
    end)

    it("reads the bank only while it is open", function()
        bus:Emit("PLAYERBANKSLOTS_CHANGED")
        run()
        assert.is_nil(last("bank"))
        bus:Emit("BANKFRAME_OPENED")
        assert.are.equal(2, last("bank")["20"])
        bankSlots[6][1].stackCount = 3
        bus:Emit("PLAYERBANKSLOTS_CHANGED")
        run()
        assert.are.equal(3, last("bank")["20"])
        bus:Emit("BANKFRAME_CLOSED")
        saved = {}
        bus:Emit("PLAYERBANKSLOTS_CHANGED")
        run()
        assert.are.equal(0, #saved)
    end)

    it("reads mail and own auctions", function()
        bus:Emit("MAIL_INBOX_UPDATE")
        bus:Emit("OWNED_AUCTIONS_UPDATED")
        run()
        assert.are.equal(5, last("mail")["30"])
        assert.are.equal(7, last("auctions")["40"])
    end)

    it("reads the signature from the shared header snapshot", function()
        local cached = 0
        headerCached = function(i)
            cached = cached + 1
            return rawHeader(i)
        end
        bus:Emit("MAIL_INBOX_UPDATE")
        run()
        assert.are.equal(#mail, cached, "one cached read for each mail in the signature")
        assert.are.equal(5, last("mail")["30"])
    end)

    it("skips the attachment read and the save when the inbox headers do not change", function()
        bus:Emit("MAIL_INBOX_UPDATE")
        run()
        local reads = attachmentReads
        assert.is_true(reads > 0)
        saved = {}
        bus:Emit("MAIL_INBOX_UPDATE")
        run()
        assert.are.equal(reads, attachmentReads, "no attachment read")
        assert.is_nil(last("mail"), "no SetLocation call")
        mail[1].money = 50
        bus:Emit("MAIL_INBOX_UPDATE")
        run()
        assert.are.equal(5, last("mail")["30"], "a changed header makes a new read")
        saved = {}
        mail[2] = { { link = link(31), count = 2 } }
        bus:Emit("MAIL_INBOX_UPDATE")
        run()
        assert.are.equal(2, last("mail")["31"], "a new mail makes a new read")
    end)

    it("reads the mail again after a read with errors", function()
        local info = ns.HoldingsRead.Mail
        local calls = 0
        ns.HoldingsRead.Mail = function(...)
            calls = calls + 1
            local items = info(...)
            return items, { errors = 1 }
        end
        bus:Emit("MAIL_INBOX_UPDATE")
        run()
        bus:Emit("MAIL_INBOX_UPDATE")
        run()
        ns.HoldingsRead.Mail = info
        assert.are.equal(2, calls)
    end)

    describe("the mail read per mail", function()
        local function manyMails(total)
            mail = {}
            for index = 1, total do
                mail[index] = { { link = link(100 + index), count = index }, name = index }
            end
        end

        local function total()
            local sum = 0
            for _, count in pairs(last("mail") or {}) do sum = sum + count end
            return sum
        end

        it("reads again only the mail whose header changed", function()
            manyMails(3)
            bus:Emit("MAIL_INBOX_UPDATE")
            run()
            assert.are.equal(3, attachmentReads)
            assert.are.equal(6, total())
            mail[2].money = 5
            bus:Emit("MAIL_INBOX_UPDATE")
            run()
            assert.are.equal(4, attachmentReads, "one mail read again")
            assert.are.equal(6, total())
            mail[4] = { { link = link(104), count = 10 } }
            bus:Emit("MAIL_INBOX_UPDATE")
            run()
            assert.are.equal(5, attachmentReads, "only the new mail is read")
            assert.are.equal(16, total())
        end)

        it("makes no attachment call for a mail with no items", function()
            mail = { {}, { { link = link(31), count = 2 } } }
            bus:Emit("MAIL_INBOX_UPDATE")
            run()
            assert.are.equal(1, attachmentReads)
            assert.are.equal(2, last("mail")["31"])
        end)

        it("does not use the cache for two mails with the same header", function()
            mail = { { { link = link(31), count = 2 } }, { { link = link(32), count = 3 } } }
            local api = {
                numItems = function() return #mail end,
                header = function() return "pkg", "stat", "Same", "Same", 0, 0, 3, 1 end,
                itemLink = function(i, a) return mail[i][a] and mail[i][a].link end,
                itemInfo = function(i, a) return "n", 0, "t", mail[i][a].count end,
            }
            local store = {}
            local items = ns.HoldingsRead.Mail(api, ns.ScanKey.New({}), { cache = {}, store = store })
            assert.are.equal(2, items["31"])
            assert.are.equal(3, items["32"])
            assert.is_nil(next(store), "equal headers are not cached")
        end)

        it("reads many mails in steps and saves once with the same result", function()
            manyMails(25)
            bus:Emit("MAIL_INBOX_UPDATE")
            run()
            assert.is_nil(last("mail"), "the first frame does not end the read")
            assert.are.equal(ns.HoldingsRead.MAIL_READS_PER_STEP, attachmentReads)
            run()
            assert.is_nil(last("mail"))
            run()
            assert.are.equal(25, attachmentReads)
            assert.are.equal(325, total())
            local count = #saved
            run()
            assert.are.equal(count, #saved, "no step after the end")
        end)

        it("starts again on a new event and drops the results of the old read", function()
            manyMails(25)
            bus:Emit("MAIL_INBOX_UPDATE")
            run()
            bus:Emit("MAIL_INBOX_UPDATE")
            run()
            run()
            run()
            run()
            run()
            assert.are.equal(35, attachmentReads, "10 of the old read, then all 25 again")
            assert.are.equal(325, total())
        end)

        it("never caches the wrong mail when the indexes shift between two steps", function()
            manyMails(25)
            bus:Emit("MAIL_INBOX_UPDATE")
            run()
            assert.are.equal(10, attachmentReads)
            table.remove(mail, 1)
            run()
            assert.are.equal(10, attachmentReads, "the check stops the read before a client call")
            assert.is_nil(last("mail"), "no result is saved")
            run()
            run()
            run()
            run()
            assert.are.equal(324, total())
            assert.is_nil(last("mail")["101"])
            assert.are.equal(2, last("mail")["102"])
            assert.are.equal(25, last("mail")["125"])
            assert.are.equal(34, attachmentReads, "10 of the stopped read, then the 24 mails")
        end)

        it("empties the cache at MAIL_SHOW and at MAIL_CLOSED", function()
            for _, event in ipairs({ "MAIL_SHOW", "MAIL_CLOSED" }) do
                manyMails(3)
                attachmentReads = 0
                bus:Emit("MAIL_CLOSED")
                bus:Emit("MAIL_INBOX_UPDATE")
                run()
                assert.are.equal(3, attachmentReads)
                bus:Emit(event)
                mail[4] = { { link = link(104), count = 10 }, name = 4 }
                bus:Emit("MAIL_INBOX_UPDATE")
                run()
                assert.are.equal(3 + 4, attachmentReads, "all mails are read again after " .. event)
                mail = {}
                bus:Emit("MAIL_INBOX_UPDATE")
                run()
            end
        end)

        it("reads again when only the first item quantity of a mail changes", function()
            mail = { { { link = link(31), count = 2 }, qty = 2 } }
            bus:Emit("MAIL_INBOX_UPDATE")
            run()
            assert.are.equal(1, attachmentReads)
            mail[1].qty = 3
            bus:Emit("MAIL_INBOX_UPDATE")
            run()
            assert.are.equal(2, attachmentReads, "the signature is not the same")
        end)

        it("has the first item quantity and link in the key of a mail", function()
            local reads, currentLink, quantity = 0, link(31), 2
            local api = {
                numItems = function() return 1 end,
                header = function()
                    return "p", "s", "Bob", "Hi", 0, 0, 3, 1, false, false, false, false, false, quantity, currentLink
                end,
                itemLink = function() reads = reads + 1 return currentLink end,
                itemInfo = function() return "n", 0, "t", quantity end,
            }
            local resolver = ns.ScanKey.New({})
            local first = {}
            local items = ns.HoldingsRead.Mail(api, resolver, { cache = {}, store = first })
            assert.are.equal(2, items["31"])
            local second = {}
            ns.HoldingsRead.Mail(api, resolver, { cache = first, store = second })
            assert.are.equal(1, reads, "the same header uses the cache")
            currentLink, quantity = link(32), 5
            items = ns.HoldingsRead.Mail(api, resolver, { cache = second, store = {} })
            assert.are.equal(2, reads, "a new link or quantity makes a new read")
            assert.are.equal(5, items["32"])
            assert.is_nil(items["31"])
        end)

        it("ends the read at MAIL_CLOSED and keeps the saved location", function()
            manyMails(25)
            bus:Emit("MAIL_INBOX_UPDATE")
            run()
            bus:Emit("MAIL_CLOSED")
            run()
            run()
            run()
            assert.are.equal(ns.HoldingsRead.MAIL_READS_PER_STEP, attachmentReads)
            assert.is_nil(last("mail"))
        end)

        it("stops the read while a take runs and reads again when the take ends", function()
            manyMails(25)
            bus:Emit("MAIL_INBOX_UPDATE")
            run()
            taking = true
            run()
            run()
            assert.are.equal(ns.HoldingsRead.MAIL_READS_PER_STEP, attachmentReads)
            assert.is_nil(last("mail"))
            taking = false
            bus:Emit("Flipside.MailTakeEnded")
            run()
            run()
            run()
            assert.are.equal(325, total())
            assert.are.equal(35, attachmentReads, "the stopped read gives no cache: 10, then all 25")
        end)

        it("reports a slow step as mail holdings read", function()
            local now, labels = 0, {}
            manyMails(25)
            timers = {}
            attach({
                clock = function()
                    now = now + 30
                    return now
                end,
                slow = function(label) labels[#labels + 1] = label end,
            })
            bus:Emit("MAIL_INBOX_UPDATE")
            run()
            run()
            local found = false
            for _, label in ipairs(labels) do
                found = found or label == "mail holdings read"
            end
            assert.is_true(found)
        end)
    end)

    it("reports a failing read once", function()
        failBags = true
        run()
        bus:Emit("BAG_UPDATE_DELAYED")
        run()
        assert.is_true(#reports >= 1)
        local first = #reports
        bus:Emit("BAG_UPDATE_DELAYED")
        run()
        assert.are.equal(first, #reports)
    end)

    local function countOf(location)
        local n = 0
        for _, entry in ipairs(saved) do
            if entry.location == location then n = n + 1 end
        end
        return n
    end

    it("skips the bag and mail reads while a take runs and reads each once when it ends", function()
        run()
        saved = {}
        taking = true
        for _ = 1, 4 do
            bus:Emit("BAG_UPDATE_DELAYED")
            bus:Emit("MAIL_INBOX_UPDATE")
            run()
        end
        assert.are.equal(0, #saved)
        taking = false
        bus:Emit("Flipside.MailTakeEnded")
        assert.are.equal(1, countOf("bags"))
        assert.are.equal(1, countOf("mail"))
        bus:Emit("Flipside.MailTakeEnded")
        assert.are.equal(1, countOf("bags"), "the skipped read runs once")
        assert.are.equal(1, countOf("mail"))
        assert.are.equal(5, last("mail")["30"])
    end)

    it("still reads the auctions while a take runs", function()
        run()
        saved = {}
        taking = true
        bus:Emit("OWNED_AUCTIONS_UPDATED")
        run()
        assert.are.equal(1, countOf("auctions"))
    end)

    it("does nothing at the end of a take when no read was skipped", function()
        run()
        saved = {}
        bus:Emit("Flipside.MailTakeEnded")
        assert.are.equal(0, #saved)
    end)
end)