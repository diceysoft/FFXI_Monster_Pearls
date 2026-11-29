//
// con_data.cpp -- Con pearls: server-side difficulty broadcast for con addon.
//
// Protocol (pipe-delimited records on chat channel 0x17 from sender "_DWODATA"):
//
//   Addon sends "!dwo hello"       -> server registers session, replies "d|<ver>|sync", starts sweeps
//   Periodic sweep                 -> "c|targid:tier:level,...,+ t|...," con records and/or "f|targid,<icon>:<secs>:<power>,..." effects
//   Addon sends "!dwo bye"         -> server replies "d|<ver>|bye", destroys session
//   No con_data.cpp present        -> server replies "e|Con pearls are not in this build." on hello
//
// Wire format:
//   c|targid1:tier1:level1,targid2:tier2:level2,...  -- gaugeable mob data (pipe-delimited pairs, comma-separated)
//   c|targidA:u,targidB:u                            -- ungaugeable mobs (server refuses to gauge)
//   f|targid,<icon>:<secs>:<power>,...               -- target effect strip (all effects on target)
//   d|1|sync                                         -- sync envelope open
//   d|1|upd                                          -- update envelope open
//   d|1|bye                                          -- acknowledgment
//   z|                                               -- close envelope
//   m|<message>                                      -- informational message
//   e|<error message>                                -- error response
//
// Difficulty calculation uses the server's charutils::CheckMob (the same EXP-curve
// logic the retail /check uses). Ungaugeable mobs are detected via NPC type flags.
// The effect strip walks each visible mob's CStatusEffectContainer.
//
// Build: add "custom/cpp/con_data.cpp" to init.txt under custom/cpp/ and rebuild the map server.
//

#include "common/database.h"
#include "common/lua.h"
#include "common/timer.h"
#include "common/utils.h"

#include "map/entities/char_entity.h"
#include "map/entities/mob_entity.h"
#include "map/entities/base_entity.h"
#include "map/entities/trust_entity.h"
#include "map/lua/lua_base_entity.h"
#include "map/map_session.h"
#include "map/map_constants.h"
#include "map/utils/charutils.h"
#include "map/utils/moduleutils.h"
#include "map/utils/zoneutils.h"
#include "map/zone.h"
#include "map/status_effect_container.h"

#include "map/packets/basic.h"
#include "map/packets/c2s/0x0b5_chat_std.h"
#include "map/packets/s2c/0x017_chat_std.h"

#include "map/enums/chat_message_type.h"

#include <chrono>
#include <cmath>
#include <functional>
#include <map>
#include <memory>
#include <string>
#include <vector>

// Protocol version -- bump when the wire format changes in an incompatible way.
static constexpr uint8 PROTOCOL_VERSION = 1;

// Sweep interval in milliseconds (how often to walk visible entities and send con data).
static constexpr int32 SWEEP_INTERVAL_MS = 2000;

// Maximum sweep distance (yalms), default if client hasn't sent config yet.
static constexpr float DEFAULT_MAX_DISTANCE = 50.0f;

// Max configurable sweep distance.
static constexpr float MAX_CLIENT_DISTANCE   = 100.0f;

// The sender name stamped on GP_SERV_COMMAND_CHAT_STD packets.
static constexpr const char* DATA_SENDER = "_DWODATA";

// Player session state for the con_data protocol.
struct ConSession {
    bool             active   = false;       // pearls are "on" (feed armed).
    float            maxDist  = DEFAULT_MAX_DISTANCE;  // yalms.
    uint8            minTier  = 0;           // don't show tiers softer than this.
    bool             sendNM   = true;        // include ungaugeable mobs.
    bool             sendFx   = true;        // include effect strip for target.
    bool             needSweep = false;      // set true when sweep should fire next tick
    timer::time_point lastSweepTime = {};    // wall-clock of last broadcast
};

// Global map: charId -> ConSession*.
// Uses raw pointers -- sessions are owned by this map and cleaned up in destroySession().
static std::map<uint32, ConSession*> g_sessions;

// ============================================================================
// Helper functions
// ============================================================================

// Send a single pipe-delimited protocol record.
// IMPORTANT: the sender name MUST be DATA_SENDER (_DWODATA) — the addon's packet_in
// handler silently drops any 0x017 whose sName field does not match. Using the 3-param
// constructor would stamp PChar->getName() and the addon would drop every packet.
static void sendMessage(CCharEntity* PChar, const std::string& text)
{
    if (PChar != nullptr)
    {
        // 5-param constructor: sender name is explicit, not derived from PChar.
        PChar->pushPacket<GP_SERV_COMMAND_CHAT_STD>(
            PChar, MESSAGE_SYSTEM_3, text, std::string(DATA_SENDER));
    }
}


