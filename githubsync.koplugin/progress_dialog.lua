--[[--
Reusable e-ink modal progress bar dialog for KOReader.

Builds a crisp monochrome modal box with a title, short status line, and
horizontal ProgressWidget bar when KOReader's UI widgets are available, and
falls back gracefully to InfoMessage otherwise.
]]

local Compat = require("compat")

local ProgressDialog = {}
ProgressDialog.__index = ProgressDialog

local function clamp_fraction(value)
    local n = tonumber(value)
    if not n or n ~= n then
        return 0
    end
    if n < 0 then
        return 0
    elseif n > 1 then
        return 1
    end
    return n
end

ProgressDialog.clamp = clamp_fraction

local function load_native_widgets()
    local Device = Compat.try_require("device")
    local CenterContainer = Compat.try_require("ui/widget/container/centercontainer")
    local FrameContainer = Compat.try_require("ui/widget/container/framecontainer")
    local VerticalGroup = Compat.try_require("ui/widget/verticalgroup")
    local VerticalSpan = Compat.try_require("ui/widget/verticalspan")
    local TextWidget = Compat.try_require("ui/widget/textwidget")
    local ProgressWidget = Compat.try_require("ui/widget/progresswidget")
    local Size = Compat.try_require("ui/size")
    local Geom = Compat.try_require("ui/geometry")
    local Font = Compat.try_require("ui/font")
    local Blitbuffer = Compat.try_require("ffi/blitbuffer")

    if not (Device and Device.screen and CenterContainer and FrameContainer
        and VerticalGroup and VerticalSpan and TextWidget and ProgressWidget
        and Size and Geom and Font and Blitbuffer) then
        return nil
    end

    return {
        Device = Device,
        CenterContainer = CenterContainer,
        FrameContainer = FrameContainer,
        VerticalGroup = VerticalGroup,
        VerticalSpan = VerticalSpan,
        TextWidget = TextWidget,
        ProgressWidget = ProgressWidget,
        Size = Size,
        Geom = Geom,
        Font = Font,
        Blitbuffer = Blitbuffer,
    }
end

local function format_fallback_text(title, text)
    local has_title = type(title) == "string" and title ~= ""
    local has_text = type(text) == "string" and text ~= ""
    if has_title and has_text then
        return title .. "\n" .. text
    elseif has_text then
        return text
    elseif has_title then
        return title
    end
    return ""
end

function ProgressDialog:new(opts)
    opts = opts or {}
    local obj = {
        title = opts.title or "",
        text = opts.text or "",
        fraction = clamp_fraction(opts.fraction or 0),
        _ui = opts.ui_manager,
        _dialog = nil,
        _group = nil,
        _status = nil,
        _progress = nil,
        is_fallback = false, -- pragma: allowlist secret
    }
    return setmetatable(obj, self)
end

function ProgressDialog:_get_ui()
    if self._ui then
        return self._ui
    end
    return Compat.try_require("ui/uimanager")
end

function ProgressDialog:_repaint(ui)
    if ui and ui.forceRePaint then
        pcall(ui.forceRePaint, ui)
    end
end

