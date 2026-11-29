# MobPearls Addon - Function Summary

This document provides a summary of each function in `mobpearls.lua`, explaining what it does with the function name and line number listed above.

---

## Core Functions

### Line 31: `device()`
Returns the D3D8 device, caching it for subsequent calls to avoid repeated acquisition overhead.

### Line 40: `DATA_SENDER = '_DWODATA'`
Constant defining the data sender identifier used to filter incoming protocol packets.

### Line 60: `MAX_ENTITY_INDEX = 0x8FF`
Maximum entity/targid index constant for entity identification.

### Line 114: `sanitize()`
Validates and sanitizes all configuration values, ensuring they fall within acceptable ranges and reset invalid values to their shipped defaults. Handles integer conversion, font validation, pearl text validation, and tier floor validation.

### Line 241: `okLoad, loaded = pcall(settings.load, defaultConfig)`
Attempts to load persisted settings from disk. If successful and the loaded config is valid, it replaces the default config with the loaded one.

### Line 248: `okSanitize, migratedOnLoad = pcall(sanitize)`
Runs sanitization on the loaded config to ensure consistency and triggers a save if migration occurred.

### Line 275: `refreshUi()`
Synchronizes the UI state wrapper table (`ui`) with the current configuration values for all toggles and sliders. Also calculates `labelMode` based on which label features are enabled (tiers and/or levels).

### Line 300: `commit(deferSave)`
Copies updated values from the UI state back to the main config, runs sanitization, refreshes UI state, and optionally sets up a deferred save. Used after UI changes to persist settings.

### Line 327: `settings.register('mobpearls_settings_update', ...)`
Registers a callback that updates the config when settings are received from external sync (e.g., from other clients or launcher). Calls sanitization and refresh on update.

### Line 342: `state = { ... }`
Defines the global state table tracking connection sync status, entity gauging data, message notifications, retry states, and window open/closed state.

---

## Font Loading Functions

### Line 397: `fontCache = { }`
Table used to cache loaded font handles keyed by font filename, avoiding repeated font load attempts.

### Line 403-416: Preloading custom fonts (for-loop)
For each custom font file, it loads the font at base size 20px and caches the handle on success or marks `nil` on failure to prevent retry loops.

### Line 419: `pushFont()`
Pushes a custom font from the cache if one is selected in config; returns empty string for default font which requires no push.

### Line 437: `popFont(token)`
Pops the previously pushed custom font and restores to default, handling only the non-default case explicitly.

---

## Census and Queue Functions

### Line 444: `census = { u = 0 }`
Table counting beads per difficulty tier drawn on screen, initialized with a placeholder for ungaugeable mobs.

### Line 450: `clearCensus()`
Resets all census counters to zero, used at the start of each frame to ensure accurate on-screen counts.

### Line 463: `issue(command)`
Adds a protocol command (`!dwo hello` or `!dwo bye`) to a queue if it's not already present, preventing duplicates.

### Line 474: `dropQueued(command)`
Removes a specific queued command from the queue by searching and deleting all matching entries (for cleanup).

### Line 482: `pumpQueue()`
Processes the outgoing message queue with rate limiting (1.2s interval between sends), sending messages via echo.send if the interval has elapsed.

---

## Connection Protocol Functions

### Line 504: `hello()`
Sends a "hello" packet to start sync negotiation, first dropping any "bye" packets in the queue. Used when pearls are turned on or after zoning.

### Line 511: `goodbye()`
Cleans up state for shutdown: clears connection data, resets flags, and sends "bye" if a prior sync occurred (to tell server to stop sending updates).

### Line 533: `syncPearlSwitch(was)`
Called when pearl toggle changes. Returns `'hello'` to start sync, `'bye'` to stop it, or `nil` if no action needed (e.g., protocol already refused). Handles the transition between connected and disconnected states.

### Line 556: `setPearls(on)`
UI handler for the pearls toggle. Updates config and UI state, then calls `syncPearlSwitch` to handle connection handshake.

---

## Utility Functions