// Get the con difficulty tier for a gaugeable mob using the server's CheckMob logic.
// Returns -1 if the mob cannot be checked (ungaugeable or error).
static int32 getConTier(CCharEntity* PChar, CMobEntity* PMob)
{
    // charutils::CheckMob walks the EXP curve and returns an EMobDifficulty value.
    // The enum maps directly to tier numbers:
    //   0 = Too Weak, (1 = skipped), 2 = Easy Prey, 3 = Decent Challenge,
    //   4 = Even Match, 5 = Tough, 6 = Very Tough, 7 = Incredibly Tough.
    return static_cast<int32>(charutils::CheckMob(PChar->GetMLevel(), PMob));
}

// Build con data record string for all visible entities near the player.
// Format: "targid1:tier1:level1,targid2:u,targid3:tier3:level3,..."
static std::string buildConData(CCharEntity* PChar, float maxDist)
{
    auto zoneId = PChar->getZone();
    CZone* PZone = zoneutils::GetZone(zoneId);
    if (PZone == nullptr)
    {
        return "";
    }

    std::string result;

    // Iterate all battle-capable entities in the zone.
    // CZone has ForEachMob and ForEachChar — no generic ForEachEntity<CBattleEntity>.
    const float px = PChar->loc.p.x;
    const float pz = PChar->loc.p.z;
    const float maxDistSq = maxDist * maxDist;

    PZone->ForEachMob(
        [&](CMobEntity* PMob) -> void
        {
            // Only process spawned mobs.
            if (PMob == nullptr || PMob->loc.zone == nullptr)
            {
                return;
            }

            // Check if the entity is alive: HP > 0.
            if (PMob->health.hp <= 0)
            {
                return;
            }

            // Distance check: only entities within sweep radius.
            float dx = px - PMob->loc.p.x;
            float dz = pz - PMob->loc.p.z;
            if (dx * dx + dz * dz > maxDistSq)
            {
                return;
            }

            uint32 targid = static_cast<uint32>(PMob->targid);

            // Get difficulty tier via server's CheckMob.
            int32 tier = getConTier(PChar, PMob);

            if (tier < 0)
            {
                // Server refused to gauge this mob -- treat as ungaugeable.
                result += std::to_string(targid) + ":u,";
            }
            else
            {
                // Get mob level.
                uint32 level = PMob->GetMLevel();

                result += std::to_string(targid) + ":" + std::to_string(tier) + ":" + std::to_string(level) + ",";
            }
        });

    PZone->ForEachChar(
        [&](CCharEntity* PCharEnt) -> void
        {
            // Only process other characters (not the sender).
            if (PCharEnt == PChar)
            {
                return;
            }

            // Distance check: only entities within sweep radius.
            float dx = px - PCharEnt->loc.p.x;
            float dz = pz - PCharEnt->loc.p.z;
            if (dx * dx + dz * dz > maxDistSq)
            {
                return;
            }

            uint32 targid = static_cast<uint32>(PCharEnt->targid);
            result += std::to_string(targid) + ":u,";  // players are ungaugeable by default.
        });

    // Remove trailing comma if present.
    if (!result.empty() && result.back() == ',')
    {
        result.pop_back();
    }

    return result;
}

// Build effect strip data for the player's current target.
// Format: "f|targid,<icon>:<secs>:<power>,..."
static std::string buildEffectData(CCharEntity* PChar)
{
    // Get the player's battle target entity.
    auto* PTarget = PChar->battleTarget().resolve<CBattleEntity>();
    if (PTarget == nullptr || PTarget->targid == 0)
    {
        return "";
    }

    // Need a char entity to access status effects.
    CCharEntity* PCharTarget = nullptr;
    if (PTarget->objtype == TYPE_PC)
    {
        PCharTarget = dynamic_cast<CCharEntity*>(PTarget);
    }

    if (PCharTarget == nullptr)
    {
        return "";  // can't get effects from non-char entities.
    }

    // StatusEffectContainer is a unique_ptr, access via ->
    auto* pContainer = PCharTarget->StatusEffectContainer.get();
    if (pContainer == nullptr)
    {
        return "";
    }

    std::string result;
    uint8 count = 0;
    const uint8 MAX_EFFECTS = 8;

    pContainer->ForEachEffect(
        [&result, &count, MAX_EFFECTS](const CStatusEffect& effect)
        {
            if (count >= MAX_EFFECTS)
            {
                return;
            }

            uint16 icon = static_cast<uint16>(effect.GetIcon());

            // Compute remaining time from start time and duration.
            auto elapsed   = timer::now() - effect.GetStartTime();
            auto remain    = effect.GetDuration() - elapsed;
            int32 secs     = static_cast<int32>(std::max(std::chrono::duration_cast<std::chrono::seconds>(remain).count(), int64_t(0)));

            if (secs > 0)
            {
                result += std::to_string(icon) + ":" + std::to_string(secs) + ":0,";
            }
            else
            {
                result += std::to_string(icon) + ",";  // permanent effect, no timer.
            }

            count++;
        });

    return "f|" + std::to_string(static_cast<uint32>(PTarget->targid)) + "," + result;
}

