--[[
* Based on DriftwoodXI -- dwcon
* Ported addon to other private servers.
* Requires custom server module to work.
*
* == Monster Pearls (mobpearls) ==
*
* This addon displays difficulty "beads" for nearby enemies, each labeled with
* their /check difficulty tier and level. It also shows status effects your
* current target is wearing (poisons, buffs, debuffs) in a compact strip.
*
* The addon uses a custom connection protocol sync to receive gauging data from
* servers that support it (e.g., DriftwoodXI). When pearls are enabled, the
* addon sends periodic "hello" packets every two seconds to keep receiving
* updates. Disabling pearls tells the server to stop sending updates, freeing
* bandwidth for nothing but unused computations.
*
* Pearls draw as circular beads floating above each enemy, color-coded by
* difficulty: Too Weak (grey), Easy Prey (green), Decent Challenge (yellow),
* Even Match (orange), Tough (red), Very Tough (purple), Incredibly Tough
* (dark violet). Ungaugeable mobs get a silver bead with "??". Target gets a
* larger bead. Pearls fade out with distance and are optional for any difficulty
* softer than your config minimum. The effect strip shows your target's buffs/debuffs
* in the corner, with hover tooltips showing names, countdown timers, and power.
--]]

addon.name    = 'mobpearls';
addon.author  = 'diceysoft';
addon.version = '1.0.0';
addon.desc    = 'Monster pearls: every nearby enemy\'s /check difficulty and level, at a glance.';
addon.link    = '';

require('common');

local chat     = require('chat');
local d3d      = require('d3d8');
local ffi      = require('ffi');
local imgui    = require('imgui');
local settings = require('settings');
local theme    = require('theme');
local echo     = require('echo');


echo.install();

local C = ffi.C;


-- Cache for the D3D device so we don't acquire it repeatedly.
local d3d8dev = nil;

-- Returns the cached D3D8 device, acquiring it once at init if not already cached.
local function device()
    if (d3d8dev == nil) then
        d3d8dev = d3d.get_device();
    end

    return d3d8dev;
end


-- Identifier for the custom con protocol data sender. Used to filter incoming packets.
local DATA_SENDER = '_DWODATA';


local PROTOCOL = 1;

local TIERS = {
    [0] = { short = 'TW', name = 'Too Weak',         r = 45,  g = 45,  b = 45,  rim = { 110, 110, 110 } },
    [2] = { short = 'EP', name = 'Easy Prey',        r = 60,  g = 180, b = 75  },
    [3] = { short = 'DC', name = 'Decent Challenge', r = 240, g = 200, b = 40  },
    [4] = { short = 'EM', name = 'Even Match',       r = 245, g = 130, b = 32  },
    [5] = { short = 'T',  name = 'Tough',            r = 220, g = 50,  b = 47  },
    [6] = { short = 'VT', name = 'Very Tough',       r = 230, g = 60,  b = 230 },
    [7] = { short = 'IT', name = 'Incredibly Tough', r = 120, g = 50,  b = 200 },
};

local UNKNOWN = { short = '??', name = 'Impossible to gauge', r = 200, g = 205, b = 215 };

local TIER_ORDER = { 0, 2, 3, 4, 5, 6, 7 };


local MAX_ENTITY_INDEX = 0x8FF;

local MAX_LEVEL = 9999;


local MAX_EFFECTS   = 8;
local MAX_SECONDS   = 9999;
local MAX_POWER     = 9999;
local ICON_MAX      = 0x3FF;
local ICON_FILLER   = 255;


local SPECULAR_OFFSET = 0.34;   -- of the radius, up and to the left
local SPECULAR_SIZE   = 0.28;   -- of the radius
local RIM_THICKNESS   = 0.18;   -- of the radius, never below 1px
local PEARL_NUDGE     = 2.0;    -- px of air between the bead and the nameplate
local TARGET_SCALE    = 1.40;   -- your current target's bead draws larger
local FADE_START      = 0.55;   -- fraction of the cap where fading begins
local MIN_ALPHA       = 0.30;   -- alpha at the cap itself


local FONT_TEXT_INTERVAL = 5.0;   -- seconds between cycling pearl text messages
local pearlTextTimer = 0;          -- wall clock timer for text cycling

local SCREEN_MARGIN   = 128;


local SHIPPED = {
    pearls      = true,     -- the master switch; /mobpearls on|off drives it
    levels      = true,     -- "Lv.34" beside the bead
    tiers       = false,    -- "DC" beside the bead
    nm          = true,     -- draw a bead for mobs the server will not gauge
    showMobName = false,    -- show mob name to the right of the pearl icon
    pearlSize   = 7.0,      -- radius in pixels at 1.0 scale
    heightUp    = 2.2,      -- world units above the mob's origin
    maxDistance = 100.0,     -- yalms; beyond this nothing is drawn
    minTier     = 0,        -- draw nothing softer than this EMobDifficulty
    fontSize    = 14,       -- font size for pearl labels in pixels (8-24 range)
    pearlText   = '',       -- custom text to display on pearls instead of tier/level
    pearlTextList = {},     -- list of text messages that cycle through
    pearlTextTimer = 0,     -- timer for cycling text
    secPearls   = true,
    secLegend   = true,
    selectedFont = '',
};

local defaultConfig = T{ };

for key, value in pairs(SHIPPED) do
    defaultConfig[key] = value;
end

local config = defaultConfig;

