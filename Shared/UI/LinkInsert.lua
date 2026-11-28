local _, ns = ...

-- Shift-click on an item link puts the link in a Flipside edit box while it has focus. One client hook serves all
-- boxes. WoW: Forever calls ChatFrameUtil.InsertLink; ChatEdit_InsertLink is the call of TBC and of old callers.
local LinkInsert = {}
ns.LinkInsert = LinkInsert

local boxes = {}
local installed = false

local function onLink(text)
    if type(text) ~= "string" then
        return
    end
    for _, box in ipairs(boxes) do
        if box.HasFocus and box:HasFocus() and box.Insert then
            box:Insert(text)
            return
        end
    end
end

local function install()
    if installed or not _G.hooksecurefunc then
        return
    end
    installed = true
    local frameUtil = _G.ChatFrameUtil
    if type(frameUtil) == "table" and type(frameUtil.InsertLink) == "function" then
        _G.hooksecurefunc(frameUtil, "InsertLink", onLink)
    end
    if type(_G.ChatEdit_InsertLink) == "function" then
        _G.hooksecurefunc("ChatEdit_InsertLink", onLink)
    end
end

-- Let an edit box take item links while it has focus.
function LinkInsert.Attach(box)
    boxes[#boxes + 1] = box
    install()
end

-- For tests: forget the boxes and the hook state.
function LinkInsert.Reset()
    boxes, installed = {}, false
end

-- The function that the client hook calls. Tests call it directly.
LinkInsert.OnLink = onLink