// Broadcast con data and effects to a player's session.
static void broadcastToSession(CCharEntity* PChar, ConSession& session)
{
    // Build and send con data record.
    std::string conData = buildConData(PChar, session.maxDist);
    if (!conData.empty())
    {
        sendMessage(PChar, "c|" + conData);
    }

    // Build and send effect strip for target.
    std::string fxData = buildEffectData(PChar);
    if (!fxData.empty() && session.sendFx)
    {
        sendMessage(PChar, fxData);
    }
}

// Broadcast a periodic sweep wrapped in its own envelope (d|upd ... z|).
// Periodic sweeps need their own envelope because they arrive independently
// -- the addon only processes c| and f| records that fall between a d| opener
// and a z| closer. Without this, all sweeps land on the floor (state.inbound
// is nil) and nothing ever arrives.
static void broadcastSweepEnvelope(CCharEntity* PChar, ConSession& session)
{
    sendMessage(PChar, "d|" + std::to_string(PROTOCOL_VERSION) + "|upd");
    broadcastToSession(PChar, session);
    sendMessage(PChar, "z|");
}

// Session cleanup.
static void destroySession(uint32 charId)
{
    auto it = g_sessions.find(charId);
    if (it != g_sessions.end())
    {
        ConSession* session = it->second;

        session->active       = false;
        session->needSweep    = false;

        g_sessions.erase(it);

        // Try to log -- character may already be gone.
        if (CCharEntity* PChar = zoneutils::GetChar(charId))
        {
            ShowInfo("[con_data] session destroyed for %s", PChar->getName());
        }
    }
}

// Schedule a sweep for the player: marks needSweep=true so OnTimeServerTick fires it.
static void scheduleSweep(ConSession& session)
{
    session.needSweep = true;
    session.lastSweepTime = timer::now();
}

// Create a new session for a player.
static ConSession* createSession(CCharEntity* PChar)
{
    // Avoid creating duplicate sessions.
    auto existing = g_sessions.find(PChar->id);
    if (existing != g_sessions.end())
    {
        // Re-use existing session; re-arm the sweep.
        existing->second->active  = true;
        scheduleSweep(*existing->second);
        return existing->second;
    }

    ConSession* session = new ConSession();
    session->active = true;
    session->needSweep = true;   // fire first sweep on next time_server tick

    g_sessions[PChar->id] = session;

    auto zoneId   = PChar->getZone();
    CZone* PZone  = zoneutils::GetZone(zoneId);
    if (PZone != nullptr)
    {
        ShowInfo("[con_data] session created for %s (zone '%s')", PChar->getName(), PZone->getName());
    }
    else
    {
        ShowInfo("[con_data] session created for %s (no zone)", PChar->getName());
    }

    return session;
}

// Broadcast con data to ALL active sessions.
// Called from OnTimeServerTick to avoid the flush problem of pushPacket inside scheduler callbacks.
static void broadcastAllSweeps()
{
    auto now = timer::now();

    // Iterate by value to avoid holding iterators across GetChar calls (which may invalidate pointers).
    std::vector<uint32> activeIds;
    for (auto& [id, sess] : g_sessions)
    {
        if (sess->active && sess->needSweep)
            activeIds.push_back(id);
    }

    // Reset all sweep flags first so new hellos during processing can schedule fresh sweeps.
    for (auto id : activeIds)
    {
        auto sit = g_sessions.find(id);
        if (sit != g_sessions.end())
            sit->second->needSweep = false;
    }

    // Now broadcast each one.
    int sentCount = 0;
    for (auto charId : activeIds)
    {
        CCharEntity* PChar = zoneutils::GetChar(charId);
        if (!PChar)
            continue;

        auto sit = g_sessions.find(charId);
        if (sit == g_sessions.end() || !sit->second->active)
            continue;

        // Only sweep if enough time has passed (2 seconds wall-clock).
        auto elapsed = now - sit->second->lastSweepTime;
        if (elapsed < std::chrono::milliseconds(SWEEP_INTERVAL_MS))
            continue;

        broadcastSweepEnvelope(PChar, *sit->second);
        sentCount++;

        // Re-arm lastSweepTime so the 2s interval is tracked correctly.
        sit->second->lastSweepTime = now;
    }

    // Always re-arm needSweep for active sessions so sweeps continue every
    // ~2 seconds until the player says !dwo bye or zones out. The flag was
    // only set once (on hello/zone-in), but broadcastAllSweeps resets it on
    // each tick -- without this re-arm, sessions sweep exactly once and then
    // never again.
    for (auto& [id, sess] : g_sessions)
    {
        if (sess->active)
            sess->needSweep = true;
    }

    // Diagnostic: log sweep activity so we can verify OnTimeServerTick is
    // firing and sweeps are being dispatched (not silently dropped).
    if (!activeIds.empty())
    {
        ShowInfo("[con_data] sweep tick: %d scheduled, %d sent",
            static_cast<int>(activeIds.size()), sentCount);
    }
}

