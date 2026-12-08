--[[
calibrate.koplugin  —  Wacom digitizer calibration for pencil.koplugin

Shows 5 crosshair targets one after another (no document needed, no auto-zoom).
Each tap is captured as a raw coordinate.
After 5 measurements: linear regression → new x_min/x_max/y_min/y_max.
Result saved to:
  • G_reader_settings (pencil_annotation_settings)
  • /mnt/us/pencil_calib.txt

Menu: KOReader → More Tools → Digitizer Calibration
(visible both in the file browser and in document reading mode)
--]]

local Device = require("device")
local Input  = Device.input
local Screen = Device.screen
local Blitbuffer     = require("ffi/blitbuffer")
local Geom           = require("ui/geometry")
local InfoMessage    = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local UIManager      = require("ui/uimanager")
local logger = require("logger")
local _ = require("gettext")

if not Device:isTouchDevice() then
    return { disabled = true }
end

-- ── Linear regression  y = m*x + b ───────────────────────────────────────────

local function linreg(xs, ys)
    local n = #xs
    local sx, sy, sxx, sxy = 0, 0, 0, 0
    for i = 1, n do
        sx  = sx  + xs[i]
        sy  = sy  + ys[i]
        sxx = sxx + xs[i] * xs[i]
        sxy = sxy + xs[i] * ys[i]
    end
    local denom = n * sxx - sx * sx
    if math.abs(denom) < 1 then return 1, 0 end  -- degenerate fallback
    local m = (n * sxy - sx * sy) / denom
    local b = (sy - m * sx) / n
    return m, b
end

-- ── 5 calibration points (portrait aspect ratio, 10% from the edge) ──────────

local TARGETS = {
    { rx = 0.50, ry = 0.50, name = "Center      (1/5)" },
    { rx = 0.10, ry = 0.10, name = "Top left    (2/5)" },
    { rx = 0.90, ry = 0.10, name = "Top right   (3/5)" },
    { rx = 0.10, ry = 0.90, name = "Bottom left (4/5)" },
    { rx = 0.90, ry = 0.90, name = "Bottom right(5/5)" },
}

-- ── Full-screen crosshair widget ──────────────────────────────────────────────

local CrosshairWidget = InputContainer:extend{
    target_rx = 0.5,
    target_ry = 0.5,
    on_tap    = nil,       -- callback(raw_abs_x, raw_abs_y)
    _captured = false,
}

function CrosshairWidget:init()
    self.dimen = Geom:new{
        x = 0, y = 0,
        w = Screen:getWidth(),
        h = Screen:getHeight(),
    }
end

function CrosshairWidget:paintTo(bb, x, y)
    local W  = self.dimen.w
    local H  = self.dimen.h
    local tx = math.floor(self.target_rx * W)
    local ty = math.floor(self.target_ry * H)

    -- White background
    bb:paintRect(0, 0, W, H, Blitbuffer.COLOR_WHITE)

    -- Crosshair arms (120 px long, 5 px wide)
    local arm, lw = 120, 5
    bb:paintRect(tx - arm, ty - lw,  arm * 2, lw * 2, Blitbuffer.COLOR_BLACK)
    bb:paintRect(tx - lw,  ty - arm, lw * 2, arm * 2, Blitbuffer.COLOR_BLACK)

    -- Outer square (50 px radius, 4 px line width)
    local b, bw = 50, 4
    bb:paintRect(tx - b,      ty - b,       b * 2, bw,    Blitbuffer.COLOR_BLACK)
    bb:paintRect(tx - b,      ty + b - bw,  b * 2, bw,    Blitbuffer.COLOR_BLACK)
    bb:paintRect(tx - b,      ty - b,       bw,    b * 2, Blitbuffer.COLOR_BLACK)
    bb:paintRect(tx + b - bw, ty - b,       bw,    b * 2, Blitbuffer.COLOR_BLACK)

    -- Inner dot (10 px radius, black, white center)
    bb:paintRect(tx - 10, ty - 10, 20, 20, Blitbuffer.COLOR_BLACK)
    bb:paintRect(tx -  5, ty -  5, 10, 10, Blitbuffer.COLOR_WHITE)