### Line 567: `split(text, sep)`
Splits a delimited string (typically comma or colon-separated) into an array of parts, ignoring empty trailing segments after the delimiter.

### Line 578: `printable(text, limit)`
Converts text to string and escapes non-ASCII characters to `?`, truncating to the given limit with `...` suffix if needed. Used for displaying messages safely.

### Line 591: `warnBadPair(entry)`
Warns once about malformed con records (e.g., invalid tier/level) that couldn't be parsed, then ignores subsequent bad entries silently.

### Line 603: `whole(text, low, high)`
Parses text as an integer and validates it's a whole number within range, returning `nil` if validation fails. Used for parsing protocol data reliably.

### Line 614: `applyPairs(packed, into)`
Parses a con record entry (targid:tier:level), populating the target table with gauge status, tier, and level. Handles ungaugeable records marked as `'u'`. Warns on malformed data once.

### Line 647: `applyEffects(packed, into)`
Parses an effects record for a targid, extracting icon IDs, duration in seconds, and power values. Stores parsed effects with expiration time in the target table. Handles permanent effects (zero seconds) without deadline. Warns once on malformed data.

---

## Protocol Packet Handlers

### Line 701: `handleRecord(line)`
Parses incoming con protocol records by splitting on `|`. Handles envelope headers (`d` for protocol version, type), messages (`m`, `e`), zone sync markers (`z`), and entity records (`c`). Validates version, processes sync envelopes, and reports errors once.

### Line 832: `mobpearls_packet_in` (registered ashita event)
Filters incoming packet ID 0x0017 (con protocol packets). Extracts the sender name and message payload. Blocks the packet after processing and passes it to `handleRecord`. Reports parse errors once if they occur.

### Line 858: `mobpearls_zonein` (registered ashita event)
Reset state table when player zones in, clearing sync state and retry counters. Resets all tracked data structures for a fresh start in the new zone.

### Line 881: `mobpearls_packet_out` (registered ashita event)
Intercepts outgoing packets (ID 0x00B5) containing `!dwo` commands, resetting the send timer after valid commands to prevent rate limiting issues.

---

## Color and Rendering Helpers

### Line 894: `packColor(r, g, b, a)`
Converts RGBA values into a single integer color value using direct bit arithmetic for D3D8's expected format.

### Line 898: `alphaByte(alpha)`
Converts float alpha (0-1) to an 8-bit integer clamped to valid range, used throughout rendering functions.

### Line 914: `prepare(entry)`
Precomputes RGB and rim color values for difficulty tier entries, converting them to D3D8's packed format. Called once during init for all TIERS and UNKNOWN.

### Line 931: `withAlpha(rgb, alpha)`
Adds transparency to a packed RGB value by multiplying high byte with alphaByte, used for distance-fading pearls.

### Line 935: `transform(x, y, z, w, m)`
Applies a matrix transformation to coordinates using hardcoded indices from D3D8 matrix structure. A utility wrapper for transform application.

### Line 942: `worldToScreen(wx, wy, wz, view, projection, width, height)`
Converts world-space coordinates (X,Y,Z) to screen-space (x,y) pixel coordinates using view and projection matrices. Returns `nil` if the point is behind the camera or near-parallel to it.

### Line 957: `drawPearl(dl, x, y, radius, entry, alpha)`
Draws a filled pearl circle with rim, then adds a white specular highlight dot offset from top-left to simulate a 3D bead effect. Uses semi-transparent colors for distance fading.

---

## Label Rendering Functions

### Line 66: `ICON_FILLER = 255`
Constant used as placeholder for invalid/empty icon slots in the effects list (no texture fetch needed).

### Line 668: `labelFor(con, entry)`
Builds the pearl label string by concatenating tier letters (if enabled) and level (`Lv.X`) or `?` if ungaugeable.

### Line 984: `measuredLabel(con, entry)`
Lazily computes text size for labels to minimize repeated ImGui calls. Handles custom cycling text mode with particle ID tracking, otherwise computes label based on tier/level configuration and caches the measured width and height.

---

## Entity Drawing Function