-- Validates and migrates all configuration values to their proper types and ranges.
-- Returns whether migration occurred.
local function sanitize()
    local function number(key, low, high)
        local value = tonumber(config[key]);

        -- NaN fails both comparisons, so this catches it without naming it.
        if (value == nil or not (value >= low and value <= high)) then
            config[key] = SHIPPED[key];
        else
            config[key] = value;
        end
    end

    config.pearls   = config.pearls   ~= false;
    config.levels   = config.levels   ~= false;
    config.tiers    = config.tiers    == true;
    config.nm       = config.nm       ~= false;
    config.showMobName = config.showMobName ~= false;

    -- A whole number in range, rounded rather than refused: a slider that
    -- hands back 23.9999 means 24, and a hand-typed 30.5 means about 31.
    local function integer(key, low, high)
        local value = tonumber(config[key]);

        if (value == nil or not (value >= low - 0.5 and value <= high + 0.5)) then
            config[key] = SHIPPED[key];
        else
            config[key] = math.max(low, math.min(high, math.floor(value + 0.5)));
        end
    end

    -- One of a closed list of numbers, or what it shipped as.
    local function oneOf(key, ...)
        local value = tonumber(config[key]);

        for index = 1, select('#', ...) do
            if (value == select(index, ...)) then
                config[key] = value;

                return;
            end
        end

        config[key] = SHIPPED[key];
    end


    config.secPearls = config.secPearls ~= false;
    config.secLegend = config.secLegend ~= false;

    -- selectedFont must be one of the known font filenames (or empty for default).
    local _sFont  = config.selectedFont or '';
    local _known  = (_sFont == '');
    local _knownFonts = { '', 'FiraSans-Regular.ttf', 'FiraSans-Bold.ttf',
        'FiraSans-Italic.ttf', 'CarroisGothicSC-Regular.ttf',
        'UncialAntiqua-Regular.ttf', 'Hexenkotel.ttf',
        'KensingtonParlor.ttf', 'VisualFantasyDemo.otf', 'Highwind Italic.otf',
        'Highwind Italic.ttf', 'Highwind.otf', 'Highwind.ttf' };
    for _, key in ipairs(_knownFonts) do
        if (_sFont == key) then
            _known = true;
            break;
        end
    end
    if (not _known) then
        config.selectedFont = '';
    end

    -- Validate fontSize: must be between 8 and 24 pixels
    local fontSize = tonumber(config.fontSize);
    if (fontSize == nil or fontSize < 8 or fontSize > 24) then
        config.fontSize = SHIPPED.fontSize;
    else
        config.fontSize = math.max(8, math.min(24, fontSize));
    end

    -- Validate pearlText: optional text to display on pearls
    local pearltxt = config.pearlText or '';
    if (type(pearltxt) == 'string' and #pearltxt > 0 and #pearltxt <= 32) then
        config.pearlText = pearltxt;
    else
        config.pearlText = SHIPPED.pearlText;
    end

    -- Validate pearlTextList: must be a non-empty table with strings
    local _plist = config.pearlTextList or {};
    if (type(_plist) == 'table' and #_plist > 0) then
        local valid = true;
        for _, entry in ipairs(_plist) do
            if (type(entry) ~= 'string') then
                valid = false;
                break;
            end
            if (#entry < 1 or #entry > 32) then
                valid = false;
                break;
            end
        end
        if (valid) then
            config.pearlTextList = _plist;
        else
            config.pearlTextList = { SHIPPED.pearlText };
        end
    else
        config.pearlTextList = { SHIPPED.pearlText };
    end

    number('pearlSize',   3.0,  16.0);
    number('heightUp',    0.0,  6.0);
    number('maxDistance', 5.0,  100.0);

    -- The floor is one of the tiers, never an arbitrary number: a value
    -- between two tiers would hide a tier nothing in the window names.
    local floorTier = tonumber(config.minTier);
    local known     = false;

    for _, tier in ipairs(TIER_ORDER) do
        if (floorTier == tier) then
            known = true;
        end
    end

    config.minTier = known and floorTier or 0;

    return migrated;
end


local okLoad, loaded = pcall(settings.load, defaultConfig);

if (okLoad and type(loaded) == 'table') then
    config = loaded;
end


local okSanitize, migratedOnLoad = pcall(sanitize);

if (okSanitize and migratedOnLoad) then
    pcall(settings.save);
end


local ui = {
    pearls      = T{ true },
    levels      = T{ true },
    tiers       = T{ false },
    nm          = T{ true },
    showMobName = T{ false },
    pearlSize   = T{ 7.0 },
    heightUp    = T{ 2.2 },
    maxDistance = T{ 100.0 },

    fontSize     = T{ 14 },
    pearlText    = T{ '' },
    pearlTextList= T{ { 'Welcome to DriftwoodXI!' } },

    selectedFont = T{ '' },
};


local labelMode = 0;

local function refreshUi()
    ui.pearls[1]      = config.pearls;
    ui.levels[1]      = config.levels;
    ui.tiers[1]       = config.tiers;
    ui.nm[1]          = config.nm;
    ui.showMobName[1] = config.showMobName;
    ui.pearlSize[1]   = config.pearlSize;
    ui.heightUp[1]    = config.heightUp;
    ui.maxDistance[1] = config.maxDistance;
    ui.fontSize[1]    = config.fontSize;
    ui.pearlText[1]   = config.pearlText;

    -- pearlTextList is a reference to the config, no need to sync
    ui.pearlTextList  = config.pearlTextList;

    ui.selectedFont[1] = config.selectedFont;

    labelMode = (config.tiers and 1 or 0) + (config.levels and 2 or 0);
end

refreshUi();


local saveWhenReleased = false;

local function commit(deferSave)
    config.pearls      = ui.pearls[1];
    config.levels      = ui.levels[1];
    config.tiers       = ui.tiers[1];
    config.nm          = ui.nm[1];
    config.showMobName = ui.showMobName[1];
    config.pearlSize   = ui.pearlSize[1];
    config.heightUp    = ui.heightUp[1];
    config.maxDistance = ui.maxDistance[1];
    config.fontSize    = ui.fontSize[1];
    config.pearlText   = ui.pearlText[1];

    -- pearlTextList is a reference to config, no need to copy back

    config.selectedFont = ui.selectedFont[1];

    sanitize();
    refreshUi();

    if (deferSave) then
        saveWhenReleased = true;
    else
        pcall(settings.save);
    end
end


pcall(settings.register, 'settings', 'mobpearls_settings_update', function (s)
    if (type(s) == 'table') then
        config = s;

        local okSan, migrated = pcall(sanitize);

        if (okSan and migrated) then
            pcall(settings.save);
        end

        refreshUi();
    end
end);


local state = {
    cons     = {},          -- [targid] = { gauge = bool, tier = n, level = n }
    consArriving = nil,     -- a sync's rows while its envelope is open; swapped in at z| 


    fx       = {},
    fxArriving = nil,       -- the same staging a sync's cons get
    inbound  = nil,         -- the verb of the envelope currently open
    synced   = false,       -- a full sync has closed at least once
    refused  = false,       -- an unknown protocol version was seen; stay silent
    warned   = false,       -- a malformed pair has already been reported once
    reported = false,       -- a draw error has already been reported once
    badRecord = false,      -- a record that THREW has been reported once

    notice     = nil,       -- the last m|/e| sentence, for the config window
    noticeBad  = false,
    noticeSaid = nil,       -- the last notice ALREADY printed, so it is said once


    answered  = false,

    syncAt    = nil,        -- os.clock() at which the zone-in hello may be tried
    syncSlot  = nil,        -- the stagger deadline, once zoning has cleared
    syncTries = 0,          -- zone-in hellos sent this zone, for the retry bound


    everSynced  = false,    -- a sync has landed at least once this session
    spentBudget = false,    -- a zone's whole retry budget went unanswered
    gaveUp      = false,    -- the budget ran out with nothing to show for it

    syncedAt    = nil,

    open     = T{ false },  -- the config window
};

local FONT_FILES = {
    { 'FiraSans-Regular.ttf',      'Fira Sans'         },
    { 'FiraSans-Bold.ttf',          'Fira Sans Bold'    },
    { 'FiraSans-Italic.ttf',        'Fira Sans Italic'  },
    { 'CarroisGothicSC-Regular.ttf','Carrois Gothic SC' },
    { 'UncialAntiqua-Regular.ttf',  'Uncial Antiqua'    },
    { 'Hexenkotel.ttf',             'Hexenkotel'        },
    { 'KensingtonParlor.ttf',       'Kensington Parlor' },
    { 'VisualFantasyDemo.otf',      'Visual Fantasy'    },
    { 'Highwind Italic.ttf',      'Highwind Italic'    },
    { 'Highwind.ttf',      'Highwind'    },
}

-- AVAILABLE_FONTS is [key, label] where key is the filename (or '') for default.
local AVAILABLE_FONTS = { { '', 'Default' } }

for _, entry in ipairs(FONT_FILES) do
    AVAILABLE_FONTS[#AVAILABLE_FONTS + 1] = entry;
end

-- Cache of loaded font handles, keyed by filename. nil = not loaded or failed to load.
local fontCache = { };

-- Preload all custom fonts at init time. This happens before any frame renders
-- so that the ImGui atlas can include them alongside the built-in font. Failed
-- loads are stored as nil to avoid retrying every frame.
for _, entry in ipairs(FONT_FILES) do
    local path = addon.path .. 'assets/fonts/' .. entry[1];

    -- Load at 20px base size — large enough for pearl labels and the effect
    -- strip, scaled up later where needed (SetWindowFontScale or a multiplier).
    local ok, font = pcall(imgui.AddFontFromFileTTF, path, 20);

    if (ok and font ~= nil) then
        fontCache[entry[1]] = font;
    else
        -- Mark failure so we don't retry.
        fontCache[entry[1]] = nil;
    end
end


-- Pushes the currently selected custom font to ImGui, or returns empty string if default.
local function pushFont()
    local key = config.selectedFont;

    if (key == '') then
        return '';   -- use default, nothing to push
    end

    local font = fontCache[key];

    if (font ~= nil) then
        imgui.PushFont(font);
        return key;
    end

    return '';
end


-- Pops the previous font and restores it if we pushed one, otherwise does nothing.
local function popFont(token)
    if (token ~= '') then
        imgui.PopFont();
    end
end


local census = { u = 0 };

for _, tier in ipairs(TIER_ORDER) do
    census[tier] = 0;
end


local function clearCensus()
    -- Resets all census counters to zero.
    for key in pairs(census) do
        census[key] = 0;
    end
end

local SEND_INTERVAL = 1.2;
local ZONE_HELLO_RETRY     = 2.5;   -- seconds between re-tries of a lost hello
local ZONE_HELLO_MAX_TRIES = 6;     -- give up after this many attempts, per zone

local queue   = T{ };
local lastSend = 0;

-- Adds a command to the queue if it is not already queued, preventing duplicates.
local function issue(command)
    for _, queued in ipairs(queue) do
        if (queued == command) then
            return;
        end
    end

    queue:append(command);
end


-- Removes all queued copies of the given command from the queue.
local function dropQueued(command)
    for index = #queue, 1, -1 do
        if (queue[index] == command) then
            table.remove(queue, index);
        end
    end
end


-- Processes the command queue: sends commands if enough time has passed since the last send.
local function pumpQueue()

    if (#queue == 0) then
        return;
    end

    if (not echo.canSend()) then
        return;
    end

    local now = os.clock();

    if (now - lastSend < SEND_INTERVAL) then
        return;
    end

    lastSend = now;

    echo.send(table.remove(queue, 1));
end

-- Sends a "hello" packet to the server to sync data, after clearing any pending goodbye commands.
local function hello()
    dropQueued('!dwo bye');

    issue('!dwo hello');
end


-- Disables pearls by clearing synced data and optionally sending a goodbye to the server.
local function goodbye()
    if (state.refused) then
        return;
    end


    state.synced = false;


    state.cons     = {};
    state.consArriving = nil;
    state.syncedAt = nil;


    dropQueued('!dwo hello');

    if (state.everSynced) then
        issue('!dwo bye');
    end
end


-- Returns the action taken when pearl sync state changes, or nil if nothing happens.
local function syncPearlSwitch(was)
    if (config.pearls == was) then
        return nil;
    end

    if (not config.pearls) then
        goodbye();

        return 'bye';
    end

    -- `goodbye` threw the table away on the way out, so there is nothing to
    -- draw until this is answered -- which is the honest state to be in. A
    -- refused protocol has nothing worth asking.
    if (state.synced or state.refused) then
        return nil;
    end

    hello();

    return 'hello';
end


-- Sets whether pearls are on or off, updates UI, and returns the sync action if needed.
local function setPearls(on)
    local was = config.pearls;

    ui.pearls[1] = (on == true);

    commit();

    return syncPearlSwitch(was);
end


-- Splits text by a separator character, returning an array of parts.
local function split(text, sep)
    local parts = T{ };

    for piece in string.gmatch(text .. sep, '([^' .. sep .. ']*)' .. sep) do
        parts:append(piece);
    end

    return parts;
end


-- Truncates text to the given length, replacing excess characters with '...'.
local function printable(text, limit)
    local clean = tostring(text):gsub('[^\032-\126]', '?');

    limit = limit or 48;

    if (#clean > limit) then
        clean = clean:sub(1, limit - 3) .. '...';
    end

    return clean;
end


-- Logs a warning about an unreadable con record once, then ignores future occurrences.
local function warnBadPair(entry)
    if (state.warned) then
        return;
    end

    state.warned = true;

    print(chat.header('mobpearls'):append(chat.warning(
        string.format('ignoring a con record this addon could not read ("%s"). Pearls for other mobs are unaffected.', printable(entry)))));
end


-- Converts a string to an integer if it's a valid whole number within the given range.
local function whole(text, low, high)
    local value = tonumber(text);

    if (value == nil or value ~= math.floor(value) or value < low or value > high) then
        return nil;
    end

    return value;
end


-- Unpacks comma-separated protocol records into entity data, validating tier/level fields.
local function applyPairs(packed, into)
    if (packed == nil or packed == '') then
        return;
    end

    for _, entry in ipairs(split(packed, ',')) do
        if (entry ~= '') then
            local bits   = split(entry, ':');
            local targid = whole(bits[1], 0, MAX_ENTITY_INDEX);

            if (targid == nil) then
                warnBadPair(entry);
            elseif (bits[2] == 'u') then
                into[targid] = { gauge = false };
            else
                -- The tier ceiling is deliberately wide: an eighth tier is a
                -- server this addon is older than, and the TIERS comment says
                -- that must be VISIBLE (as the ungaugeable bead) rather than
                -- refused as malformed.
                local tier  = whole(bits[2], 0, 255);
                local level = whole(bits[3], 0, MAX_LEVEL);

                if (tier == nil or level == nil) then
                    warnBadPair(entry);
                else
                    into[targid] = { gauge = true, tier = tier, level = level };
                end
            end
        end
    end
end


-- Unpacks protocol records into an effects table for a target entity.
local function applyEffects(packed, into)
    if (packed == nil or packed == '') then
        return;
    end

    local parts  = split(packed, ',');
    local targid = whole(parts[1], 0, MAX_ENTITY_INDEX);

    if (targid == nil) then
        warnBadPair(packed);

        return;
    end

    local list = {};

    local now = os.time();

    for index = 2, #parts do
        local entry = parts[index];

        if (entry ~= '') then
            local bits  = split(entry, ':');
            local icon  = whole(bits[1], 1, ICON_MAX);
            local secs  = (bits[2] == nil or bits[2] == '') and 0 or whole(bits[2], 0, MAX_SECONDS);
            local power = (bits[3] == nil or bits[3] == '') and 0 or whole(bits[3], 0, MAX_POWER);

            if (icon == nil or secs == nil or power == nil) then
                warnBadPair(entry);

                return;
            end

            -- The filler the party packet uses for an empty slot. It is never a
            -- real effect and a texture fetch for it is a fetch for nothing.
            if (icon ~= ICON_FILLER and #list < MAX_EFFECTS) then
                list[#list + 1] = {
                    icon  = icon,
                    secs  = secs,
                    power = power,

                    -- Only a TIMED effect gets a deadline. Zero seconds means
                    -- the server has no clock for it (a permanent effect, or
                    -- one the game itself shows without a timer), and inventing
                    -- one here would draw a countdown that means nothing.
                    ends  = (secs > 0) and (now + secs) or nil,
                };
            end
        end
    end

    into[targid] = list;
end

-- Processes incoming protocol records, routing them based on their kind prefix.
local function handleRecord(line)
    -- A refusal is silence. The packets are still blocked (that happens before
    -- this function is reached), so a mismatched server cannot spill records
    -- into the chat log either.
    if (state.refused) then
        return;
    end

    local parts = split(line, '|');
    local kind  = parts[1];

    if (kind == 'd') then
        local version = tonumber(parts[2]) or 0;

        if (version ~= PROTOCOL) then
            state.refused = true;
            state.inbound = nil;
            state.cons    = {};
            state.consArriving = nil;
            queue = T{ };

            print(chat.header('mobpearls'):append(chat.error(string.format(
                'server con protocol %d, addon expects %d. Update mobpearls through the launcher; no pearls until then.',
                version, PROTOCOL))));

            return;
        end

        state.inbound = parts[3];


        if (state.inbound == 'sync') then
            state.consArriving = {};
        end

        return;
    end


    if (kind == 'm' or kind == 'e') then

        local sentence = printable(line:sub(3), 130);


        state.notice    = (sentence ~= '') and sentence or nil;
        state.noticeBad = (kind == 'e');
        state.answered  = true;


        if (kind == 'e') then
            state.inbound = nil;
            state.consArriving = nil;
        end

        if (kind == 'e' and state.notice ~= nil and state.noticeSaid ~= state.notice) then
            state.noticeSaid = state.notice;

            print(chat.header('mobpearls'):append(chat.error(state.notice)));
        end

        return;
    end


    if (state.inbound == nil) then
        return;
    end

    if (kind == 'z') then
        if (state.inbound == 'sync') then

            if (state.consArriving ~= nil) then
                state.cons         = state.consArriving;
                state.consArriving = nil;
            end

            state.synced      = true;
            state.everSynced  = true;
            state.spentBudget = false;
            state.answered    = true;
            state.gaveUp      = false;
            state.syncedAt    = os.time();


            if (not config.pearls) then
                goodbye();
            end
        end

        state.inbound = nil;

        return;
    end

    if (kind == 'c') then

        applyPairs(parts[2], (state.inbound == 'sync' and state.consArriving) or state.cons);

        return;
    end

    -- Records outside an envelope are not ours to act on.
    if (state.inbound == nil) then
        return;
    end

    if (kind == 'z') then
        if (state.inbound == 'sync') then
            if (state.consArriving ~= nil) then
                state.cons         = state.consArriving;
                state.consArriving = nil;
            end

            state.synced      = true;
            state.everSynced  = true;
            state.spentBudget = false;
            state.answered    = true;
            state.gaveUp      = false;
            state.syncedAt    = os.time();

            if (not config.pearls) then
                goodbye();
            end
        end

        state.inbound = nil;

        return;
    end

end


ashita.events.register('packet_in', 'mobpearls_packet_in', function (e)
    if (e.id ~= 0x0017) then
        return;
    end

    local sender = e.data_modified:sub(0x09, 0x17):gsub('%z.*$', '');

    if (sender ~= DATA_SENDER) then
        return;
    end

    local message = e.data_modified:sub(0x18, e.size):gsub('%z.*$', '');

    e.blocked = true;

    local ok, err = pcall(handleRecord, message);

    if (not ok and not state.badRecord) then
        state.badRecord = true;

        print(chat.header('mobpearls'):append(chat.error('bad record: ' .. tostring(err))));
        print(chat.header('mobpearls'):append(chat.message('Said once; the rest are ignored quietly. Other mobs\' pearls are unaffected.')));
    end
end);


ashita.events.register('packet_in', 'mobpearls_zonein', function (e)
    if (e.id ~= 0x000A) then
        return;
    end

    state.cons    = {};
    state.consArriving = nil;
    state.inbound = nil;
    state.synced  = false;
    state.refused = false;
    state.warned  = false;
    state.badRecord  = false;
    state.notice  = nil;
    state.noticeBad  = false;
    state.noticeSaid = nil;
    state.answered   = false;
    state.gaveUp     = false;
    state.syncedAt   = nil;
    state.syncAt    = config.pearls and (os.clock() + 4.0) or nil;
    state.syncSlot  = nil;
    state.syncTries = 0;
end);

ashita.events.register('packet_out', 'mobpearls_packet_out', function (e)
    if (e.id ~= 0x00B5) then
        return;
    end

    local message = e.data_modified:sub(0x07):gsub('%z.*$', '');
    local lower   = message:lower():gsub('^%s+', ''):gsub('%s+$', '');

    if (lower:sub(1, 4) ~= '!dwo') then
        lastSend = os.clock();
    end
end);

local function packColor(r, g, b, a)
    return (a * 16777216) + (b * 65536) + (g * 256) + r;
end

local function alphaByte(alpha)
    local value = math.floor(alpha * 255 + 0.5);

    if (value < 0) then
        return 0;
    elseif (value > 255) then
        return 255;
    end

    return value;
end


local DEFAULT_RIM = { 0, 0, 0 };
local WHITE_RGB   = packColor(255, 255, 255, 0);

local function prepare(entry)
    local rim = entry.rim or DEFAULT_RIM;

    entry.rgb    = packColor(entry.r, entry.g, entry.b, 0);
    entry.rimRgb = packColor(rim[1], rim[2], rim[3], 0);


    entry.legend = string.format('%-2s  %s', entry.short, entry.name);
end

for _, entry in pairs(TIERS) do
    prepare(entry);
end

prepare(UNKNOWN);


local function withAlpha(rgb, alpha)
    return rgb + (alphaByte(alpha) * 16777216);
end

local function transform(x, y, z, w, m)
    return m._11 * x + m._21 * y + m._31 * z + m._41 * w,
           m._12 * x + m._22 * y + m._32 * z + m._42 * w,
           m._13 * x + m._23 * y + m._33 * z + m._43 * w,
           m._14 * x + m._24 * y + m._34 * z + m._44 * w;
end

local function worldToScreen(wx, wy, wz, view, projection, width, height)
    local vx, vy, vz, vw = transform(wx, wy, wz, 1, view);
    local cx, cy, _, cw  = transform(vx, vy, vz, vw, projection);

    if (cw <= 0.0001) then
        return nil;
    end

    local rhw = 1 / cw;

    return math.floor((cx * rhw + 1) * 0.5 * width),
           math.floor((1 - cy * rhw) * 0.5 * height);
end


local function drawPearl(dl, x, y, radius, entry, alpha)
    dl:AddCircleFilled({ x, y }, radius, withAlpha(entry.rgb, alpha), 16);
    dl:AddCircle({ x, y }, radius, withAlpha(entry.rimRgb, alpha * 0.85),
        16, math.max(1.0, radius * RIM_THICKNESS));

    -- The specular dot is what makes a flat disc read as a bead.
    dl:AddCircleFilled({ x - radius * SPECULAR_OFFSET, y - radius * SPECULAR_OFFSET },
        math.max(1.0, radius * SPECULAR_SIZE), withAlpha(WHITE_RGB, alpha * 0.80), 8);
end


local function labelFor(con, entry)
    local pieces = {};

    if (config.tiers) then
        pieces[#pieces + 1] = entry.short;
    end

    if (config.levels) then
        pieces[#pieces + 1] = con.gauge and string.format('Lv.%d', con.level) or '?';
    end

    return table.concat(pieces, ' ');
end

local metricGen = 0;

local function measuredLabel(con, entry)
    -- If custom pearl text is enabled, show cycling text instead of tier/level
    if (config.pearlText ~= '' and #config.pearlText > 0) then
        local list = config.pearlTextList or { config.pearlText };

        if (con.particleId == nil) then
            con.particleId = math.random(1, #list);
        end

        pearlTextTimer = pearlTextTimer + 1 / 60;   -- frame counter
        local text = list[con.particleId];

        -- Cycle through the text list when timer reaches interval
        if (pearlTextTimer >= FONT_TEXT_INTERVAL) then
            con.particleId = ((con.particleId - 1) % #list) + 1;
            pearlTextTimer = 0;
        end

        return text;
    end

    if (con.labelMode ~= labelMode) then
        con.labelMode = labelMode;
        con.label     = labelFor(con, entry);
        con.metricGen = nil;
    end

    if (con.metricGen ~= metricGen) then
        con.metricGen = metricGen;

        if (con.label == '') then
            con.labelW, con.labelH = 0, 0;
        else
            local width, height = imgui.CalcTextSize(con.label);

            con.labelW = width or 0;
            con.labelH = height or 12;
        end
    end

    return con.label;
end


local frame = { };


local function drawOne(dl, entity, idx, con)
    local entry = con.gauge and TIERS[con.tier] or nil;
    local key   = con.tier;

    if (entry == nil) then
        key = 'u';

        if (con.gauge) then

            entry = UNKNOWN;
        else

            if (not frame.nm) then
                return;
            end

            entry = UNKNOWN;
        end
    elseif (con.tier < frame.minTier and idx ~= frame.targetIndex) then

        return;
    end

    local flags = entity:GetRenderFlags0(idx);

    if (bit.band(flags, 0x200) ~= 0x200 or bit.band(flags, 0x4000) ~= 0) then
        return;
    end

    if (bit.band(entity:GetSpawnFlags(idx), 0x10) == 0) then
        return;
    end

    if (entity:GetHPPercent(idx) <= 0) then
        return;
    end


    local squared = entity:GetDistance(idx);

    if (squared == nil or not (squared >= 0) or squared > frame.maxSquared) then
        return;
    end

    local sx, sy = worldToScreen(
        entity:GetLocalPositionX(idx),
        entity:GetLocalPositionZ(idx) - frame.heightUp,
        entity:GetLocalPositionY(idx),
        frame.view, frame.projection, frame.width, frame.height);

    if (sx == nil) then
        return;
    end

    if (not (sx >= -SCREEN_MARGIN and sx <= frame.width + SCREEN_MARGIN
             and sy >= -SCREEN_MARGIN and sy <= frame.height + SCREEN_MARGIN)) then
        return;
    end

    local radius = frame.pearlSize;

    if (idx == frame.targetIndex) then
        radius = radius * TARGET_SCALE;
    end

    local alpha = 1.0;
    local ratio = math.sqrt(squared) / frame.maxDistance;

    if (ratio > FADE_START) then
        alpha = 1.0 - ((ratio - FADE_START) / (1.0 - FADE_START)) * (1.0 - MIN_ALPHA);
    end


    local px = sx - radius - PEARL_NUDGE;

    drawPearl(dl, px, sy, radius, entry, alpha);


    if (config.showMobName) then
        local mobName = entity:GetName(idx);

        if (mobName and mobName ~= '') then
            local tx2 = px + radius + 4;
            local ty2 = sy - imgui.GetFontSize() * 0.5;

            dl:AddText({ tx2 + 1, ty2 + 1 }, packColor(0, 0, 0, alphaByte(alpha * 0.75)), mobName);
            dl:AddText({ tx2, ty2 }, packColor(255, 255, 255, alphaByte(alpha)), mobName);
        end
    end

    census[key] = (census[key] or 0) + 1;

    local label = measuredLabel(con, entry);

    if (label ~= '') then
        local tx = px - radius - 4 - con.labelW;
        local ty = sy - con.labelH * 0.5;
        dl:AddText({ tx + 1, ty + 1 }, packColor(0, 0, 0, alphaByte(alpha * 0.75)), label);
        dl:AddText({ tx, ty }, packColor(255, 255, 255, alphaByte(alpha)), label);
    end
end


local function drawPearls()
    clearCensus();

    if (not config.pearls or next(state.cons) == nil) then
        return;
    end

    local dev = device();

    if (dev == nil) then
        return;
    end

    local okViewport, vp = dev:GetViewport();

    if (okViewport ~= 0 or vp == nil) then
        return;
    end

    local okView, view = dev:GetTransform(C.D3DTS_VIEW);
    local okProj, proj = dev:GetTransform(C.D3DTS_PROJECTION);

    if (okView ~= 0 or okProj ~= 0 or view == nil or proj == nil) then
        return;
    end

    local memory = AshitaCore:GetMemoryManager();
    local entity = memory ~= nil and memory:GetEntity() or nil;

    if (entity == nil) then
        return;
    end

    local targetIndex = 0;
    local target      = memory:GetTarget();

    if (target ~= nil and target:GetIsActive(0) ~= 0) then
        targetIndex = target:GetTargetIndex(0);
    end

    local dl = imgui.GetForegroundDrawList();

    if (dl == nil) then
        return;
    end

    local width  = vp.Width;
    local height = vp.Height;

    if (width ~= frame.width or height ~= frame.height) then
        metricGen = metricGen + 1;
    end

    frame.view        = view;
    frame.projection  = proj;
    frame.width       = width;
    frame.height      = height;
    frame.targetIndex = targetIndex;
    frame.nm          = config.nm;
    frame.minTier     = config.minTier;
    frame.pearlSize   = config.pearlSize;
    frame.heightUp    = config.heightUp;
    frame.maxDistance = config.maxDistance;
    frame.maxSquared  = config.maxDistance * config.maxDistance;

    for targid, con in pairs(state.cons) do
        drawOne(dl, entity, targid, con);
    end
end


local fxTextures = { };
local fxHandles  = { };
local fxNames    = { };

local function statusIconHandle(iconId)
    if (iconId == nil or iconId <= 0 or iconId == ICON_FILLER or iconId > ICON_MAX) then
        return nil;
    end

    if (fxTextures[iconId] ~= nil) then
        return fxTextures[iconId] ~= false and fxHandles[iconId] or nil;
    end

    local dev = device();

    if (dev == nil) then
        return nil;
    end

    local ok, icon = pcall(function ()
        return AshitaCore:GetResourceManager():GetStatusIconByIndex(iconId);
    end);

    if (not ok or icon == nil or icon.Bitmap == nil or icon.ImageSize == 0) then
        fxTextures[iconId] = false;

        return nil;
    end

    local made, handle = pcall(function ()
        local ptr = ffi.new('IDirect3DTexture8*[1]');

        if (C.D3DXCreateTextureFromFileInMemoryEx(dev, icon.Bitmap, icon.ImageSize,
                0xFFFFFFFF, 0xFFFFFFFF, 1, 0, C.D3DFMT_A8R8G8B8, C.D3DPOOL_MANAGED,
                C.D3DX_DEFAULT, C.D3DX_DEFAULT, 0xFF000000, nil, nil, ptr) ~= C.S_OK) then
            return nil;
        end

        fxTextures[iconId] = d3d.gc_safe_release(ffi.cast('IDirect3DTexture8*', ptr[0]));

        return tonumber(ffi.cast('uint32_t', fxTextures[iconId]));
    end);

    if (not made or type(handle) ~= 'number') then
        fxTextures[iconId] = false;
        fxHandles[iconId]  = nil;

        return nil;
    end

    fxHandles[iconId] = handle;

    return handle;
end

local function releaseIcons()
    fxTextures = { };
    fxHandles  = { };

    collectgarbage('collect');
end


local function statusName(iconId)
    if (fxNames[iconId] == nil) then
        local ok, name = pcall(function ()
            return AshitaCore:GetResourceManager():GetString('buffs.names', iconId);
        end);

        fxNames[iconId] = (ok and type(name) == 'string' and name ~= '')
            and printable(name, 24) or string.format('#%d', iconId);
    end

    return fxNames[iconId];
end


local function fxRemaining(effect)
    if (effect.ends == nil) then
        return nil;
    end

    return effect.ends - os.time();
end

local function fxClock(effect, bare)
    local remaining = fxRemaining(effect);

    if (remaining == nil or remaining <= 0) then
        return '';
    end

    if (remaining >= 3600) then
        return string.format('%dh', math.floor(remaining / 3600));
    end

    if (remaining >= 60) then
        return string.format('%dm', math.floor(remaining / 60));
    end

    return string.format(bare and '%d' or '%ds', math.floor(remaining));
end


local function fxTooltip(effect)
    local lines     = { statusName(effect.icon) };
    local remaining = fxRemaining(effect);

    if (remaining == nil) then
        lines[2] = 'No timer';
    elseif (remaining <= 0) then
        lines[2] = 'Wearing off';
    elseif (remaining >= 3600) then
        lines[2] = string.format('%dh %02dm left', math.floor(remaining / 3600),
            math.floor((remaining % 3600) / 60));
    elseif (remaining >= 60) then
        lines[2] = string.format('%dm %02ds left', math.floor(remaining / 60),
            math.floor(remaining % 60));
    else
        lines[2] = string.format('%ds left', math.floor(remaining));
    end

    if ((effect.power or 0) > 0) then
        lines[#lines + 1] = string.format('Power %d', effect.power);
    end

    return table.concat(lines, '\n');
end


local HOVER_IDLE = 4;

local mouse = { x = nil, y = nil, at = 0 };
local hover = { x = nil, y = nil, done = false };

local function armHover()
    hover.x    = nil;
    hover.y    = nil;
    hover.done = false;

    local mx, my = imgui.GetMousePos();

    if (type(mx) ~= 'number' or type(my) ~= 'number') then
        return;
    end

    local now = os.time();

    if (mx ~= mouse.x or my ~= mouse.y) then
        mouse.x  = mx;
        mouse.y  = my;
        mouse.at = now;
    end

    if (now - mouse.at <= HOVER_IDLE) then
        hover.x = mx;
        hover.y = my;
    end
end

local function hoverCell(x, y, w, h, effect)
    if (hover.done or hover.x == nil) then
        return;
    end

    if (hover.x >= x and hover.x < x + w and hover.y >= y and hover.y < y + h) then
        hover.done = true;

        imgui.SetTooltip(fxTooltip(effect));
    end
end


local SHADOW = packColor(0, 0, 0, 200);

local function themeU32(color, alpha)
    local c = color or { };

    return packColor(alphaByte(c[1] or 1), alphaByte(c[2] or 1), alphaByte(c[3] or 1),
        alphaByte((c[4] or 1) * (alpha or 1)));
end

local function shadowText(dl, x, y, text, col)
    dl:AddText({ x + 1, y + 1 }, SHADOW, text);
    dl:AddText({ x, y }, col, text);
end

local function abbreviate(name)
    local initials = { };

    for word in tostring(name):gmatch('%S+') do
        initials[#initials + 1] = word:sub(1, 1);
    end

    if (#initials >= 2) then
        return table.concat(initials, '', 1, math.min(3, #initials));
    end

    return tostring(name):sub(1, 3);
end

local FX_TEXT_GAP = 2;     
local FX_SOON     = 10;     

local function compactBody(list, dl)
    local size    = config.fxSize;
    local perRow  = config.fxPerRow;
    local timer   = config.fxTimer;
    local names   = config.fxNames;

    if (type(imgui.SetWindowFontScale) == 'function') then
        imgui.SetWindowFontScale(math.max(0.6, math.min(2.4, size / FX_ICON_BASE * 0.85)));
    end

    local textCol = themeU32(theme.colors.text);
    local soonCol = themeU32(theme.colors.warn);
    local nameCol = themeU32(theme.colors.warn);
    local tileCol = themeU32(theme.colors.warn, 0.22);

    for index, effect in ipairs(list) do
        if (index > 1 and (index - 1) % perRow ~= 0) then
            imgui.SameLine();
        end

        local x, y   = imgui.GetCursorScreenPos();
        local handle = config.fxIcons and statusIconHandle(effect.icon) or nil;
        local width  = size;
        local height = size;
        local right  = x + size;

        imgui.BeginGroup();

        if (handle ~= nil) then
            imgui.Image(handle, { size, size });
        elseif (names == NAMES_NEVER) then
            local short  = abbreviate(statusName(effect.icon));
            local tw, th = imgui.CalcTextSize(short);

            dl:AddRectFilled({ x, y }, { x + size, y + size }, tileCol, 3);
            shadowText(dl, x + (size - (tw or 0)) / 2, y + (size - (th or 0)) / 2, short, nameCol);
            imgui.Dummy({ size, size });
        else
            local name   = statusName(effect.icon);
            local tw, th = imgui.CalcTextSize(name);

            width = tw or size;
            right = x + width;

            shadowText(dl, x, y + (size - (th or 0)) / 2, name, nameCol);
            imgui.Dummy({ width, size });
        end

        local clock    = (timer ~= TIMER_OFF) and fxClock(effect, true) or '';
        local clockCol = textCol;

        if (clock ~= '' and (fxRemaining(effect) or 0) <= FX_SOON) then
            clockCol = soonCol;
        end

        if (clock ~= '' and timer == TIMER_UNDER) then
            local _, cy  = imgui.GetCursorScreenPos();
            local tw, th = imgui.CalcTextSize(clock);

            tw = tw or 0;
            th = th or 0;

            shadowText(dl, x + math.max(0, (width - tw) / 2), cy, clock, clockCol);
            imgui.Dummy({ tw, th });

            height = (cy + th) - y;
            right  = math.max(right, x + tw);
        end

        imgui.EndGroup();

        if (clock ~= '' and timer == TIMER_BESIDE) then
            imgui.SameLine(0, FX_TEXT_GAP);

            local bx, by = imgui.GetCursorScreenPos();
            local tw, th = imgui.CalcTextSize(clock);

            shadowText(dl, bx, by + (size - (th or 0)) / 2, clock, clockCol);
            imgui.Dummy({ tw or 0, size });

            right = bx + (tw or 0);
        end

        if (names == NAMES_ALWAYS and handle ~= nil) then
            imgui.SameLine(0, FX_TEXT_GAP + 1);

            local name   = statusName(effect.icon);
            local nx, ny = imgui.GetCursorScreenPos();
            local tw, th = imgui.CalcTextSize(name);

            shadowText(dl, nx, ny + (size - (th or 0)) / 2, name, textCol);
            imgui.Dummy({ tw or 0, size });

            right = nx + (tw or 0);
        end

        hoverCell(x, y, right - x, height, effect);
    end
end

local function classicBody(list)
    local size = config.fxSize;

    if (type(imgui.SetWindowFontScale) == 'function') then
        imgui.SetWindowFontScale(1.0);
    end

    for index, effect in ipairs(list) do
        if (index > 1) then
            imgui.SameLine();
        end

        local x, y   = imgui.GetCursorScreenPos();
        local handle = config.fxIcons and statusIconHandle(effect.icon) or nil;
        local width  = size;
        local height = size;

        if (handle ~= nil) then
            imgui.Image(handle, { size, size });
        else
            local name = statusName(effect.icon);

            imgui.TextColored(theme.colors.warn, name);

            local tw, th = imgui.CalcTextSize(name);

            width  = tw or size;
            height = th or size;
        end

        hoverCell(x, y, width, height, effect);

        local clock = (config.fxTimer ~= TIMER_OFF) and fxClock(effect, false) or '';

        if (clock ~= '') then
            imgui.SameLine();
            imgui.TextColored(theme.colors.dim, clock);
        end
    end
end

local function stripBody(list)
    armHover();

    if (config.fxLayout == LAYOUT_CLASSIC) then
        classicBody(list);
    else
        compactBody(list, imgui.GetWindowDrawList());
    end
end

local function drawEffectStrip()
    if (not config.fx or not config.pearls) then
        return;
    end

    local memory = AshitaCore:GetMemoryManager();
    local target = memory ~= nil and memory:GetTarget() or nil;

    if (target == nil or target:GetIsActive(0) == 0) then
        return;
    end

    local list = state.fx[target:GetTargetIndex(0)];

    if (list == nil or #list == 0) then
        return;
    end

    local dev = device();

    if (dev == nil) then
        return;
    end

    local okViewport, vp = dev:GetViewport();

    if (okViewport ~= 0 or vp == nil) then
        return;
    end


    imgui.SetNextWindowPos({ vp.Width * config.fxX, vp.Height * config.fxY },
        ImGuiCond_Always, { 0.5, 0.0 });
    local framed = config.fxBg > 0;

    if (framed) then
        imgui.SetNextWindowBgAlpha(config.fxBg);
    end

    local flags = bit.bor(
        ImGuiWindowFlags_NoTitleBar, ImGuiWindowFlags_NoResize,
        ImGuiWindowFlags_NoMove, ImGuiWindowFlags_NoScrollbar,
        ImGuiWindowFlags_NoCollapse, ImGuiWindowFlags_NoSavedSettings,
        ImGuiWindowFlags_NoFocusOnAppearing,
        ImGuiWindowFlags_NoNav, ImGuiWindowFlags_NoInputs,
        ImGuiWindowFlags_AlwaysAutoResize, ImGuiWindowFlags_NoDocking);

    if (not framed) then
        flags = bit.bor(flags, ImGuiWindowFlags_NoBackground);
    end

    local pushed = theme.push();
    local vars   = 0;

    local function pushVar(idx, value)
        if (pcall(imgui.PushStyleVar, idx, value)) then
            vars = vars + 1;
        end
    end

    if (not framed) then
        pushVar(ImGuiStyleVar_WindowBorderSize, 0);
    end

    if (config.fxLayout ~= LAYOUT_CLASSIC) then
        pushVar(ImGuiStyleVar_WindowPadding, { 5, 4 });
        pushVar(ImGuiStyleVar_ItemSpacing, { 3, 2 });
    end

    local visible = imgui.Begin('##mobpearls_fx', nil, flags);

    if (visible) then
        local _fontToken = pushFont();

        local okBody, bodyErr = pcall(stripBody, list);

        if (not okBody and not state.reported) then
            state.reported = true;

            print(chat.header('mobpearls'):append(chat.error('effect strip error: ' .. tostring(bodyErr))));
            print(chat.header('mobpearls'):append(chat.message('Said once; the pearls are unaffected. The strip has its own checkbox in /mobpearls.')));
        end

        popFont(_fontToken);
    end

    imgui.End();

    if (vars > 0) then
        imgui.PopStyleVar(vars);
    end

    theme.pop(pushed);
end


local TIPS = {
    pearls  = 'The master switch. /mobpearls on and /mobpearls off do the same thing -- and turning it off also tells the server to stop working your con out every two seconds, so nothing is being computed for a bead nobody is drawing.',
    levels  = 'Write the mob\'s level beside its bead, as "Lv.34". A mob the server will not gauge shows "?" instead -- it withheld the number, so this addon must not appear to know it.',
    tiers   = 'Write the tier\'s two letters beside its bead -- TW, EP, DC, EM, T, VT, IT -- for when the color alone is not enough. The letters are the ones the legend below uses.',
    nm      = 'Notorious monsters, Battlefield mobs and anything else /check refuses to gauge. They wear the silver bead and never a level. Turn this off to leave them unmarked.',
    size    = 'The radius of the bead in pixels. Your current target\'s bead is drawn 40% larger than this whatever you set.',
    height  = 'How far above the mob\'s feet the bead floats, in world units. Raise it if beads sit inside tall models, lower it if they float off the top of short ones.',
    maxDist = 'Nothing further away than this is drawn at all, and everything past a bit over half of it fades out with distance -- so a far-off camp is a hint rather than a wall of confetti.',
    floor   = 'Hide the beads for anything softer than this. Your own target always keeps its bead whatever the floor is set to: you pointed at it on purpose. Mobs the server will not gauge have no tier at all and are governed by the checkbox above, not by this.',
    fx      = 'Draw everything your current target is wearing -- poisons, paralysis, slows, sleeps, and the buffs it gave itself. The list comes from the server, which reads the mob\'s real effects, so it does not miss the ones a client can only guess at (a weapon\'s additional effect, for one). Turning the con pearls off stops this as well: both ride the same connection.',
    fxIcons = 'Draw the client\'s own status icon for each effect. Hover one for its name, the exact time left and its power. Turn it off to read the names instead -- which is also what happens for an effect this client has no icon for.',
    fxLayout = 'Compact is a tight grid with the time under each icon and the name on hover. Classic is the 1.2.0 strip: one row, the time beside each icon, a name wherever there is no icon. Nothing is shown in one that cannot be reached in the other -- hover any effect in either for the full card.',
    fxSize  = 'How large the effect icons are, in pixels. The client\'s own icons are 24, so 24 is one-to-one. In the compact grid the time under each icon grows and shrinks with it.',
    fxPerRow = 'How many icons the compact grid lays across before it starts a new row. The server sends at most eight effects per mob, so 8 is always one row; 4 is two short rows, which is narrower.',
    fxTimer = 'Where each effect\'s time left is written: under the icon, beside it, or not at all. The server states the time once and this counts it down, so an effect that is re-applied or dispelled corrects itself within a couple of seconds. An effect with no timer shows no number at all. Classic always writes it beside the icon.',
    fxNames = 'When an effect\'s name is written on the strip. On hover only keeps the grid a grid -- an effect the client has no icon for becomes a small lettered tile. When there is no icon writes the name only where there is no picture to show. Always writes it beside every icon. The name is on the hover card whichever you pick.',
    fxBg    = 'How solid the backdrop behind the strip is, in the launcher theme\'s own colour. 0 is borderless.',
    fxX     = 'Where the strip sits across the screen, as a fraction of its width -- 0.50 is centred. The strip grows both ways from here, so a long list stays put instead of spilling to one side.',
    fxY     = 'How far down the screen the strip sits, as a fraction of its height. Fractions rather than pixels, so changing resolution leaves it where you put it.',
    census  = 'How many beads of that color are on your screen right now -- counted by the draw pass itself as it draws them, so it cannot disagree with what you are looking at. Mobs behind a wall, past the draw distance or under the tier floor are not counted, because they are not drawn.',
    refresh = 'Ask the server for a whole fresh snapshot now. Changes normally arrive on their own within two seconds; this is for when a bead looks wrong and you would rather not wait or zone.',
    reset   = 'Put every setting on this window back to what it shipped as -- pearls on, levels on, tier letters off, no tier floor, the compact effect grid, every section unfolded. If that turns the pearls back on, the server is asked for a fresh snapshot at the same time.',
    snapshot  = 'When the last FULL snapshot closed. Changes since then have been arriving as they happen -- the server sends nothing at all when nothing has moved, so a number here is not a sign of staleness.',
    showMobName = 'Show the mob\'s displayed name to the right of the pearl icon. Ungaugeable mobs show no name (the server does not send it).',
    selectedFont = 'Pick a custom font for this addon\'s UI and the target status strip. Pearl labels are drawn directly on the D3D draw list and keep the game\'s default font; this setting still changes everything else you see in this window.',
};

local LEGEND_RADIUS = 6;
local LEGEND_BEAD   = (LEGEND_RADIUS + 2) * 2;


local legendOffset    = 0;
local legendOffsetGen = -1;

local function censusColumn()
    if (legendOffsetGen == metricGen) then
        return legendOffset;
    end

    legendOffsetGen = metricGen;

    local widest = 0;

    local function widen(entry)
        local width = imgui.CalcTextSize(entry.legend);

        if ((width or 0) > widest) then
            widest = width;
        end
    end

    for _, tier in ipairs(TIER_ORDER) do
        widen(TIERS[tier]);
    end

    widen(UNKNOWN);

    legendOffset = LEGEND_BEAD + 12 + widest + 16;

    return legendOffset;
end

local function legendRow(dl, entry, key, column)
    local cx, cy = imgui.GetCursorScreenPos();


    drawPearl(dl, cx + LEGEND_RADIUS + 2, cy + 8, LEGEND_RADIUS, entry, 1.0);

    imgui.Dummy({ LEGEND_BEAD, 16 });
    imgui.SameLine();
    imgui.Text(entry.legend);

    imgui.SameLine(column);

    local seen = census[key] or 0;

    if (seen > 0) then
        imgui.TextColored(theme.colors.ok, tostring(seen));
    else
        imgui.TextDisabled('0');
    end
end


local statusText  = nil;
local statusKnown = -1;
local statusSeen  = -1;

local function statusLine(known, seen)
    if (known ~= statusKnown or seen ~= statusSeen) then
        statusKnown = known;
        statusSeen  = seen;
        statusText  = string.format('%d enemies gauged, %d on screen.', known, seen);
    end

    return statusText;
end

local snapshotText = nil;
local snapshotSecs = -1;

local function snapshotAge(seconds)
    if (seconds ~= snapshotSecs) then
        snapshotSecs = seconds;
        snapshotText = string.format('-- snapshot %ds ago', seconds);
    end

    return snapshotText;
end

local function tierFloorPreview()
    if (config.minTier == 0) then
        return 'Everything';
    end

    local entry = TIERS[config.minTier];

    return (entry ~= nil and entry.name or '?') .. ' and up';
end

local function tip(key)
    if (imgui.IsItemHovered()) then
        imgui.SetTooltip(TIPS[key]);
    end
end

local function section(label, key)
    imgui.SetNextItemOpen(config[key] == true, ImGuiCond_Always);

    local open = imgui.CollapsingHeader(label) == true;

    if (open ~= config[key]) then
        config[key] = open;

        commit();
    end

    return open;
end

local LAYOUT_CHOICES = {
    { LAYOUT_COMPACT, 'Compact grid' },
    { LAYOUT_CLASSIC, 'Classic row' },
};

local TIMER_CHOICES = {
    { TIMER_UNDER,  'Under the icon' },
    { TIMER_BESIDE, 'Beside the icon' },
    { TIMER_OFF,    'Not shown' },
};

local NAMES_CHOICES = {
    { NAMES_NEVER,   'On hover only' },
    { NAMES_NO_ICON, 'When there is no icon' },
    { NAMES_ALWAYS,  'Always' },
};

local function pick(label, key, choices)
    local preview = choices[1][2];

    for _, choice in ipairs(choices) do
        if (config[key] == choice[1]) then
            preview = choice[2];
        end
    end

    imgui.SetNextItemWidth(220);

    local open = imgui.BeginCombo(label, preview);

    tip(key);

    if (open) then
        for _, choice in ipairs(choices) do
            if (imgui.Selectable(choice[2], config[key] == choice[1])) then
                config[key] = choice[1];

                commit();
            end
        end

        imgui.EndCombo();
    end
end

local function renderWindow()

    imgui.PushTextWrapPos(0);

    if (state.refused) then
        imgui.TextColored(theme.colors.err, 'This server speaks a con protocol this addon does not. Update mobpearls through the launcher.');
    elseif (not config.pearls) then
        imgui.TextColored(theme.colors.dim, 'Pearls are off. The server has been told to stop as well; turning them back on asks for a fresh snapshot.');
    elseif (not state.synced and state.notice ~= nil) then
        imgui.TextColored(state.noticeBad and theme.colors.err or theme.colors.warn, state.notice);
    elseif (not state.synced and state.gaveUp) then
        imgui.TextColored(theme.colors.warn, 'The server has not answered this zone. Refresh below to ask again.');
    elseif (not state.synced) then
        imgui.TextColored(theme.colors.warn, 'Waiting for the server\'s first snapshot...');
    else
        local known = 0;
        local seen  = 0;

        for _ in pairs(state.cons) do
            known = known + 1;
        end

        for _, drawn in pairs(census) do
            seen = seen + drawn;
        end

        imgui.TextColored(theme.colors.ok, statusLine(known, seen));

        if (imgui.IsItemHovered()) then
            imgui.SetTooltip('"Gauged" is every enemy the server has told you about in this zone. "On screen" is how many of those are actually wearing a bead right now.');
        end
    end

    imgui.PopTextWrapPos();

    imgui.Separator();

    local style   = imgui.GetStyle();
    local spacing = (style ~= nil and style.ItemSpacing ~= nil) and style.ItemSpacing.y or 4;
    imgui.BeginChild('##mobpearls_body',
        { 0, -(imgui.GetFrameHeightWithSpacing() + spacing) }, ImGuiChildFlags_None);

    local changed = false;

    if (imgui.Checkbox('Draw pearls', ui.pearls)) then
        setPearls(ui.pearls[1]);
    end

    tip('pearls');

    if (section('Pearl settings###mobpearls_sec_pearls', 'secPearls')) then
        changed = imgui.Checkbox('Show levels', ui.levels) or changed;
        tip('levels');

        imgui.SameLine();

        changed = imgui.Checkbox('Show tier letters', ui.tiers) or changed;
        tip('tiers');

        changed = imgui.Checkbox('Show a pearl for mobs the server will not gauge', ui.nm) or changed;
        tip('nm');

        changed = imgui.Checkbox('Show monster name', ui.showMobName) or changed;
        tip('showMobName');

        local _fontLabel = 'Default';

        for _, entry in ipairs(AVAILABLE_FONTS) do
            if (config.selectedFont == entry[1]) then
                _fontLabel = entry[2];
                break;
            end
        end

        imgui.SetNextItemWidth(220);

        local fontOpen = imgui.BeginCombo('UI, strip & label font', _fontLabel);

        tip('selectedFont');

        if (fontOpen) then
            for _, entry in ipairs(AVAILABLE_FONTS) do
                if (imgui.Selectable(entry[2], config.selectedFont == entry[1])) then
                    config.selectedFont = entry[1];
                    ui.selectedFont[1] = entry[1];

                    commit();
                end
            end

            imgui.EndCombo();
        end

        imgui.PushItemWidth(220);

        changed = imgui.SliderFloat('Pearl size', ui.pearlSize, 3.0, 16.0, '%.1f px') or changed;
        tip('size');

        changed = imgui.SliderFloat('Height above the mob', ui.heightUp, 0.0, 6.0, '%.1f') or changed;
        tip('height');

        changed = imgui.SliderFloat('Max draw distance', ui.maxDistance, 5.0, 100.0, '%.0f yalms') or changed;
        tip('maxDist');

        imgui.PopItemWidth();

        imgui.SetNextItemWidth(220);

        local floorOpen = imgui.BeginCombo('Select pearls to draw', tierFloorPreview());

        tip('floor');

        if (floorOpen) then
            for _, tier in ipairs(TIER_ORDER) do
                local entry = TIERS[tier];
                local label = (tier == 0) and 'Everything' or (entry.name .. ' and up');

                if (imgui.Selectable(label, config.minTier == tier)) then
                    config.minTier = tier;

                    commit();
                end
            end

            imgui.EndCombo();
        end
    end

    if (changed) then
        commit(true);
    end

    if (saveWhenReleased and not imgui.IsAnyItemActive()) then
        saveWhenReleased = false;

        pcall(settings.save);
    end

    if (section('Legend###mobpearls_sec_legend', 'secLegend')) then
        local column = censusColumn();

        imgui.Text('What the colors mean');
        imgui.SameLine(column);
        imgui.TextDisabled('seen');
        tip('census');

        local dl = imgui.GetWindowDrawList();

        for _, tier in ipairs(TIER_ORDER) do
            legendRow(dl, TIERS[tier], tier, column);
        end

        legendRow(dl, UNKNOWN, 'u', column);

        imgui.PushTextWrapPos(0);
        imgui.PopTextWrapPos();

        if (imgui.IsItemHovered()) then
            imgui.SetTooltip('The DriftwoodXI difficulty curve sentinels tier 1 out of reach, so no mob in the game can ever con as it. A row for it would be a legend nobody could ever see.');
        end
    end

    imgui.EndChild();

    local canAsk = config.pearls and not state.refused;

    if (not canAsk) then imgui.BeginDisabled(); end

    if (imgui.Button('Refresh now')) then
        hello();
    end

    if (imgui.IsItemHovered()) then
        imgui.SetTooltip(TIPS.refresh);
    end

    if (not canAsk) then imgui.EndDisabled(); end

    imgui.SameLine();

    if (imgui.Button('Reset settings')) then

        local was = config.pearls;

        for key, value in pairs(SHIPPED) do
            config[key] = value;
        end

        sanitize();
        refreshUi();
        pcall(settings.save);

        syncPearlSwitch(was);
    end

    if (imgui.IsItemHovered()) then
        imgui.SetTooltip(TIPS.reset);
    end

    imgui.SameLine();

    if (state.refused) then
        imgui.TextDisabled('-- protocol refused');
    elseif (not config.pearls) then
        imgui.TextDisabled('-- pearls are off');
    elseif (state.syncedAt ~= nil) then
        imgui.TextDisabled(snapshotAge(math.floor(os.time() - state.syncedAt)));

        if (imgui.IsItemHovered()) then
            imgui.SetTooltip(TIPS.snapshot);
        end
    else
        imgui.TextDisabled('-- no snapshot yet');
    end
end


ashita.events.register('d3d_present', 'mobpearls_present', function ()

    if (state.syncAt ~= nil and os.clock() >= state.syncAt) then
        if (state.synced or state.refused or not config.pearls
            or (state.answered and state.syncTries > 0)) then
            state.syncAt   = nil;
            state.syncSlot = nil;
        else
            local memory = AshitaCore:GetMemoryManager();
            local player = memory ~= nil and memory:GetPlayer() or nil;

            if (player ~= nil and player:GetIsZoning() ~= 0) then
                state.syncAt   = os.clock() + 1.0;
                state.syncSlot = nil;
            elseif (state.syncSlot == nil) then
                state.syncSlot = os.clock() + echo.zoneSlot('mobpearls') * echo.SEND_INTERVAL;
                state.syncAt   = state.syncSlot;
            else
                state.syncTries = state.syncTries + 1;

                hello();


                local budget = (state.spentBudget and not state.everSynced) and 1 or ZONE_HELLO_MAX_TRIES;

                if (state.syncTries < budget) then
                    state.syncAt = os.clock() + ZONE_HELLO_RETRY;
                else
                    state.syncAt = nil;


                    state.gaveUp = true;

                    if (not state.everSynced) then
                        state.spentBudget = true;
                    end
                end
            end
        end
    end

    pumpQueue();


    local _fontToken = pushFont();

    local okWorld, worldErr = pcall(drawPearls);

    if (not okWorld and not state.reported) then
        state.reported = true;

        print(chat.header('mobpearls'):append(chat.error('draw error: ' .. tostring(worldErr))));
        print(chat.header('mobpearls'):append(chat.message('That frame drew no pearls; it keeps trying, and this is said once. /check still works, typed.')));
    end

    local okStrip, stripErr = pcall(drawEffectStrip);

    if (not okStrip and not state.reported) then
        state.reported = true;

        print(chat.header('mobpearls'):append(chat.error('effect strip error: ' .. tostring(stripErr))));
        print(chat.header('mobpearls'):append(chat.message('Said once; the pearls are unaffected. /mobpearls turns the strip off.')));
    end

    popFont(_fontToken);

    if (not state.open[1]) then
        return;
    end

    local pushed = theme.push();

    imgui.SetNextWindowSize({ 440, 520 }, ImGuiCond_FirstUseEver);

    imgui.SetNextWindowSizeConstraints({ 400, 260 }, { 99999, 99999 });

    local visible = imgui.Begin('Monster Pearls###mobpearls', state.open,
        bit.bor(ImGuiWindowFlags_NoScrollbar, ImGuiWindowFlags_NoDocking));

    if (visible) then
        local okRender, renderErr = pcall(renderWindow);

        if (not okRender) then
            state.open[1] = false;

            if (not state.reported) then
                state.reported = true;

                print(chat.header('mobpearls'):append(chat.error('render error: ' .. tostring(renderErr))));
                print(chat.header('mobpearls'):append(chat.message('Window closed. The pearls themselves are unaffected.')));
            end
        end
    end

    imgui.End();
    theme.pop(pushed);
end);


local function openWindow()
    state.open[1]  = true;
    state.reported = false;

    if (config.pearls and not state.synced and not state.refused) then
        hello();
    end
end

local function closeWindow()
    state.open[1]  = false;
    state.reported = false;
end

ashita.events.register('command', 'mobpearls_command', function (e)
    local args = e.command:args();

    if (#args == 0) then
        return;
    end

    local first = args[1]:lower();

    if (first ~= '/mobpearls' and first ~= '/mobp') then
        return;
    end

    e.blocked = true;

    local verb = (args[2] or ''):lower();

    if (verb == 'on' or verb == 'off') then
        local did = setPearls(verb == 'on');

        if (state.refused) then
            print(chat.header('mobpearls'):append(chat.error(string.format(
                'Con pearls %s here, but this server speaks a con protocol this addon does not, so nothing was asked of it. Update mobpearls through the launcher.', verb))));
        elseif (did == 'hello') then
            print(chat.header('mobpearls'):append(chat.message('Con pearls on. The server has been asked for a fresh snapshot.')));
        elseif (did == 'bye') then
            print(chat.header('mobpearls'):append(chat.message('Con pearls off, on the server as well as here. /mobpearls on brings them back.')));
        elseif (config.pearls) then
            print(chat.header('mobpearls'):append(chat.message('Con pearls are already on.')));
        else
            print(chat.header('mobpearls'):append(chat.message('Con pearls are already off. /mobpearls on brings them back.')));
        end

        return;
    end


    if (verb == 'help' or verb == '?') then
        print(chat.header('mobpearls'):append(chat.message('/mobpearls (or /mobp) opens the settings window, with the legend and a live count of what is on your screen. /mobpearls open and /mobpearls close only open or only shut it.')));
        print(chat.header('mobpearls'):append(chat.message('/mobpearls on and /mobpearls off turn the pearls on and off -- off also tells the server to stop working them out.')));
        print(chat.header('mobpearls'):append(chat.message('/mobpearls refresh asks for a fresh snapshot now, for when a bead looks wrong.')));
        print(chat.header('mobpearls'):append(chat.message('The window also carries the effect strip: everything your target is wearing, straight from the server.')));

        return;
    end

    if (verb == 'open' and #args == 2) then
        if (not state.open[1]) then
            openWindow();
        end

        return;
    end

    if (verb == 'close' and #args == 2) then
        if (state.open[1]) then
            closeWindow();
        end

        return;
    end

    if (verb == 'refresh' or verb == 'sync') then
        if (state.refused) then
            print(chat.header('mobpearls'):append(chat.error('This server\'s Monster protocol is not one this addon reads.')));
        elseif (not config.pearls) then
            print(chat.header('mobpearls'):append(chat.message('Monster pearls are off. /mobpearls on turns them back on and asks for a snapshot.')));
        else
            hello();

            print(chat.header('mobpearls'):append(chat.message('Asked the server for a fresh con snapshot.')));
        end

        return;
    end

    if (verb ~= '') then
        print(chat.header('mobpearls'):append(chat.warning(string.format(
            'no idea what "%s" means. /mobpearls help lists the verbs; plain /mobpearls opens the window.', printable(verb, 24)))));

        return;
    end

    if (state.open[1]) then
        closeWindow();
    else
        openWindow();
    end
end);

ashita.events.register('load', 'mobpearls_load', function ()
    if (config.pearls) then
        hello();
    end

    print(chat.header('mobpearls'):append(chat.message('Monster pearls: every nearby enemy wears its /check difficulty. /mobpearls opens the settings.')));
end);

ashita.events.register('unload', 'mobpearls_unload', function ()

    if (saveWhenReleased) then
        pcall(settings.save);
    end

    if (config.pearls and state.everSynced and not state.refused) then
        echo.send('!dwo bye');
    end

    pcall(releaseIcons);
end);