end

function CrosshairWidget:onShow()
    -- Capture raw stylus events before the gesture detector sees them
    if Input and Input.registerStylusCallback then
        local w = self
        Input:registerStylusCallback(function(inp, slot)
            return w:onStylusSlot(inp, slot)
        end)
        logger.info("CalibWidget: stylus callback registered")
    else
        logger.warn("CalibWidget: registerStylusCallback not available")
    end
    UIManager:setDirty(self, "full")
end

function CrosshairWidget:onStylusSlot(inp, slot)
    -- Capture the first pen-down event
    if not self._captured and slot.id and slot.id >= 0 then
        self._captured = true
        -- Unregister the callback immediately
        if Input and Input.unregisterStylusCallback then
            Input:unregisterStylusCallback()
        end
        local rx  = slot.x or 0
        local ry  = slot.y or 0
        local cb  = self.on_tap
        -- Close and run the callback deferred (not from inside the event handler)
        UIManager:scheduleIn(0, function()
            UIManager:close(self)
            if cb then cb(rx, ry) end
        end)
    end
    return true  -- dominate: swallow all events
end

-- ── Main plugin ───────────────────────────────────────────────────────────────

local CalibratePlugin = InputContainer:extend{
    name        = "digitizer_calibrate",
    is_doc_only = false,   -- also visible in the file browser
    _results    = nil,
}

function CalibratePlugin:init()
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
end

function CalibratePlugin:addToMainMenu(menu_items)
    menu_items.digitizer_calibrate = {
        text = "Digitizer Calibration",
        sorting_hint = "more_tools",
        callback = function()
            self:run()
        end,
    }
end

-- Entry point

function CalibratePlugin:run()
    self._results = {}
    UIManager:show(InfoMessage:new{
        text = "Digitizer Calibration\n\n"
            .. "Hold the Kindle in portrait orientation.\n\n"
            .. "5 crosshair targets appear one after another.\n"
            .. "Tap each center point exactly once.\n"
            .. "After each tap the raw coordinates are\n"
            .. "shown briefly on the screen.\n\n"
            .. "[OK to start]",
        dismiss_callback = function()
            self:step(1)
        end,
    })
end

-- Show a single step

function CalibratePlugin:step(idx)
    if idx > #TARGETS then
        self:finish()
        return
    end

    local tgt    = TARGETS[idx]
    local W      = Screen:getWidth()
    local H      = Screen:getHeight()
    local plugin = self

    UIManager:show(CrosshairWidget:new{
        target_rx = tgt.rx,
        target_ry = tgt.ry,
        on_tap = function(raw_x, raw_y)
            -- Save the measurement
            table.insert(plugin._results, {
                name = tgt.name,
                sx   = math.floor(tgt.rx * W),
                sy   = math.floor(tgt.ry * H),
                rx   = raw_x,
                ry   = raw_y,
            })
            logger.info("Calibrate step", idx, ": sx,sy =",
                math.floor(tgt.rx*W), math.floor(tgt.ry*H),
                "raw abs_x,abs_y =", raw_x, raw_y)

            -- Confirmation with raw values (no timeout → user taps OK)
            local next_hint = idx < #TARGETS
                and ("\n\n[OK → point " .. (idx+1) .. "/5]")
                or  "\n\n[OK → result]"
            UIManager:show(InfoMessage:new{
                text = "✓  " .. tgt.name
                    .. "\n\nabs_x = " .. raw_x
                    .. "\nabs_y = " .. raw_y
                    .. next_hint,
                dismiss_callback = function()
                    plugin:step(idx + 1)
                end,
            })
        end,
    })
end

-- Compute and save the calibration

