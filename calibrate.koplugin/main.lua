--[[
calibrate.koplugin  —  Wacom-Digitizer-Kalibrierung für pencil.koplugin

Zeigt 5 Fadenkreuze nacheinander (kein Dokument nötig, kein Auto-Zoom).
Jeder Tipper wird als Roh-Koordinate erfasst.
Nach 5 Messungen: lineare Regression → neue x_min/x_max/y_min/y_max.
Ergebnis gespeichert in:
  • G_reader_settings (pencil_annotation_settings)
  • /mnt/us/pencil_calib.txt

Menü: KOReader → Mehr Tools → Digitizer-Kalibrierung
(sichtbar sowohl im Datei-Browser als auch im Dokument-Lesemodus)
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

-- ── Lineare Regression  y = m*x + b ──────────────────────────────────────────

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

-- ── 5 Kalibrierpunkte (Portrait-Verhältnis, Abstand 10% vom Rand) ────────────

local TARGETS = {
    { rx = 0.50, ry = 0.50, name = "Mitte       (1/5)" },
    { rx = 0.10, ry = 0.10, name = "Oben-Links  (2/5)" },
    { rx = 0.90, ry = 0.10, name = "Oben-Rechts (3/5)" },
    { rx = 0.10, ry = 0.90, name = "Unten-Links (4/5)" },
    { rx = 0.90, ry = 0.90, name = "Unten-Rechts(5/5)" },
}

-- ── Vollbild-Fadenkreuz-Widget ────────────────────────────────────────────────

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

    -- Weißer Hintergrund
    bb:paintRect(0, 0, W, H, Blitbuffer.COLOR_WHITE)

    -- Fadenkreuz-Arme (120 px Länge, 5 px breit)
    local arm, lw = 120, 5
    bb:paintRect(tx - arm, ty - lw,  arm * 2, lw * 2, Blitbuffer.COLOR_BLACK)
    bb:paintRect(tx - lw,  ty - arm, lw * 2, arm * 2, Blitbuffer.COLOR_BLACK)

    -- Äußeres Quadrat (50 px Radius, 4 px Linienstärke)
    local b, bw = 50, 4
    bb:paintRect(tx - b,      ty - b,       b * 2, bw,    Blitbuffer.COLOR_BLACK)
    bb:paintRect(tx - b,      ty + b - bw,  b * 2, bw,    Blitbuffer.COLOR_BLACK)
    bb:paintRect(tx - b,      ty - b,       bw,    b * 2, Blitbuffer.COLOR_BLACK)
    bb:paintRect(tx + b - bw, ty - b,       bw,    b * 2, Blitbuffer.COLOR_BLACK)

    -- Innerer Punkt (10 px Radius, schwarz, Mitte weiß)
    bb:paintRect(tx - 10, ty - 10, 20, 20, Blitbuffer.COLOR_BLACK)
    bb:paintRect(tx -  5, ty -  5, 10, 10, Blitbuffer.COLOR_WHITE)
end

function CrosshairWidget:onShow()
    -- Roh-Stylus-Events abfangen, bevor Gesture-Detektor greift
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
    -- Ersten Pen-Down-Event erfassen
    if not self._captured and slot.id and slot.id >= 0 then
        self._captured = true
        -- Callback sofort deregistrieren
        if Input and Input.unregisterStylusCallback then
            Input:unregisterStylusCallback()
        end
        local rx  = slot.x or 0
        local ry  = slot.y or 0
        local cb  = self.on_tap
        -- Schließen und Callback versetzt ausführen (nicht aus Event-Handler heraus)
        UIManager:scheduleIn(0, function()
            UIManager:close(self)
            if cb then cb(rx, ry) end
        end)
    end
    return true  -- dominiert: alle Events schlucken
end

-- ── Haupt-Plugin ──────────────────────────────────────────────────────────────

local CalibratePlugin = InputContainer:extend{
    name        = "digitizer_calibrate",
    is_doc_only = false,   -- auch im Datei-Browser sichtbar
    _results    = nil,
}

function CalibratePlugin:init()
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
end

function CalibratePlugin:addToMainMenu(menu_items)
    menu_items.digitizer_calibrate = {
        text = "Digitizer-Kalibrierung",
        sorting_hint = "more_tools",
        callback = function()
            self:run()
        end,
    }
end

-- Einstiegspunkt

function CalibratePlugin:run()
    self._results = {}
    UIManager:show(InfoMessage:new{
        text = "Digitizer-Kalibrierung\n\n"
            .. "Kindle HOCHKANT (Portrait) halten.\n\n"
            .. "Es erscheinen 5 Fadenkreuze nacheinander.\n"
            .. "Jeden Mittelpunkt einmal genau antippen.\n"
            .. "Nach dem Tippen werden die Roh-Koordinaten\n"
            .. "kurz auf dem Bildschirm angezeigt.\n\n"
            .. "[OK zum Starten]",
        dismiss_callback = function()
            self:step(1)
        end,
    })
end

-- Einzelnen Schritt anzeigen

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
            -- Messung speichern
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

            -- Bestätigung mit Roh-Werten (kein Timeout → User tippt OK)
            local next_hint = idx < #TARGETS
                and ("\n\n[OK → Punkt " .. (idx+1) .. "/5]")
                or  "\n\n[OK → Ergebnis]"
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

-- Kalibrierung berechnen und speichern

function CalibratePlugin:finish()
    local R = self._results
    if #R < 5 then
        UIManager:show(InfoMessage:new{
            text = "Kalibrierung unvollständig — bitte neu starten.",
        })
        return
    end

    local W = Screen:getWidth()
    local H = Screen:getHeight()

    -- Achsen-Mapping: slot.x → screen_x (horizontal), slot.y → screen_y (vertikal)
    -- rx = slot.x-Wert, ry = slot.y-Wert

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

    -- In G_reader_settings speichern (pencil.koplugin liest sie beim nächsten Start)
    local s = G_reader_settings:readSetting("pencil_annotation_settings") or {}
    s.digitizer_x_min = x_min
    s.digitizer_x_max = x_max
    s.digitizer_y_min = y_min
    s.digitizer_y_max = y_max
    G_reader_settings:saveSetting("pencil_annotation_settings", s)
    G_reader_settings:flush()

    -- Ergebnis-Datei schreiben (lesbar per USB/MTP)
    local path = "/mnt/us/pencil_calib.txt"
    local f = io.open(path, "w")
    if f then
        f:write("=== Digitizer-Kalibrierung ===\n")
        f:write(os.date("%Y-%m-%d %H:%M:%S") .. "\n")
        f:write(string.format("Screen: %d x %d px\n\n", W, H))
        f:write("Messungen:\n")
        for _, r in ipairs(R) do
            f:write(string.format(
                "  %-22s  Ziel=(%4d,%4d)  abs_x=%6d  abs_y=%6d\n",
                r.name, r.sx, r.sy, r.rx, r.ry
            ))
        end
        f:write(string.format(
            "\nErgebnis (in pencil_annotation_settings):\n"
            .. "  digitizer_x_min = %d\n"
            .. "  digitizer_x_max = %d\n"
            .. "  digitizer_y_min = %d\n"
            .. "  digitizer_y_max = %d\n",
            x_min, x_max, y_min, y_max
        ))
        f:close()
        logger.info("Calibrate: results written to", path)
    end

    -- Zusammenfassung am Bildschirm
    -- Pencil-Plugin-Callback wiederherstellen (wurde durch Kalibrierung überschrieben)
    local pencil = self.ui and self.ui.pencil_annotation
    if pencil and pencil.isEnabled and pencil:isEnabled() then
        pencil.stylus_callback_registered = false  -- Flag zurücksetzen
        if pencil.setupStylusCallback then
            pencil:setupStylusCallback()
        end
        logger.info("Calibrate: pencil stylus callback restored")
    end

    UIManager:show(InfoMessage:new{
        text = string.format(
            "✓ Kalibrierung gespeichert!\n\n"
            .. "x_min = %d   x_max = %d\n"
            .. "y_min = %d   y_max = %d\n\n"
            .. "Datei: /mnt/us/pencil_calib.txt\n\n"
            .. "Stift sofort einsatzbereit\n"
            .. "(kein Neustart nötig).",
            x_min, x_max, y_min, y_max
        ),
    })
end

return CalibratePlugin
