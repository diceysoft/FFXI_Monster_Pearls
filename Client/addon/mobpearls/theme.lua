--[[
* Monster Pearls - Driftwood Theme Module
* ========================================
*
* What it does:
*   - Provides a consistent "Driftwood" color theme for ImGui windows used by
*     the MobPearls addon. Colors match the launcher's driftwood aesthetic with
*     dark blues, muted accents, and wood-toned highlights.
*
*   - Exposes ImGui style colors and variables to make customizing windows easy:
*     use M.push() before drawing your window and M.pop() after to isolate style
*     changes to your UI only (doesn't affect other addons' windows).
*
*   - Reads `config\driftwood-theme.ini` from the install directory every 2
*     seconds for theme customization. The file uses simple key=value pairs:
*     "bg=#081220", "accent=#45c6b8", etc. A "theme=Driftwood" line sets a
*     custom display name; leave it empty or missing for the default.
*
*   - Also wraps ImGui text functions (TextWrapped, SetTooltip, BulletText,
*     LabelText) to prevent ANSI/control code injection via user input. The
*     wrapped versions are used by MobPearls automatically once this module loads.
*
* Colors:
*   - bgDeep/#050b13  - Darkest background (title bars, drop shadows)
*   - bg/#081220       - Main background (windows, panels)
*   - accent/#45c6b8   - Primary accent (buttons, headers, active elements)
*   - text/#dce8f2     - Main text color
*   - textDim/#8fa5b8  - Dimmed text (labels, inactive content)
*   - wood/#c9a87c     - Wood accent highlights
--]]

local imgui = require('imgui');

local M = {};


local PRINTF_DOOR = '__PrintfDoor';

-- Wraps a string literal to escape percent signs, preventing printf-style format strings.
-- Returns the original text if it contains no '%' characters.
local function literal(text)
    if (type(text) ~= 'string' or text:find('%', 1, true) == nil) then
        return text;
    end

    return (text:gsub('%%', '%%%%'));
end

M.literal = literal;

if (rawget(imgui, PRINTF_DOOR) == nil) then
    local native = {
        TextWrapped = imgui.TextWrapped,
        BulletText  = imgui.BulletText,
        SetTooltip  = imgui.SetTooltip,
        LabelText   = imgui.LabelText,
    };

    if (native.TextWrapped ~= nil) then
        imgui.TextWrapped = function (text) return native.TextWrapped(literal(text)); end;
    end

    if (native.BulletText ~= nil) then
        imgui.BulletText = function (text) return native.BulletText(literal(text)); end;
    end

    if (native.SetTooltip ~= nil) then
        imgui.SetTooltip = function (text) return native.SetTooltip(literal(text)); end;
    end

    if (native.LabelText ~= nil) then
        imgui.LabelText = function (label, text) return native.LabelText(label, literal(text)); end;
    end

    rawset(imgui, PRINTF_DOOR, true);
end


local DEFAULTS = {
    bgDeep       = '#050b13',
    bg           = '#081220',
    surface      = '#0d1a2bb8',
    text         = '#dce8f2',
    textDim      = '#8fa5b8',
    textFaint    = '#5b7186',
    accent       = '#45c6b8',
    accentStrong = '#6fe3d5',
    accentDeep   = '#2b9d92',
    accentInk    = '#04211d',
    wood         = '#c9a87c',
    woodDim      = '#8a7357',
    line         = '#97b2c924',
    lineStrong   = '#97b2c947',
    ok           = '#4ade80',
    warn         = '#fbbf24',
    err          = '#f87171',
    info         = '#7dd3fc',
};


