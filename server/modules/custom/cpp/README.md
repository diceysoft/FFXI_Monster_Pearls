# con_data.cpp - Con Pearls Difficulty Broadcast Module

This server-side module broadcasts `/check` difficulty tier and level data to clients running the "dwcon" MobPearls addon. It enables the client to draw colored "pearl" indicators above nearby enemies showing how difficult they are to kill.

## How It Works

1. **On Client Hello**: Player types `!dwo hello` (sent via `/sq` chat)
   - Server registers a session for that player character
   - Sends initial sync envelope with current mob difficulty data
   
2. **Periodic Sweeps**: Every 2 seconds, the server:
   - Scans all visible mobs within distance (default 50 yalms)
   - Calculates difficulty tier using `charutils::CheckMob` (same EXP-curve as retail `/check`)
   - Sends pipe-delimited records via chat channel 0x17 from sender "_DWODATA"

3. **On Client Goodbye**: Player types `!dwo bye`
   - Server acknowledges and immediately destroys session
   - Stops all future broadcasts for that character

## Protocol Format

All data is sent as chat messages (packet 0x017 = GP_SERV_COMMAND_CHAT_STD) with sender "_DWODATA":

### Record Types

| Prefix | Format | Description |
|--------|--------|-------------|
| `c|` | `targid:tier:level,targid2:tier3:level2,...` | Gaugeable mob data (pipe-delimited pairs, comma-separated) |
| `f|` | `targid,<icon>:<secs>:0,...` | Effect strip for target's status effects |
| `d|ver|sync` | Sync envelope open with initial snapshot inside |
| `d|ver|upd` | Update envelope open (for future use) |
| `d|ver|bye` | Bye acknowledgment before session cleanup |
| `z|` | Envelope closer (required for protocol parsing) |

### Difficulty Tiers (matching addon colors)

- 0 = Too Weak (TW, grey)
- 2 = Easy Prey (EP, green)  
- 3 = Decent Challenge (DC, yellow)
- 4 = Even Match (EM, orange)
- 5 = Tough (T, red)
- 6 = Very Tough (VT, purple)
- 7 = Incredibly Tough (IT, dark violet)
- `u` = Ungaugeable (??, silver) - NPCs, BNM, notorious monsters

## Configuration

```cpp
// Sweep interval in milliseconds
constexpr int32 SWEEP_INTERVAL_MS = 2000;

// Maximum sweep distance (default if client hasn't sent config yet)
constexpr float DEFAULT_MAX_DISTANCE = 50.0f;

// Maximum configurable distance (client can request up to this)
constexpr float MAX_CLIENT_DISTANCE = 100.0f;
```

## Implementation Details

### Sessions

- Stored in `g_sessions` map: `charId -> ConSession*`
- Uses raw pointers (sessions owned by map, cleaned in `destroySession()`)
- Each session tracks:
  - `active` - whether broadcast is armed
  - `maxDist` - sweep distance (default 50 yalms)
  - `minTier` - minimum tier to show (filter threshold)
  - `sendNM` - include ungaugeable mobs
  - `sendFx` - include effect strip for target
  - `lastSweepTime` - wall-clock of last broadcast

### Broadcast Timing

- Fires via `OnTimeServerTick()` (every 2.4s from time_server)
- Only broadcasts if 2 seconds have passed since last sweep
- Re-arms `needSweep` flag after each broadcast so sessions continue until player says bye or zones out

### Effect Strip

For the player's current battle target, walks `CStatusEffectContainer` to collect:
- Status effect icon ID
- Remaining time in seconds (or 0 for permanent)
- Effect power value (unused by client currently)

Only sends first 8 effects per mob.

## Build Instructions

1. Copy `con_data.cpp` to your server's build directory
2. Add `"custom/cpp/con_data.cpp"` to `init.txt` under `custom/cpp/`
3. Rebuild the map server
4. Server will log `[con_data] module initialized` on startup

## Notes

- Module uses TracyZoneScoped for profiling (Tracy debugger support)
- Logs diagnostic messages when sessions are created/destroyed/swept
- Handles concurrent zone-ins correctly (schedules sweep on next tick)
- Safe re-entry: copies session IDs to vector before iterating
