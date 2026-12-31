--- The reading streak on a page of its own: one large number and the last seven days. A tap closes it.
local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local Widget = require("ui/widget/widget")
local _ = require("gettext")
local T = require("ffi/util").template
local Screen = Device.screen

-- Filled: read. Outline: not read. Outline with a point: today, until something is read.
local Dot = Widget:extend{ size = nil, state = nil }

function Dot:getSize()
    return Geom:new{ w = self.size, h = self.size }
end

function Dot:paintTo(bb, x, y)
    local r = math.floor(self.size / 2)
    if self.state == "read" then
        bb:paintCircle(x + r, y + r, r, Blitbuffer.COLOR_BLACK)
    else
        bb:paintCircle(x + r, y + r, r, Blitbuffer.COLOR_BLACK, math.max(2, Screen:scaleBySize(1.5)))
        if self.state == "open" then
            bb:paintCircle(x + r, y + r, math.floor(r / 3), Blitbuffer.COLOR_BLACK)
        end
    end
end

local StreakView = InputContainer:extend{
    stats = nil, -- from Streak.summarize
    note = nil, -- what is missing, if anything
    modal = true,
    covers_fullscreen = true,
}

local function days(n)
    return n == 1 and _("1 day") or T(_("%1 days"), n)
end

local function hours(minutes)
    local h, min = math.floor(minutes / 60), minutes % 60
    if h == 0 then return T(_("%1 min"), min) end
    return min == 0 and T(_("%1 h"), h) or T(_("%1 h %2 min"), h, min)
end

function StreakView:init()
    local size = Screen:getSize()
    self.dimen = Geom:new{ x = 0, y = 0, w = size.w, h = size.h }
    if Device:isTouchDevice() then
        self.ges_events.TapClose = { GestureRange:new{ ges = "tap", range = self.dimen } }
        self.ges_events.SwipeClose = { GestureRange:new{ ges = "swipe", range = self.dimen } }
    end
    if Device:hasKeys() then
        self.key_events.AnyKeyPressed = { { Device.input.group.Any } }
    end

    local s = self.stats
    local width = math.floor(math.min(size.w, size.h) * 0.8)
    local function text(value, face, color)
        return TextWidget:new{ text = value, face = face, fgcolor = color, max_width = width }
    end
    local function gap(n)
        return VerticalSpan:new{ width = Screen:scaleBySize(n) }
    end
    local gray = Blitbuffer.COLOR_DARK_GRAY
    local body, small = Font:getFace("cfont", 22), Font:getFace("cfont", 18)

    local initials = { _("S"), _("M"), _("T"), _("W"), _("T"), _("F"), _("S") }
    local week = HorizontalGroup:new{ align = "top" }
    for i, entry in ipairs(s.week) do
        local y, m, d = entry.day:match("^(%d+)-(%d+)-(%d+)$")
        local weekday = os.date("*t", os.time{ year = y, month = m, day = d, hour = 12 }).wday
        if i > 1 then table.insert(week, HorizontalSpan:new{ width = Screen:scaleBySize(16) }) end
        table.insert(week, VerticalGroup:new{
            align = "center",
            Dot:new{ size = Screen:scaleBySize(26), state = entry.read and "read" or i == 7 and "open" or nil },
            gap(4),
            text(initials[weekday], small, gray),
        })
    end

    local function row(label, value)
        local left, right = text(label, body), text(value, body)
        local space = math.max(0, width - left:getSize().w - right:getSize().w)
        return HorizontalGroup:new{ left, HorizontalSpan:new{ width = space }, right }
    end

    local next_step = s.today and _("You have read today.")
        or s.streak > 0 and T(_("Read today to make it %1."), s.streak + 1)
        or _("Read today to start.")
    local content = VerticalGroup:new{
        align = "center",
        text(tostring(s.streak), Font:getFace("tfont", 110)),
        text(s.streak == 1 and _("day in a row") or _("days in a row"), body),
        gap(28),
        week,
        gap(16),
        text(next_step, body),
        gap(44),
        row(_("Longest streak"), days(s.longest)),
        gap(12),
        row(_("Read this month"), days(s.month)),
        gap(12),
        row(_("Last seven days"), hours(s.minutes)),
    }
    if self.note then
        table.insert(content, gap(32))
        table.insert(content, TextBoxWidget:new{
            text = self.note, face = small, width = width, alignment = "center", fgcolor = gray,
        })
    end
    self[1] = FrameContainer:new{
        background = Blitbuffer.COLOR_WHITE,
        bordersize = 0,
        padding = 0,
        CenterContainer:new{ dimen = self.dimen:copy(), content },
    }
end

function StreakView:onShow()
    UIManager:setDirty(self, function() return "flashui", self.dimen end)
    return true
end

function StreakView:onCloseWidget()
    UIManager:setDirty(nil, function() return "flashui", self.dimen end)
end

function StreakView:onTapClose()
    UIManager:close(self)
    return true
end
StreakView.onSwipeClose = StreakView.onTapClose
StreakView.onAnyKeyPressed = StreakView.onTapClose

return StreakView