-- Parses a hex color string (#RRGGBB or #RRGGBBAA) into an {r,g,b,a} table.
local function parseHex(value)
    if (type(value) ~= 'string') then
        return nil;
    end

    local hex = value:match('^#(%x%x%x%x%x%x%x?%x?)$');

    if (hex == nil or (#hex ~= 6 and #hex ~= 8)) then
        return nil;
    end

    local r = tonumber(hex:sub(1, 2), 16) / 255;
    local g = tonumber(hex:sub(3, 4), 16) / 255;
    local b = tonumber(hex:sub(5, 6), 16) / 255;
    local a = 1.0;

    if (#hex == 8) then
        a = tonumber(hex:sub(7, 8), 16) / 255;
    end

    return { r, g, b, a };
end

-- Linear blend of two colors' rgb, opaque result.
-- Linearly blends two RGB colors, returning an opaque {r,g,b,1.0} result.
local function mix(a, b, t)
    return {
        a[1] + (b[1] - a[1]) * t,
        a[2] + (b[2] - a[2]) * t,
        a[3] + (b[3] - a[3]) * t,
        1.0,
    };
end

-- Returns a new table with the given alpha value set on an opaque RGB color.
local function withAlpha(c, alpha)
    return { c[1], c[2], c[3], alpha };
end

local TRANSPARENT = { 0, 0, 0, 0 };


-- Extracts and returns the first numeric value from a list of arguments, or nil.
local function slot(...)
    for i = 1, select('#', ...) do
        local id = _G[select(i, ...)];

        if (type(id) == 'number') then
            return id;
        end
    end

    return nil;
end


-- Filters a table to keep only color tuples (numeric arrays), discarding references.
local function keepResolved(list)
    local kept = {};

    for i = 1, #list do
        if (type(list[i][1]) == 'number') then
            kept[#kept + 1] = list[i];
        end
    end

    return kept;
end


M.colors = {
    ok      = {},   -- confirmations ("Sent.")
    err     = {},   -- refusals and errors
    warn    = {},   -- unsaved / caution
    note    = {},   -- a server sentence that is neither confirmation nor refusal
    blocked = {},   -- greyed because the server will refuse it; dimmer than warn
    info    = {},   -- informational badges
    hint    = {},   -- the upgrade-marker seafoam
    badge   = {},   -- shipped-preset / read-only markers
    inert   = {},   -- rows that are present but not active
    pin     = {},   -- the [pin] marker
    text    = {},
    dim     = {},
};

-- The launcher theme's display name, for anything that wants to say it.
M.name = 'Driftwood';

local styleColors = {};     -- { { ImGuiCol_*, {r,g,b,a} }, ... }
local styleVars   = {};     -- { { ImGuiStyleVar_*, value }, ... }

-- Copies all four color channels from source into destination, replacing the destination.
local function setInPlace(dst, src)
    dst[1], dst[2], dst[3], dst[4] = src[1], src[2], src[3], src[4];
end


-- Rebuilds all ImGui style colors and variables from the given color palette.
-- The palette should be a table with keys like bg, bgDeep, text, accent, etc.
local function rebuild(pal)
    local bg      = pal.bg;
    local bgDeep  = pal.bgDeep;
    local text    = pal.text;
    local accent  = pal.accent;
    local strong  = pal.accentStrong;
    local deep    = pal.accentDeep;
    local wood    = pal.wood;

    styleColors = {
        { ImGuiCol_Text,                    text },
        { ImGuiCol_TextDisabled,            pal.textFaint },
        { ImGuiCol_WindowBg,                withAlpha(bg, 0.94) },
        { ImGuiCol_ChildBg,                 TRANSPARENT },
        { ImGuiCol_PopupBg,                 withAlpha(bgDeep, 0.96) },
        { ImGuiCol_Border,                  pal.lineStrong },
        { ImGuiCol_BorderShadow,            TRANSPARENT },
        { ImGuiCol_FrameBg,                 withAlpha(mix(bg, accent, 0.10), 0.62) },
        { ImGuiCol_FrameBgHovered,          withAlpha(mix(bg, accent, 0.20), 0.70) },
        { ImGuiCol_FrameBgActive,           withAlpha(mix(bg, accent, 0.28), 0.78) },
        { ImGuiCol_TitleBg,                 withAlpha(bgDeep, 0.95) },
        { ImGuiCol_TitleBgActive,           mix(bgDeep, deep, 0.55) },
        { ImGuiCol_TitleBgCollapsed,        withAlpha(bgDeep, 0.80) },
        { ImGuiCol_MenuBarBg,               withAlpha(bgDeep, 0.90) },
        { ImGuiCol_ScrollbarBg,             withAlpha(bgDeep, 0.55) },
        { ImGuiCol_ScrollbarGrab,           mix(bg, text, 0.22) },
        { ImGuiCol_ScrollbarGrabHovered,    mix(bg, text, 0.32) },
        { ImGuiCol_ScrollbarGrabActive,     accent },
        { ImGuiCol_CheckMark,               strong },
        { ImGuiCol_SliderGrab,              accent },
        { ImGuiCol_SliderGrabActive,        strong },
        { ImGuiCol_Button,                  withAlpha(accent, 0.32) },
        { ImGuiCol_ButtonHovered,           withAlpha(accent, 0.55) },
        { ImGuiCol_ButtonActive,            withAlpha(strong, 0.70) },
        { ImGuiCol_Header,                  withAlpha(accent, 0.26) },
        { ImGuiCol_HeaderHovered,           withAlpha(accent, 0.38) },
        { ImGuiCol_HeaderActive,            withAlpha(accent, 0.50) },
        { ImGuiCol_Separator,               pal.lineStrong },
        { ImGuiCol_SeparatorHovered,        withAlpha(accent, 0.60) },
        { ImGuiCol_SeparatorActive,         accent },
        { ImGuiCol_ResizeGrip,              withAlpha(accent, 0.22) },
        { ImGuiCol_ResizeGripHovered,       withAlpha(accent, 0.48) },
        { ImGuiCol_ResizeGripActive,        withAlpha(strong, 0.70) },
        { slot('ImGuiCol_InputTextCursor'), strong },
        { ImGuiCol_TabHovered,              withAlpha(accent, 0.48) },
        { ImGuiCol_Tab,                     withAlpha(mix(bg, accent, 0.14), 0.86) },
        { slot('ImGuiCol_TabSelected', 'ImGuiCol_TabActive'), mix(bg, accent, 0.38) },
        { slot('ImGuiCol_TabSelectedOverline'), strong },
        { slot('ImGuiCol_TabDimmed', 'ImGuiCol_TabUnfocused'), withAlpha(mix(bg, accent, 0.06), 0.80) },
        { slot('ImGuiCol_TabDimmedSelected', 'ImGuiCol_TabUnfocusedActive'), mix(bg, accent, 0.22) },
        { slot('ImGuiCol_TabDimmedSelectedOverline'), withAlpha(strong, 0.50) },
        { ImGuiCol_TableHeaderBg,           mix(bgDeep, accent, 0.16) },
        { ImGuiCol_TableBorderStrong,       pal.lineStrong },
        { ImGuiCol_TableBorderLight,        pal.line },
        { ImGuiCol_TableRowBg,              TRANSPARENT },
        { ImGuiCol_TableRowBgAlt,           withAlpha(text, 0.04) },
        { slot('ImGuiCol_TextLink'),        strong },
        { ImGuiCol_TextSelectedBg,          withAlpha(accent, 0.35) },
        { slot('ImGuiCol_NavCursor', 'ImGuiCol_NavHighlight'), strong },
        { ImGuiCol_NavWindowingHighlight,   strong },
        { ImGuiCol_PlotLines,               accent },
        { ImGuiCol_PlotLinesHovered,        strong },
        { ImGuiCol_PlotHistogram,           wood },
        { ImGuiCol_PlotHistogramHovered,    strong },
        { ImGuiCol_DragDropTarget,          wood },
    };

    -- The launcher's rounded-corner vocabulary, scaled down for game density.
    styleVars = {
        { ImGuiStyleVar_WindowRounding,     8.0 },
        { ImGuiStyleVar_ChildRounding,      6.0 },
        { ImGuiStyleVar_PopupRounding,      6.0 },
        { ImGuiStyleVar_FrameRounding,      4.0 },
        { ImGuiStyleVar_ScrollbarRounding,  8.0 },
        { ImGuiStyleVar_GrabRounding,       4.0 },
        { ImGuiStyleVar_TabRounding,        5.0 },
        { ImGuiStyleVar_WindowBorderSize,   1.0 },
    };

    styleColors = keepResolved(styleColors);
    styleVars   = keepResolved(styleVars);

    setInPlace(M.colors.ok,    pal.ok);
    setInPlace(M.colors.err,   pal.err);
    setInPlace(M.colors.warn,  pal.warn);
    setInPlace(M.colors.note,    pal.info);
    setInPlace(M.colors.blocked, mix(pal.warn, pal.textDim, 0.5));
    setInPlace(M.colors.info,  pal.info);
    setInPlace(M.colors.hint,  strong);
    setInPlace(M.colors.badge, pal.info);
    setInPlace(M.colors.inert, pal.textFaint);
    setInPlace(M.colors.pin,   wood);
    setInPlace(M.colors.text,  text);
    setInPlace(M.colors.dim,   pal.textDim);
end


-- Parses a theme string and applies it to the current palette.
-- If raw is a config file path, reads it first. Otherwise parses as inline colors.
local function applyContent(raw)
    local pal = {};

    for key in pairs(DEFAULTS) do
        pal[key] = parseHex(DEFAULTS[key]);
    end

    if (raw ~= nil) then
        for key, value in raw:gmatch('([%w]+)%s*=%s*(#%x+)') do
            if (DEFAULTS[key] ~= nil) then
                local parsed = parseHex(value);

                if (parsed ~= nil) then
                    pal[key] = parsed;
                end
            end
        end

        local name = raw:match('theme%s*=%s*([^\r\n]+)');

        if (name ~= nil and #name > 0 and #name <= 64) then
            M.name = name:gsub('%s+$', '');
        end
    else
        M.name = 'Driftwood';
    end

    rebuild(pal);
end


local themePath = nil;

local function themeFile()
    if (themePath == nil) then
        local install = AshitaCore:GetInstallPath();

        themePath = string.format('%s\\config\\driftwood-theme.ini', install:gsub('[\\/]+$', ''));
    end

    return themePath;
end

local lastRaw   = nil;      -- file content last applied, nil = defaults
local lastCheck = 0;        -- os.time() of the last disk look

-- Opens and reads the theme config file, returning its contents or nil if not found.
local function readRaw()
    local file = io.open(themeFile(), 'rb');

    if (file == nil) then
        return nil;
    end

    local raw = file:read('*a');
    file:close();

    return raw;
end

-- Checks if 2 seconds have passed since last disk read, then reloads the theme if changed.
local function maybeReload()
    local now = os.time();

    if (now - lastCheck < 2) then
        return;
    end

    lastCheck = now;

    local ok, raw = pcall(readRaw);

    if (not ok or raw == lastRaw) then
        return;
    end

    lastRaw = raw;

    if (not pcall(applyContent, raw)) then
        pcall(applyContent, nil);
    end
end

-- First build happens at require time so push() always has a full list, file
-- or no file.
pcall(applyContent, nil);
maybeReload();


-- Pushes all Driftwood style colors and variables to ImGui's style stack.
-- Returns a table with counts of how many were pushed, for matching with M.pop().
function M.push()
    maybeReload();

    for i = 1, #styleColors do
        imgui.PushStyleColor(styleColors[i][1], styleColors[i][2]);
    end

    for i = 1, #styleVars do
        imgui.PushStyleVar(styleVars[i][1], styleVars[i][2]);
    end

    return { #styleColors, #styleVars };
end

-- Pops all Driftwood style colors and variables from ImGui's stack.
-- If pushed was provided, pop the matching number of style items.
function M.pop(pushed)
    imgui.PopStyleVar(pushed[2]);
    imgui.PopStyleColor(pushed[1]);
end


-- Retrieves an ImGui metric (number) or its fallback value.
-- Returns the fallback if the metric name is unknown or returns nil/non-positive.
function M.metric(name, fallback)
    local fn = imgui[name];

    if (type(fn) ~= 'function') then
        return fallback;
    end

    local ok, value = pcall(fn);

    if (ok and type(value) == 'number' and value > 0) then
        return value;
    end

    return fallback;
end

-- Closed the first time SetNextWindowSizeConstraints refuses; see constrain().
local constrainBroken = false;


-- Sets next window size constraints to {minW, minH} with unlimited maximum.
-- Returns true if successful, false if already broken (ImGui refuses a second time) or invalid args.
function M.constrain(minW, minH)
    if (constrainBroken) then
        return false;
    end

    if (type(minW) ~= 'number' or type(minH) ~= 'number' or minW ~= minW or minH ~= minH) then
        return false;
    end

    local ok = pcall(imgui.SetNextWindowSizeConstraints, { minW, minH }, { 99999, 99999 });

    if (not ok) then
        constrainBroken = true;
    end

    return ok;
end

return M;
