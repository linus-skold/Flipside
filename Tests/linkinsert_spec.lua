local manifest = require("Tests.manifest")

describe("LinkInsert", function()
    local ns, saved, hooks

    local function box(focused)
        return {
            inserted = {},
            HasFocus = function()
                return focused
            end,
            Insert = function(self, text)
                table.insert(self.inserted, text)
            end,
        }
    end

    before_each(function()
        saved = { _G.hooksecurefunc, _G.ChatFrameUtil, _G.ChatEdit_InsertLink }
        hooks = {}
        _G.hooksecurefunc = function(target, name, fn)
            -- A global function: (name, fn). A table function: (table, name, fn).
            table.insert(hooks, { target = type(target) == "table" and name or target, fn = fn or name })
        end
        _G.ChatFrameUtil = { InsertLink = function() end }
        _G.ChatEdit_InsertLink = function() end
        ns = {}
        assert(loadfile(manifest.path("LinkInsert")))("Flipside", ns)
    end)

    after_each(function()
        _G.hooksecurefunc, _G.ChatFrameUtil, _G.ChatEdit_InsertLink = saved[1], saved[2], saved[3]
    end)

    it("installs one hook for each client call, not one for each box", function()
        ns.LinkInsert.Attach(box(false))
        ns.LinkInsert.Attach(box(false))
        assert.are.equal(2, #hooks)
        assert.are.equal("InsertLink", hooks[1].target)
        assert.are.equal("ChatEdit_InsertLink", hooks[2].target)
    end)

    it("puts a link in the box that has the focus", function()
        local first, second = box(false), box(true)
        ns.LinkInsert.Attach(first)
        ns.LinkInsert.Attach(second)
        hooks[1].fn("|Hitem:2589|h[Linen]|h")
        assert.are.same({}, first.inserted)
        assert.are.same({ "|Hitem:2589|h[Linen]|h" }, second.inserted)
    end)

    it("does nothing when no box has the focus, or the text is not a string", function()
        local one = box(false)
        ns.LinkInsert.Attach(one)
        hooks[1].fn("text")
        hooks[1].fn(nil)
        assert.are.same({}, one.inserted)
    end)

    it("installs no hook when the client has no hooksecurefunc", function()
        _G.hooksecurefunc = nil
        ns.LinkInsert.Reset()
        ns.LinkInsert.Attach(box(false))
        assert.are.equal(0, #hooks)
    end)
end)