function CalibratePlugin:finish()
    local R = self._results
    if #R < 5 then
        UIManager:show(InfoMessage:new{
            text = "Calibration incomplete — please start over.",
        })
        return
    end

    local W = Screen:getWidth()
    local H = Screen:getHeight()

    -- Axis mapping: slot.x → screen_x (horizontal), slot.y → screen_y (vertical)
    -- rx = slot.x value, ry = slot.y value

    local slot_x_vals, scr_x_vals = {}, {}
    local slot_y_vals, scr_y_vals = {}, {}
    for _, r in ipairs(R) do
        table.insert(slot_x_vals, r.rx)
        table.insert(scr_x_vals,  r.sx)
        table.insert(slot_y_vals, r.ry)
        table.insert(scr_y_vals,  r.sy)
    end

    -- Regression: screen_x = m_x * slot_x + b_x
    local m_x, b_x = linreg(slot_x_vals, scr_x_vals)
    -- Extrapolation: screen_x=0 → slot_x = x_min, screen_x=W → slot_x = x_max
    local x_min = math.floor(-b_x / m_x)
    local x_max = math.floor((W - b_x) / m_x)

    -- Regression: screen_y = m_y * slot_y + b_y
    local m_y, b_y = linreg(slot_y_vals, scr_y_vals)
    -- Extrapolation: screen_y=0 → slot_y = y_min, screen_y=H → slot_y = y_max
    local y_min = math.floor(-b_y / m_y)
    local y_max = math.floor((H - b_y) / m_y)

    -- Save to G_reader_settings (pencil.koplugin reads them on next start)
    local s = G_reader_settings:readSetting("pencil_annotation_settings") or {}
    s.digitizer_x_min = x_min
    s.digitizer_x_max = x_max
    s.digitizer_y_min = y_min
    s.digitizer_y_max = y_max
    G_reader_settings:saveSetting("pencil_annotation_settings", s)
    G_reader_settings:flush()

    -- Write the result file (readable via USB/MTP)
    local path = "/mnt/us/pencil_calib.txt"
    local f = io.open(path, "w")
    if f then
        f:write("=== Digitizer Calibration ===\n")
        f:write(os.date("%Y-%m-%d %H:%M:%S") .. "\n")
        f:write(string.format("Screen: %d x %d px\n\n", W, H))
        f:write("Measurements:\n")
        for _, r in ipairs(R) do
            f:write(string.format(
                "  %-22s  target=(%4d,%4d)  abs_x=%6d  abs_y=%6d\n",
                r.name, r.sx, r.sy, r.rx, r.ry
            ))
        end
        f:write(string.format(
            "\nResult (in pencil_annotation_settings):\n"
            .. "  digitizer_x_min = %d\n"
            .. "  digitizer_x_max = %d\n"
            .. "  digitizer_y_min = %d\n"
            .. "  digitizer_y_max = %d\n",
            x_min, x_max, y_min, y_max
        ))
        f:close()
        logger.info("Calibrate: results written to", path)
    end

    -- Summary on screen
    -- Restore the pencil plugin callback (it was overwritten by the calibration)
    local pencil = self.ui and self.ui.pencil_annotation
    if pencil and pencil.isEnabled and pencil:isEnabled() then
        pencil.stylus_callback_registered = false  -- reset the flag
        if pencil.setupStylusCallback then
            pencil:setupStylusCallback()
        end
        logger.info("Calibrate: pencil stylus callback restored")
    end

    UIManager:show(InfoMessage:new{
        text = string.format(
            "✓ Calibration saved!\n\n"
            .. "x_min = %d   x_max = %d\n"
            .. "y_min = %d   y_max = %d\n\n"
            .. "File: /mnt/us/pencil_calib.txt\n\n"
            .. "Pen is ready to use immediately\n"
            .. "(no restart needed).",
            x_min, x_max, y_min, y_max
        ),
    })
end

return CalibratePlugin