### Line 1031: `drawOne(dl, entity, idx, con)`
Main draw pass for a single mob entity. Checks render flags (`0x200` for visible, `0x4000` for active), spawn flags (`0x10` for non-player), and HP percent (>0). Converts position to screen space with distance fading. Draws pearl using specified radius (scaled 1.4x for target), applies alpha fade based on distance ratio, draws rim, specular highlight, optional mob name, tier/level label if enabled. Increments census counter. Uses cached label measurements when possible.

---

## Main Drawing Functions

### Line 1028: `frame = { }`
Per-frame state object storing viewport, projection, dimensions, target index, and various config values that vary between draws.

### Line 1134: `drawPearls()`
Main draw pass for all enemy pearls. Clears census counters first. Retrieves D3D device, viewport, view/projection matrices from graphics pipeline. Gets entity system from Ashita memory manager. Extracts target index if active targeting exists. Sets frame state and draws each gauged mob via `drawOne`. Filters by minTier threshold and max draw distance squared comparison.

---

## Effect Icon Handling Functions

### Line 1205: Pre-initialization of fx tables
Tables for caching effect textures and handles to avoid repeated texture loads from D3D resources.

### Line 1209: `statusIconHandle(iconId)`
Lazily loads status icon textures from Ashita's resource manager, converting icon bitmap data into a D3D8 texture handle. Caches loaded handles keyed by icon ID. Returns `nil` for invalid or failed loads (filler icons or out-of-range IDs).

### Line 1260: `releaseIcons()`
Cleans up all cached effect textures and handles, allowing garbage collection to free memory. Called on addon unload.

### Line 1268: `statusName(iconId)`
Caches the human-readable name for each status icon by querying Ashita's resource manager's string table. Falls back to `#N` format if parsing fails or returns empty.

---

## Effect Display Functions

### Line 1282: `fxRemaining(effect)`
Computes remaining duration of an effect by comparing its end timestamp to current time. Returns `nil` for effects without timer (permanent effects).

### Line 1290: `fxClock(effect, bare)`
Formats effect countdown time into human-readable string. Handles hour (`%dh`), minute (`%dm`), and second (`%ds`) formats. Uses `bare=true` for under-icon display (single `%d`), otherwise includes units. Returns empty string if effect has expired or lacks timer.

### Line 1309: `fxTooltip(effect)`
Builds the full tooltip content for hoverable effects: icon name, remaining time in compact format (hours/minutes/seconds with leading zeros), and power value if applicable.

---

## Mouse Hover Functions

### Line 1335: `HOVER_IDLE = 4`
Idle timeout in seconds after which mouse position is reset to trigger fresh hover calculations.

### Line 1337: `mouse = { ... }`
Tracks recent mouse position and timestamp for debouncing hover events, preventing repeated hover callbacks on high-refresh-rate input.

### Line 1340: `armHover()`
Updates internal hover tracking state with current mouse position if it has moved since last check or idle timeout expired. Resets to nil coordinates to force recalculation if needed.

### Line 1365: `hoverCell(x, y, w, h, effect)`
Checks if the current hovering cursor (debounced) is inside a cell bounding box, and if so, arms tooltip display with the effect's formatted tooltip via ImGui.

---

## Effect Strip Drawing Functions

### Line 1378: SHADOW and theme helper colors
Defines shadow color for text depth effect and utility function for packing RGBA theme colors with alpha.

### Line 1406-1407: FX_TEXT_GAP, FX_SOON constants
Used in compact layout for spacing between elements and determining when to highlight expiring effects.

### Line 1380: `themeU32(color, alpha)`
Wraps theme color values into RGBA integer format with optional alpha blending.

### Line 1409: `compactBody(list, dl)`
Draws effects in compact grid layout, arranging icons and timers in rows/wrapped layout based on per-row config. Handles icon texture display or fallback to name-only tiles. Shows timer under icon (or beside if TIMER_BESIDE), names on hover or always depending on config.

### Line 1509: `classicBody(list)`
Draws effects in classic single-row layout with icon/name and timer (beside) in one row. Used when fxLayout is set to CLASSIC. Simpler layout without wrapping logic.

