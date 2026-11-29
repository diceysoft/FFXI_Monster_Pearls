--[[
* Monster Pearls - Echo Command Suppression Module
* =================================================
*
* What it does:
*   - Tracks outgoing chat commands sent by this addon and suppresses their
*     echoes when the same command appears in incoming text. This prevents
*     spam from repeated sync requests (e.g., /check difficulty pings).
*
*   - Records each sent command with a timestamp; when an incoming message's
*     plain text ends with that command and less than 3 seconds have passed,
*     the echo is suppressed by setting e.blocked = true.
*
*   - Also suppresses messages containing "command error occurred" within
*     3 seconds of the last send (handles dispatch failures).
*
* Design:
*   - Installs once via echo.install() which registers a text_in handler.
*   - Tracks sent commands in 'sent' table; expired entries are removed
*     automatically when their timeout passes.
*   - Respects player chat modes (only suppresses on party/allies/etc.).
*   - Checks zoning state to avoid sending while zoning.
--]]

local echo = { };


local ERROR_WINDOW = 3.0;
local ERROR_MARK   = 'command error occurred';


local PLAYER_CHAT_MODES = {
    [9]   = true, [10]  = true, [11]  = true, [12]  = true, [13]  = true,
    [14]  = true, [15]  = true, [212] = true, [214] = true, [220] = true,
    [222] = true,
};


local sent = { };


local lastSentAt = 0;

local wireAt = 0;

local installed = false;


-- Returns time elapsed between two timestamps in seconds, or infinity if input is invalid.
function echo.elapsed(stamp, now)
    if (type(stamp) ~= 'number') then
        return math.huge;
    end

    if (type(now) ~= 'number') then
        now = os.clock();
    end

    if (now < stamp) then
        return math.huge;
    end

    return now - stamp;
end


-- Strips control codes and ANSI sequences from chat text, returning plain visible text.
function echo.plainText(raw)
    local text = tostring(raw):gsub('[\030\031\127\239].', '');

    text = text:gsub('[\007\010\013]+', ' ');
    text = text:gsub('[^\032-\126]', '');
    text = text:gsub('%s%[%d%d?:%d%d:%d%d%]%s*', ' ');
    text = text:gsub('^%s*%[%d%d?:%d%d:%d%d%]%s*', '');

    return text;
end


-- Sends a command to the chat queue and records it for echo suppression.
function echo.send(command)
    if (type(command) ~= 'string' or command == '') then
        return;
    end

    local at = os.clock();

    sent[command] = at;
    lastSentAt    = at;

    AshitaCore:GetChatManager():QueueCommand(1, command);
end


-- Registers the text_in event handler once. Skips if already installed.
function echo.install()
    if (installed) then
        return;
    end

    installed = true;

    ashita.events.register('text_in', 'echo_text_in', function (e)
        if (e.blocked or e.message == nil) then
            return;
        end

        local line = echo.plainText(e.message);

        line = line:gsub('%s+$', '');

        if (line == '') then
            return;
        end

        local now = os.clock();


        for command, at in pairs(sent) do
            if (echo.elapsed(at, now) > ERROR_WINDOW) then
                sent[command] = nil;
            elseif (#line >= #command and line:sub(-#command) == command) then
                sent[command] = nil;
                e.blocked = true;

                return;
            end
        end


        if (line:find(ERROR_MARK, 1, true) ~= nil and now >= lastSentAt and (now - lastSentAt) <= ERROR_WINDOW) then

            local mode = e.mode or e.mode_modified;

            if (type(mode) == 'number' and PLAYER_CHAT_MODES[bit.band(mode, 0xFF)]) then
                return;
            end

            e.blocked = true;

            return;
        end
    end);
end

echo.SEND_INTERVAL = 1.2;

echo.ZONE_ORDER = {
    'mobpearls',

};


-- Returns the current Ashita player character or nil if unavailable.
function echo.player()
    local ok, player = pcall(function ()
        local memory = AshitaCore:GetMemoryManager();

        if (memory == nil) then
            return nil;
        end

        return memory:GetPlayer();
    end);

    if (not ok) then
        return nil;
    end

    return player;
end


-- Checks if it's safe to send commands (not zoning, player exists).
function echo.canSend()
    local player = echo.player();


    if (player == nil) then
        return false;
    end

    local ok, zoning = pcall(function ()
        return player:GetIsZoning();
    end);

    if (not ok) then
        return false;
    end

    return zoning == 0;
end


-- Returns the zone order index for a given zone name (for retry staggering), or 0 if not found.
function echo.zoneSlot(name)
    for i = 1, #echo.ZONE_ORDER do
        if (echo.ZONE_ORDER[i] == name) then
            return i - 1;
        end
    end

    return 0;
end


-- Updates the wire timestamp (marks a moment when outgoing sending is reset).
function echo.stamp(now)
    if (type(now) ~= 'number') then
        now = os.clock();
    end

    wireAt = now;
end


-- Returns the timestamp of the most recently sent command.
function echo.sentAt()
    return lastSentAt;
end


-- Returns why commands are being held (nil = free, 'zoning' or 'throttle') based on send interval.
function echo.holdReason(interval, now)
    if (not echo.canSend()) then
        return 'zoning';
    end

    if (type(interval) ~= 'number') then
        interval = echo.SEND_INTERVAL;
    end

    if (type(now) ~= 'number') then
        now = os.clock();
    end

    local last = lastSentAt;

    if (wireAt > last) then
        last = wireAt;
    end

    if (echo.elapsed(last, now) < interval) then
        return 'throttle';
    end

    return nil;
end


-- Splits text by a separator character, returning an array of parts. Defaults to '|' if sep is empty.
function echo.split(text, sep)
    local parts = { };

    text = tostring(text);

    if (type(sep) ~= 'string' or sep == '') then
        sep = '|';
    end

    local at = 1;

    while (true) do
        local from, to = text:find(sep, at, true);

        if (from == nil) then
            parts[#parts + 1] = text:sub(at);

            break;
        end

        parts[#parts + 1] = text:sub(at, from - 1);

        at = to + 1;
    end

    if (type(T) == 'function') then
        return T(parts);
    end

    return parts;
end

return echo;