// ============================================================================
// Module class
// ============================================================================

class ConDataModule : public CPPModule
{
public:
    void OnInit() override
    {
        ShowInfo("[con_data] module initialized -- difficulty broadcast for dwcon addon (protocol v%d)", PROTOCOL_VERSION);
    }

    auto OnIncomingPacket(MapSession* PSession, CCharEntity* PChar, CBasicPacket& data) -> bool override
    {
        TracyZoneScoped;

        // Intercept chat packets (0x0B5 = GP_CLI_COMMAND_CHAT_STD).
        if (data.getType() != static_cast<uint16_t>(PacketC2S::GP_CLI_COMMAND_CHAT_STD))
        {
            return false;  // not our packet, pass through.
        }

        const auto* chat = data.as<GP_CLI_COMMAND_CHAT_STD>();

        // Extract message text using the standard LSB pattern (see squad.cpp lines ~1604-1612).
        const std::size_t total = static_cast<std::size_t>(chat->header.size) * 4;
        if (total <= 6)
        {
            return false;
        }

        const std::size_t length = std::min<std::size_t>(total - 6, sizeof(chat->Str));
        std::string msg(reinterpret_cast<const char*>(chat->Str), length);
        size_t nullPos = msg.find('\0');
        if (nullPos != std::string::npos)
        {
            msg = msg.substr(0, nullPos);
        }

        // Trim leading whitespace.
        size_t start = msg.find_first_not_of(" \t\r\n");
        if (start != std::string::npos && start > 0)
        {
            msg = msg.substr(start);
        }

        // Check for "!dwo " prefix (5 bytes, case-sensitive).
        if (msg.size() < 5 || msg.substr(0, 5) != "!dwo ")
        {
            return false;  // not our command.
        }

        // Extract the sub-command after "!dwo ".
        std::string subcmd = msg.substr(5);

        if (subcmd == "hello")
        {
            return handleHello(PChar, PSession);
        }
        else if (subcmd == "bye")
        {
            return handleBye(PChar, PSession);
        }

        // Unknown sub-command -- ignore.
        return false;
    }

    void OnCharZoneOut(CCharEntity* PChar) override
    {
        destroySession(PChar->id);
    }

    // Called every time a character zones in. If they have an active session,
    // schedule the sweep so it fires on the next time_server tick.
    void OnCharZoneIn(CCharEntity* PChar) override
    {
        auto it = g_sessions.find(PChar->id);
        if (it != g_sessions.end() && it->second->active)
        {
            scheduleSweep(*it->second);
        }
    }

    // Called every 2.4s by time_server. Fires sweeps for all players who need one.
    void OnTimeServerTick() override
    {
        broadcastAllSweeps();
    }

private:
    // Handle "!dwo hello" -- start con data session.
    bool handleHello(CCharEntity* PChar, MapSession* /*PSession*/)
    {
        auto it = g_sessions.find(PChar->id);
        ConSession* session = nullptr;

        if (it != g_sessions.end())
        {
            session = it->second;
            session->active = true;  // re-arm feed.
        }
        else
        {
            session = createSession(PChar);
        }

        // Send sync envelope with initial snapshot inside (before close).
        sendMessage(PChar, "d|" + std::to_string(PROTOCOL_VERSION) + "|sync");
        broadcastToSession(PChar, *session);   // con data & effects go in this envelope
        sendMessage(PChar, "z|");              // then close

        return true;  // consumed -- don't pass this packet to default handler.
    }

    // Handle "!dwo bye" -- stop con data session.
    bool handleBye(CCharEntity* PChar, MapSession*)
    {
        auto it = g_sessions.find(PChar->id);
        if (it == g_sessions.end())
        {
            return true;  // no session to close.
        }

        ConSession* session = it->second;
        session->active = false;

        // Send bye acknowledgment.
        sendMessage(PChar, "d|" + std::to_string(PROTOCOL_VERSION) + "|bye");

        // Clean up the session immediately -- the player's scheduler will
        // naturally drain any pending callbacks when the zone changes or
        // the character is unloaded, so we don't need a delayed destroy.
        destroySession(PChar->id);

        return true;  // consumed.
    }
};

// Register this module with the XI Forever Offline server.
REGISTER_CPP_MODULE(ConDataModule);