### Line 1550: `stripBody(list, dl)`
Selects the appropriate layout renderer based on config.fxLayout. Handles font scale adjustments before calling the selected body renderer. Returns early if no effects or pearls are enabled.

### Line 1560: `drawEffectStrip()`
Main entry point for drawing the effect status strip in the corner of screen. Retrieves target, extracts its effects from state, checks viewport, positions window at configured screen coordinate (fractional X/Y). Creates ImGui window with appropriate flags based on background config. Handles font push/pop around rendering. Wraps renderer in pcall to catch and report errors without breaking pearl display.

---

## Configuration UI Functions

### Line 1656: `TIPS = { ... }`
Table of help texts for each setting, used for tooltips when hovering controls in the config window.

### Line 1683-1717: Legend rendering functions
`LEGEND_RADIUS`, `censusColumn()`, and `legendRow()` handle drawing the color legend with bead previews and count displays. Calculate column widths based on longest tier label to align items properly.

### Line 1740-1764: Status lines
`statusText`, `statusLine()`, and `snapshotText`, `snapshotAge()` provide running status messages shown at top of config window (gauged vs on-screen enemies, snapshot age).

### Line 1766: `tierFloorPreview()`
Returns a human-readable label for the tier floor dropdown showing "Everything" or "<TierName> and up".

### Line 1776: `tip(key)`
Helper that checks for hover over help text and displays the corresponding tooltip from TIPS table.

### Line 1782: `section(label, key)`
Creates a collapsible header in ImGui UI. Toggles open/closed state based on config flag, persisting the open state in config so UI reflects user preference. Returns current open state for downstream checks.

### Line 1813: `pick(label, key, choices)`
Creates a combo box (dropdown) with preview showing currently selected value and tooltips shown via tip(key). Updates config when a selection is made.

### Line 1841: `renderWindow()`
Main function for rendering the settings window content. Displays connection status message if not synced yet, otherwise shows gauged/on-screen counts. Contains all UI controls grouped by collapsible sections (Pearl settings, Legend). Handles font combo dropdown with available fonts. Slider controls for pearl size, height, max distance, and tier floor combo. Button controls for refresh/sync and reset to defaults. Shows timestamp of last snapshot or status messages when not synced or refused.

---

## D3D Present Handler

### Line 2058: `mobpearls_present` (registered ashita event)
Runs each frame during rendering. Handles zone-in hello retry logic: schedules sync attempt if timed out, tries to send hello on next zone if player is zoning (to avoid sending during actual zone), retries after stagger interval or fails after max tries giving up and updating state. Calls `pumpQueue()` for outgoing messages. Pushes/pops font for UI text that may appear at render time. Invokes pearl drawing via pcall to catch draw errors. Invokes effect strip rendering via pcall. Handles config window visibility, rendering the settings window when open. Wraps in pcall and reports errors once if they occur on this frame.

---

## Window Handlers

### Line 2157: `openWindow()`
Called when user opens config window. Sets window visible flag and triggers sync hello if pearls are enabled but not yet synced (asks server for fresh data).

### Line 2166: `closeWindow()`
Closes the config window by setting visible flag to false.

---

## Command Handler

### Line 2171: `mobpearls_command` (registered ashita event)
Handles `/mobpearls` and `/mobp` console commands with subcommands: `on`, `off`, `help`, `refresh`, `open`, `close`. Provides help text on usage. Validates arguments and reports errors if unrecognized command is provided. Handles protocol refused state when responding to commands.

---

## Lifecycle Handlers

### Line 2261: `mobpearls_load` (registered ashita event)
Runs when addon loads. If pearls are enabled, sends initial hello packet. Prints welcome message.

### Line 2269: `mobpearls_unload` (registered ashita event)
Runs when addon unloads. Saves pending settings if deferred save pending. Sends goodbye to server if sync occurred and pearls were on. Releases cached icon textures.

---

This documentation covers all functions in mobpearls.lua with their purpose and location.