function ProgressDialog:_build_native(w)
    local screen = w.Device.screen
    local screen_w = (screen.getWidth and screen:getWidth()) or 600
    local screen_h = (screen.getHeight and screen:getHeight()) or 800
    local scale = function(n)
        if screen.scaleBySize then
            return screen:scaleBySize(n)
        end
        return n
    end

    local padding = (w.Size.padding and (w.Size.padding.large or w.Size.padding.default)) or scale(15)
    local span_small = (w.Size.span and w.Size.span.vertical_default) or scale(10)
    local span_large = (w.Size.span and w.Size.span.vertical_large) or scale(15)
    local border_window = (w.Size.border and w.Size.border.window) or 2
    local border_thin = (w.Size.border and w.Size.border.thin) or 1
    local radius_window = (w.Size.radius and w.Size.radius.window) or scale(8)
    local radius_bar = (w.Size.radius and w.Size.radius.default) or scale(2)

    local box_width = math.floor(math.min(screen_w, screen_h) * 0.78)
    if box_width < scale(240) then
        box_width = math.floor(screen_w * 0.85)
    end
    local inner_width = math.max(box_width - padding * 2, scale(160))
    local bar_height = scale(16)

    local title_face = w.Font:getFace("tfont", 20) or w.Font:getFace("infofont")
    local status_face = w.Font:getFace("smallinfofont") or w.Font:getFace("infofont")

    local status_widget = w.TextWidget:new{
        text = self.text,
        face = status_face,
        max_width = inner_width,
    }
    local progress_widget = w.ProgressWidget:new{
        width = inner_width,
        height = bar_height,
        percentage = self.fraction,
        margin_h = 0,
        margin_v = 0,
        radius = radius_bar,
        bordersize = border_thin,
        bordercolor = w.Blitbuffer.COLOR_BLACK,
        bgcolor = w.Blitbuffer.COLOR_WHITE,
        fillcolor = w.Blitbuffer.COLOR_BLACK,
    }

    local group_items = { align = "center" }
    if self.title ~= "" then
        group_items[#group_items + 1] = w.TextWidget:new{
            text = self.title,
            face = title_face,
            max_width = inner_width,
        }
        group_items[#group_items + 1] = w.VerticalSpan:new{ width = span_small }
    end
    group_items[#group_items + 1] = status_widget
    group_items[#group_items + 1] = w.VerticalSpan:new{ width = span_large }
    group_items[#group_items + 1] = progress_widget

    local group = w.VerticalGroup:new(group_items)
    local frame = w.FrameContainer:new{
        background = w.Blitbuffer.COLOR_WHITE,
        bordersize = border_window,
        radius = radius_window,
        padding = padding,
        margin = 0,
        group,
    }
    local dialog = w.CenterContainer:new{
        dimen = w.Geom:new{ w = screen_w, h = screen_h },
        frame,
    }
    dialog.show_parent = dialog
    progress_widget.show_parent = dialog

    self._dialog = dialog
    self._group = group
    self._status = status_widget
    self._progress = progress_widget
    self.is_fallback = false -- pragma: allowlist secret
    return dialog
end

function ProgressDialog:_show_fallback(ui)
    local InfoMessage = Compat.try_require("ui/widget/infomessage")
    if not InfoMessage or not ui then
        return nil
    end
    if self._dialog and ui.close then
        pcall(ui.close, ui, self._dialog)
        self._dialog = nil
    end
    local widget = InfoMessage:new{
        text = format_fallback_text(self.title, self.text),
    }
    self._dialog = widget
    self._group = nil
    self._status = nil
    self._progress = nil
    self.is_fallback = true
    if ui.show then
        pcall(ui.show, ui, widget)
    end
    self:_repaint(ui)
    return widget
end

function ProgressDialog:show()
    local ui = self:_get_ui()
    if not ui then
        return self
    end
    if self._dialog then
        return self
    end
    local widgets = load_native_widgets()
    if widgets then
        local ok, dialog = pcall(self._build_native, self, widgets)
        if ok and dialog then
            if ui.show then
                pcall(ui.show, ui, dialog)
            end
            self:_repaint(ui)
            return self
        end
    end
    self:_show_fallback(ui)
    return self
end

function ProgressDialog:update(fraction, text)
    if fraction ~= nil then
        self.fraction = clamp_fraction(fraction)
    end
    if text ~= nil then
        self.text = tostring(text)
    end
    local ui = self:_get_ui()
    if not ui then
        return self
    end
    if not self._dialog then
        return self:show()
    end
    if self.is_fallback then
        self:_show_fallback(ui)
        return self
    end
    if self._progress and self._progress.setPercentage then
        pcall(self._progress.setPercentage, self._progress, self.fraction)
    end
    if text ~= nil and self._status and self._status.setText then
        pcall(self._status.setText, self._status, self.text)
    end
    if self._group and self._group.resetLayout then
        pcall(self._group.resetLayout, self._group)
    end
    if ui.setDirty then
        pcall(ui.setDirty, ui, self._dialog, "ui")
    end
    self:_repaint(ui)
    return self
end

function ProgressDialog:close()
    local ui = self:_get_ui()
    if self._dialog then
        local dialog = self._dialog
        self._dialog = nil
        self._group = nil
        self._status = nil
        self._progress = nil
        if ui and ui.close then
            pcall(ui.close, ui, dialog)
        end
        self:_repaint(ui)
    end
    return self
end

return ProgressDialog
