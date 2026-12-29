#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>

// Optional SourceBans++ native (sbpp_main.smx) — declared directly so the plugin
// compiles cleanly without requiring sourcebanspp.inc at build time.
native void SBPP_BanPlayer(int iAdmin, int iTarget, int iTime, const char[] sReason);

#define PLUGIN_VERSION "1.0.0"

public Plugin myinfo =
{
    name        = "INS:MIC Player Votes",
    author      = "",
    description = "Player voting system (!vote) for Insurgency: MIC — Kick, InsBots Difficulty, and Immediate Map Change.",
    version     = PLUGIN_VERSION,
    url         = ""
};

enum VoteType
{
    VoteType_None = 0,
    VoteType_Kick,
    VoteType_Difficulty,
    VoteType_Map
};

static const char g_sDifficultyKeys[4][] = { "easy", "normal", "hard", "hell" };
static const char g_sDifficultyPhraseKeys[4][] = {
    "Difficulty Easy",
    "Difficulty Normal",
    "Difficulty Hard",
    "Difficulty Hell"
};

// ConVars
ConVar g_cvEnabled;
ConVar g_cvDuration;
ConVar g_cvRatio;
ConVar g_cvKickRatio;
ConVar g_cvMinTurnout;
ConVar g_cvNonVoteAsNo;
ConVar g_cvCooldown;
ConVar g_cvFailCooldown;
ConVar g_cvKickTargetCooldown;
ConVar g_cvMapDelay;
ConVar g_cvMapChangeDelay;
ConVar g_cvKickMinHumans;
ConVar g_cvKickTeamOnly;
ConVar g_cvBanTime;
ConVar g_cvBanSourceBans;

// Map list cache
ArrayList g_hMapList = null;
int       g_iMapListSerial = -1;

// Cooldowns & timers (monotonic GetEngineTime() seconds)
float     g_flMapStartTime = 0.0;
float     g_flGlobalCooldownUntil = 0.0;
StringMap g_hCallerFailCooldown = null;
StringMap g_hTargetKickCooldown = null;
Handle    g_hMapChangeTimer = null;
char      g_sPendingMap[PLATFORM_MAX_PATH];

enum VoteChoice
{
    VoteChoice_None = 0,
    VoteChoice_Yes,
    VoteChoice_No
};

#define VOTE_RESULT_DISPLAY_TIME 3

// Active vote context
VoteType   g_eActiveVote = VoteType_None;
int        g_iVoteCallerUserId = 0;
char       g_sVoteCallerKey[64];
char       g_sVoteCallerName[MAX_NAME_LENGTH];
int        g_iVoteTargetUserId = 0;
char       g_sVoteTargetName[MAX_NAME_LENGTH];
char       g_sVoteTargetAuth[64];
char       g_sVoteTargetIP[64];
char       g_sVoteTargetKey[64];
char       g_sVoteValue[PLATFORM_MAX_PATH]; // difficulty key or map name

// Live panel vote tracking
Handle     g_hVoteTimer = null;
float      g_flVoteEndTime = 0.0;
int        g_iEligibleCount = 0;
int        g_iYesVotes = 0;
int        g_iNoVotes = 0;
bool       g_bClientEligible[MAXPLAYERS + 1];
VoteChoice g_eClientVote[MAXPLAYERS + 1];
bool       g_bClientPanelOpen[MAXPLAYERS + 1];
bool       g_bClientDismissed[MAXPLAYERS + 1];
bool       g_bRedrawingVotePanel = false;
bool       g_bRedrawPending = false;

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
    MarkNativeAsOptional("SBPP_BanPlayer");
    return APLRes_Success;
}

public void OnPluginStart()
{
    LoadTranslations("ins_votes.phrases");

    g_cvEnabled            = CreateConVar("sm_insvote_enabled",              "1",    "Enable or disable !vote (1 = enabled, 0 = disabled)", FCVAR_NOTIFY, true, 0.0, true, 1.0);
    g_cvDuration           = CreateConVar("sm_insvote_duration",             "20",   "Vote duration in seconds", _, true, 5.0, true, 120.0);
    g_cvRatio              = CreateConVar("sm_insvote_ratio",                "0.60", "Minimum Yes fraction of votes for Difficulty and Map votes", _, true, 0.01, true, 1.0);
    g_cvKickRatio          = CreateConVar("sm_insvote_kick_ratio",           "0.65", "Minimum Yes fraction of votes for Kick votes", _, true, 0.01, true, 1.0);
    g_cvMinTurnout         = CreateConVar("sm_insvote_min_turnout",          "0.50", "Minimum fraction of eligible human voters who must cast a vote (when nonvote_as_no is off for that vote)", _, true, 0.0, true, 1.0);
    g_cvNonVoteAsNo        = CreateConVar("sm_insvote_nonvote_as_no",        "1",    "Count eligible players who did not vote as No (0 = off, 1 = kick votes only, 2 = all votes)", _, true, 0.0, true, 2.0);
    g_cvCooldown           = CreateConVar("sm_insvote_cooldown",             "45",   "Global cooldown in seconds after any vote ends", _, true, 0.0, true, 600.0);
    g_cvFailCooldown       = CreateConVar("sm_insvote_fail_cooldown",        "120",  "Per-caller cooldown in seconds after initiating a failed vote", _, true, 0.0, true, 1800.0);
    g_cvKickTargetCooldown = CreateConVar("sm_insvote_kick_target_cooldown", "180",  "Per-target cooldown in seconds after a failed kick vote", _, true, 0.0, true, 1800.0);
    g_cvMapDelay           = CreateConVar("sm_insvote_map_delay",            "60",   "Grace period in seconds after map start before map votes are allowed", _, true, 0.0, true, 600.0);
    g_cvMapChangeDelay     = CreateConVar("sm_insvote_map_change_delay",     "3.0",  "Delay in seconds before ForceChangeLevel after a map vote passes", _, true, 0.0, true, 15.0);
    g_cvKickMinHumans      = CreateConVar("sm_insvote_kick_min_humans",      "3",    "Minimum eligible human players required to start a kick vote", _, true, 2.0, true, 64.0);
    g_cvKickTeamOnly       = CreateConVar("sm_insvote_kick_teamonly",        "0",    "0 = all human players vote on kicks, 1 = target's team only", _, true, 0.0, true, 1.0);
    g_cvBanTime            = CreateConVar("sm_insvote_ban_time",             "30",   "Temporary ban duration in minutes when a kick vote passes (0 = kick only)", _, true, 0.0, true, 1440.0);
    g_cvBanSourceBans      = CreateConVar("sm_insvote_ban_sourcebans",       "1",    "1 = use SourceBans++ (SBPP_BanPlayer / sm_addban) when loaded for network-wide bans, 0 = local server ban only", _, true, 0.0, true, 1.0);

    AutoExecConfig(true, "ins_votes");

    RegConsoleCmd("sm_vote", Command_Vote, "Open the player vote menu");
    AddCommandListener(Listener_SmVote, "sm_vote");

    g_hMapList = new ArrayList(ByteCountToCells(PLATFORM_MAX_PATH));
    g_hCallerFailCooldown = new StringMap();
    g_hTargetKickCooldown = new StringMap();
    g_flMapStartTime = GetEngineTime();
}

public void OnMapStart()
{
    g_flMapStartTime = GetEngineTime();
    g_hMapChangeTimer = null;
    g_hVoteTimer = null;
    g_sPendingMap[0] = '\0';
    ClearActiveVoteState();
    RefreshMapList();
}

public void OnMapEnd()
{
    g_hMapChangeTimer = null;
    g_hVoteTimer = null;
    ClearActiveVoteState();
}

public void OnClientDisconnect(int client)
{
    if (client <= 0 || client > MaxClients)
        return;

    bool wasEligibleUnvoted = (g_eActiveVote != VoteType_None
                               && g_bClientEligible[client]
                               && g_eClientVote[client] == VoteChoice_None);

    g_bClientEligible[client] = false;
    g_eClientVote[client] = VoteChoice_None;
    g_bClientPanelOpen[client] = false;
    g_bClientDismissed[client] = false;

    if (wasEligibleUnvoted)
    {
        if (g_iEligibleCount > 0)
            g_iEligibleCount--;

        // Defer completion slightly so KickClient/BanClient/ForceChangeLevel
        // never execute inside the same GameFrame as a client disconnect.
        if (IsVoteDecided())
            CreateTimer(0.1, Timer_CheckVoteDecided, _, TIMER_FLAG_NO_MAPCHANGE);
    }
}

// ============================================================================
// Helpers
// ============================================================================

static void ClearActiveVoteState()
{
    g_eActiveVote = VoteType_None;
    g_iVoteCallerUserId = 0;
    g_sVoteCallerKey[0] = '\0';
    g_sVoteCallerName[0] = '\0';
    g_iVoteTargetUserId = 0;
    g_sVoteTargetName[0] = '\0';
    g_sVoteTargetAuth[0] = '\0';
    g_sVoteTargetIP[0] = '\0';
    g_sVoteTargetKey[0] = '\0';
    g_sVoteValue[0] = '\0';

    g_flVoteEndTime = 0.0;
    g_iEligibleCount = 0;
    g_iYesVotes = 0;
    g_iNoVotes = 0;
    g_bRedrawPending = false;
    for (int i = 0; i <= MaxClients; i++)
    {
        g_bClientEligible[i] = false;
        g_eClientVote[i] = VoteChoice_None;
        g_bClientPanelOpen[i] = false;
        g_bClientDismissed[i] = false;
    }
}

static bool IsVoteAdmin(int client)
{
    return (client > 0 && CheckCommandAccess(client, "sm_insvote_bypass", ADMFLAG_VOTE, true));
}

static bool IsActivePlayTeam(int team)
{
    // In INS:MIC, active combat teams are 1 and 2; 0 is Unassigned and 3 is Spectator.
    return (team == 1 || team == 2);
}

static bool IsNonVoteAsNoActive(VoteType voteType)
{
    int mode = g_cvNonVoteAsNo.IntValue;
    if (mode >= 2)
        return (voteType != VoteType_None);
    if (mode == 1)
        return (voteType == VoteType_Kick);
    return false;
}

static float GetActiveVoteRequiredRatio()
{
    return (g_eActiveVote == VoteType_Kick)
         ? g_cvKickRatio.FloatValue
         : g_cvRatio.FloatValue;
}

static void GetClientCooldownKey(int client, char[] buffer, int maxlen)
{
    char auth[64];
    if (GetClientAuthId(client, AuthId_Steam2, auth, sizeof(auth), true)
        && auth[0] != '\0'
        && !StrEqual(auth, "STEAM_ID_PENDING", false)
        && !StrEqual(auth, "BOT", false))
    {
        strcopy(buffer, maxlen, auth);
        return;
    }

    char ip[64];
    if (GetClientIP(client, ip, sizeof(ip), true) && ip[0] != '\0')
    {
        Format(buffer, maxlen, "ip:%s", ip);
        return;
    }

    Format(buffer, maxlen, "uid:%d", GetClientUserId(client));
}

static int GetRemainingCooldown(StringMap map, const char[] key)
{
    if (map == null || key[0] == '\0')
        return 0;

    float until = 0.0;
    if (!map.GetValue(key, until))
        return 0;

    float rem = until - GetEngineTime();
    if (rem <= 0.0)
    {
        map.Remove(key);
        return 0;
    }
    return RoundToCeil(rem);
}

static void SetCooldown(StringMap map, const char[] key, float seconds)
{
    if (map == null || key[0] == '\0' || seconds <= 0.0)
        return;
    map.SetValue(key, GetEngineTime() + seconds);
}

static bool IsInsbotsAvailable()
{
    return CommandExists("insbot");
}

static bool IsSourceBansAvailable()
{
    return (GetFeatureStatus(FeatureType_Native, "SBPP_BanPlayer") == FeatureStatus_Available);
}

static void SanitizeCommandArg(const char[] src, char[] dst, int maxlen)
{
    int out = 0;
    for (int i = 0; src[i] != '\0' && out < maxlen - 1; i++)
    {
        char c = src[i];
        if (c < 32 || c == '"' || c == ';' || c == '\\' || c == '\'')
            continue;
        dst[out++] = c;
    }
    dst[out] = '\0';
}

static void QueryInsbotDifficulty(char[] buffer, int maxlen)
{
    strcopy(buffer, maxlen, "custom");
    if (!IsInsbotsAvailable())
        return;

    char raw[64];
    ServerCommandEx(raw, sizeof(raw), "insbot difficulty_raw");
    int nl = FindCharInString(raw, '\n');
    if (nl != -1)
        raw[nl] = '\0';
    TrimString(raw);
    if (raw[0] != '\0')
        strcopy(buffer, maxlen, raw);
}

static int FindDifficultyIndex(const char[] key)
{
    for (int i = 0; i < sizeof(g_sDifficultyKeys); i++)
    {
        if (StrEqual(key, g_sDifficultyKeys[i], false))
            return i;
    }
    return -1;
}

static void RefreshMapList()
{
    if (g_hMapList == null)
        g_hMapList = new ArrayList(ByteCountToCells(PLATFORM_MAX_PATH));

    ReadMapList(g_hMapList, g_iMapListSerial, "ins_votes",
                MAPLIST_FLAG_CLEARARRAY | MAPLIST_FLAG_MAPSFOLDER);
}

static int CountEligibleKickHumans(int teamFilter)
{
    int count = 0;
    for (int i = 1; i <= MaxClients; i++)
    {
        if (!IsClientInGame(i) || IsFakeClient(i))
            continue;
        int team = GetClientTeam(i);
        if (!IsActivePlayTeam(team))
            continue;
        if (teamFilter != -1 && team != teamFilter)
            continue;
        count++;
    }
    return count;
}

static bool CanCallerStartVote(int client, bool notify)
{
    if (!g_cvEnabled.BoolValue)
    {
        if (notify) PrintToChat(client, "%t", "Vote Disabled");
        return false;
    }

    if (g_hMapChangeTimer != null)
    {
        if (notify) PrintToChat(client, "%t", "Vote Map Changing");
        return false;
    }

    if (IsVoteInProgress() || g_eActiveVote != VoteType_None)
    {
        if (notify) PrintToChat(client, "%t", "Vote Already Active");
        return false;
    }

    if (IsVoteAdmin(client))
        return true;

    if (!IsActivePlayTeam(GetClientTeam(client)))
    {
        if (notify) PrintToChat(client, "%t", "Vote Must Join Team");
        return false;
    }

    int smDelay = CheckVoteDelay();
    if (smDelay > 0)
    {
        if (notify) PrintToChat(client, "%t", "Vote Global Cooldown", smDelay);
        return false;
    }

    float now = GetEngineTime();
    if (g_flGlobalCooldownUntil > now)
    {
        if (notify) PrintToChat(client, "%t", "Vote Global Cooldown", RoundToCeil(g_flGlobalCooldownUntil - now));
        return false;
    }

    char key[64];
    GetClientCooldownKey(client, key, sizeof(key));
    int callerRem = GetRemainingCooldown(g_hCallerFailCooldown, key);
    if (callerRem > 0)
    {
        if (notify) PrintToChat(client, "%t", "Vote Caller Cooldown", callerRem);
        return false;
    }

    return true;
}

static int CollectHumanVoters(int[] clients, int maxClients, int excludeClient, int teamFilter)
{
    int count = 0;
    for (int i = 1; i <= MaxClients && count < maxClients; i++)
    {
        if (i == excludeClient)
            continue;
        if (!IsClientInGame(i) || IsFakeClient(i))
            continue;
        int team = GetClientTeam(i);
        if (!IsActivePlayTeam(team))
            continue;
        if (teamFilter != -1 && team != teamFilter)
            continue;
        clients[count++] = i;
    }
    return count;
}

// ============================================================================
// Command: !vote / sm_vote
// ============================================================================

public Action Listener_SmVote(int client, const char[] command, int argc)
{
    // Intercept bare `!vote` / `/vote` / `sm_vote` BEFORE basevotes.smx runs
    // its RegAdminCmd("sm_vote") check (which would otherwise print "You do not
    // have access" or "Usage: sm_vote <question>..."). Preserve basevotes'
    // custom poll syntax when arguments are provided (argc > 0).
    if (argc > 0)
        return Plugin_Continue;

    if (client <= 0 || !IsClientInGame(client) || IsFakeClient(client))
    {
        ReplyToCommand(client, "[Vote] This command can only be used in-game.");
        return Plugin_Stop;
    }

    // If a vote is currently active and this player is in the voter pool,
    // re-display the live vote panel (e.g. if they dismissed it or had another menu open).
    if (g_eActiveVote != VoteType_None && g_bClientEligible[client])
    {
        g_bClientDismissed[client] = false;
        SendVotePanelToClient(client);
        return Plugin_Stop;
    }

    if (!CanCallerStartVote(client, true))
        return Plugin_Stop;

    ShowMainVoteMenu(client);
    return Plugin_Stop;
}

public Action Command_Vote(int client, int args)
{
    // Handled by Listener_SmVote for argc == 0; pass through when args > 0 so
    // basevotes.smx (if loaded) handles custom admin polls.
    return Plugin_Continue;
}

static void ShowMainVoteMenu(int client)
{
    Menu menu = new Menu(Handler_MainMenu);
    menu.SetTitle("%T", "Main Menu Title", client);

    char itemText[128];

    // 1. Kick Player
    Format(itemText, sizeof(itemText), "%T", "Main Menu Kick", client);
    menu.AddItem("kick", itemText);

    // 2. Bot Difficulty (only when insbots is loaded)
    if (IsInsbotsAvailable())
    {
        char currentDiff[32];
        QueryInsbotDifficulty(currentDiff, sizeof(currentDiff));
        int diffIdx = FindDifficultyIndex(currentDiff);
        if (diffIdx >= 0)
        {
            char diffLabel[32];
            Format(diffLabel, sizeof(diffLabel), "%T", g_sDifficultyPhraseKeys[diffIdx], client);
            Format(itemText, sizeof(itemText), "%T", "Main Menu Difficulty Current", client, diffLabel);
        }
        else
        {
            Format(itemText, sizeof(itemText), "%T", "Main Menu Difficulty", client);
        }
        menu.AddItem("difficulty", itemText);
    }

    // 3. Change Map
    Format(itemText, sizeof(itemText), "%T", "Main Menu Map", client);
    menu.AddItem("map", itemText);

    menu.ExitButton = true;
    menu.Display(client, 30);
}

public int Handler_MainMenu(Menu menu, MenuAction action, int client, int param2)
{
    if (action == MenuAction_End)
    {
        delete menu;
    }
    else if (action == MenuAction_Select)
    {
        if (!IsClientInGame(client) || !CanCallerStartVote(client, true))
            return 0;

        char info[32];
        menu.GetItem(param2, info, sizeof(info));

        if (StrEqual(info, "kick"))
            ShowKickTargetMenu(client);
        else if (StrEqual(info, "difficulty"))
            ShowDifficultyMenu(client);
        else if (StrEqual(info, "map"))
            ShowMapMenu(client);
    }
    return 0;
}

// ============================================================================
// Submenu 1: Kick Player (30-min Temp Ban)
// ============================================================================

static void ShowKickTargetMenu(int client)
{
    int teamFilter = g_cvKickTeamOnly.BoolValue ? GetClientTeam(client) : -1;
    int minHumans = g_cvKickMinHumans.IntValue;
    int humanCount = CountEligibleKickHumans(teamFilter);
    if (humanCount < minHumans)
    {
        PrintToChat(client, "%t", "Kick Not Enough Humans", minHumans);
        return;
    }

    Menu menu = new Menu(Handler_KickMenu);
    menu.SetTitle("%T", "Kick Menu Title", client);
    menu.ExitBackButton = true;

    int added = 0;
    for (int i = 1; i <= MaxClients; i++)
    {
        if (i == client || !IsClientInGame(i) || IsFakeClient(i))
            continue;
        int team = GetClientTeam(i);
        if (!IsActivePlayTeam(team))
            continue;
        if (teamFilter != -1 && team != teamFilter)
            continue;
        if (!CanUserTarget(client, i))
            continue;

        char uidStr[16], name[MAX_NAME_LENGTH];
        IntToString(GetClientUserId(i), uidStr, sizeof(uidStr));
        GetClientName(i, name, sizeof(name));
        menu.AddItem(uidStr, name);
        added++;
    }

    if (added == 0)
    {
        delete menu;
        PrintToChat(client, "%t", "Kick No Targets");
        return;
    }

    menu.Display(client, 30);
}

public int Handler_KickMenu(Menu menu, MenuAction action, int client, int param2)
{
    if (action == MenuAction_End)
    {
        delete menu;
    }
    else if (action == MenuAction_Cancel && param2 == MenuCancel_ExitBack)
    {
        if (IsClientInGame(client))
            ShowMainVoteMenu(client);
    }
    else if (action == MenuAction_Select)
    {
        if (!IsClientInGame(client) || !CanCallerStartVote(client, true))
            return 0;

        char uidStr[16];
        menu.GetItem(param2, uidStr, sizeof(uidStr));
        int target = GetClientOfUserId(StringToInt(uidStr));
        if (target <= 0 || !IsClientInGame(target) || IsFakeClient(target))
        {
            PrintToChat(client, "%t", "Kick Target Left");
            return 0;
        }
        if (target == client || !CanUserTarget(client, target))
        {
            PrintToChat(client, "%t", "Kick Target Immune");
            return 0;
        }
        if (!IsActivePlayTeam(GetClientTeam(target)))
        {
            PrintToChat(client, "%t", "Kick Target Spectator");
            return 0;
        }
        if (g_cvKickTeamOnly.BoolValue && GetClientTeam(target) != GetClientTeam(client))
        {
            PrintToChat(client, "%t", "Kick Target Immune");
            return 0;
        }

        int teamFilter = g_cvKickTeamOnly.BoolValue ? GetClientTeam(client) : -1;
        int minHumans = g_cvKickMinHumans.IntValue;
        if (CountEligibleKickHumans(teamFilter) < minHumans)
        {
            PrintToChat(client, "%t", "Kick Not Enough Humans", minHumans);
            return 0;
        }

        char targetKey[64];
        GetClientCooldownKey(target, targetKey, sizeof(targetKey));
        if (!IsVoteAdmin(client))
        {
            int targetRem = GetRemainingCooldown(g_hTargetKickCooldown, targetKey);
            if (targetRem > 0)
            {
                PrintToChat(client, "%t", "Kick Target Cooldown", targetRem);
                return 0;
            }
        }

        StartKickVote(client, target, teamFilter);
    }
    return 0;
}

static void StartKickVote(int caller, int target, int teamFilter)
{
    int voters[MAXPLAYERS];
    int voterCount = CollectHumanVoters(voters, sizeof(voters), target, teamFilter);
    if (voterCount <= 0)
    {
        PrintToChat(caller, "%t", "Vote No Voters");
        return;
    }

    ClearActiveVoteState();
    g_eActiveVote = VoteType_Kick;
    g_iVoteCallerUserId = GetClientUserId(caller);
    GetClientCooldownKey(caller, g_sVoteCallerKey, sizeof(g_sVoteCallerKey));
    GetClientName(caller, g_sVoteCallerName, sizeof(g_sVoteCallerName));

    g_iVoteTargetUserId = GetClientUserId(target);
    GetClientName(target, g_sVoteTargetName, sizeof(g_sVoteTargetName));
    GetClientCooldownKey(target, g_sVoteTargetKey, sizeof(g_sVoteTargetKey));

    if (!GetClientAuthId(target, AuthId_Steam2, g_sVoteTargetAuth, sizeof(g_sVoteTargetAuth), true)
        || StrEqual(g_sVoteTargetAuth, "STEAM_ID_PENDING", false)
        || StrEqual(g_sVoteTargetAuth, "BOT", false))
    {
        g_sVoteTargetAuth[0] = '\0';
    }
    GetClientIP(target, g_sVoteTargetIP, sizeof(g_sVoteTargetIP), true);

    if (!LaunchYesNoVote(voters, voterCount, caller))
    {
        ClearActiveVoteState();
        PrintToChat(caller, "%t", "Vote Already Active");
        return;
    }

    PrintToChatAll("%t", "Vote Started Kick", g_sVoteCallerName, g_sVoteTargetName);
    if (IsVoteDecided())
        FinishActiveVote();
}

// ============================================================================
// Submenu 2: Bot Difficulty
// ============================================================================

static void ShowDifficultyMenu(int client)
{
    if (!IsInsbotsAvailable())
    {
        PrintToChat(client, "%t", "Difficulty Insbots Missing");
        return;
    }

    char currentDiff[32];
    QueryInsbotDifficulty(currentDiff, sizeof(currentDiff));

    Menu menu = new Menu(Handler_DifficultyMenu);
    menu.SetTitle("%T", "Difficulty Menu Title", client);
    menu.ExitBackButton = true;

    for (int i = 0; i < sizeof(g_sDifficultyKeys); i++)
    {
        bool isCurrent = StrEqual(currentDiff, g_sDifficultyKeys[i], false);
        char label[64], item[96];
        Format(label, sizeof(label), "%T", g_sDifficultyPhraseKeys[i], client);
        if (isCurrent)
            Format(item, sizeof(item), "%T", "Difficulty Item Current", client, label);
        else
            strcopy(item, sizeof(item), label);

        menu.AddItem(g_sDifficultyKeys[i], item, isCurrent ? ITEMDRAW_DISABLED : ITEMDRAW_DEFAULT);
    }

    menu.Display(client, 30);
}

public int Handler_DifficultyMenu(Menu menu, MenuAction action, int client, int param2)
{
    if (action == MenuAction_End)
    {
        delete menu;
    }
    else if (action == MenuAction_Cancel && param2 == MenuCancel_ExitBack)
    {
        if (IsClientInGame(client))
            ShowMainVoteMenu(client);
    }
    else if (action == MenuAction_Select)
    {
        if (!IsClientInGame(client) || !CanCallerStartVote(client, true))
            return 0;

        if (!IsInsbotsAvailable())
        {
            PrintToChat(client, "%t", "Difficulty Insbots Missing");
            return 0;
        }

        char diffKey[32];
        menu.GetItem(param2, diffKey, sizeof(diffKey));
        int diffIdx = FindDifficultyIndex(diffKey);
        if (diffIdx < 0)
            return 0;

        char currentDiff[32];
        QueryInsbotDifficulty(currentDiff, sizeof(currentDiff));
        if (StrEqual(currentDiff, diffKey, false))
        {
            PrintToChat(client, "%t", "Difficulty Already Active");
            return 0;
        }

        StartDifficultyVote(client, diffKey);
    }
    return 0;
}

static void StartDifficultyVote(int caller, const char[] diffKey)
{
    int voters[MAXPLAYERS];
    int voterCount = CollectHumanVoters(voters, sizeof(voters), 0, -1);
    if (voterCount <= 0)
    {
        PrintToChat(caller, "%t", "Vote No Voters");
        return;
    }

    ClearActiveVoteState();
    g_eActiveVote = VoteType_Difficulty;
    g_iVoteCallerUserId = GetClientUserId(caller);
    GetClientCooldownKey(caller, g_sVoteCallerKey, sizeof(g_sVoteCallerKey));
    GetClientName(caller, g_sVoteCallerName, sizeof(g_sVoteCallerName));
    strcopy(g_sVoteValue, sizeof(g_sVoteValue), diffKey);

    if (!LaunchYesNoVote(voters, voterCount, caller))
    {
        ClearActiveVoteState();
        PrintToChat(caller, "%t", "Vote Already Active");
        return;
    }

    int diffIdx = FindDifficultyIndex(diffKey);
    for (int i = 1; i <= MaxClients; i++)
    {
        if (!IsClientInGame(i) || IsFakeClient(i))
            continue;
        char diffLabel[32];
        Format(diffLabel, sizeof(diffLabel), "%T", g_sDifficultyPhraseKeys[diffIdx], i);
        PrintToChat(i, "%T", "Vote Started Difficulty", i, g_sVoteCallerName, diffLabel);
    }

    if (IsVoteDecided())
        FinishActiveVote();
}

// ============================================================================
// Submenu 3: Change Map
// ============================================================================

static void ShowMapMenu(int client)
{
    if (!IsVoteAdmin(client))
    {
        float mapGrace = g_cvMapDelay.FloatValue;
        float elapsed = GetEngineTime() - g_flMapStartTime;
        if (elapsed < mapGrace)
        {
            PrintToChat(client, "%t", "Map Vote Grace Period", RoundToCeil(mapGrace - elapsed));
            return;
        }
    }

    RefreshMapList();

    char currentMap[PLATFORM_MAX_PATH];
    GetCurrentMap(currentMap, sizeof(currentMap));

    Menu menu = new Menu(Handler_MapMenu);
    menu.SetTitle("%T", "Map Menu Title", client);
    menu.ExitBackButton = true;

    int added = 0;
    int total = (g_hMapList != null) ? g_hMapList.Length : 0;
    for (int i = 0; i < total; i++)
    {
        char mapName[PLATFORM_MAX_PATH];
        g_hMapList.GetString(i, mapName, sizeof(mapName));
        if (mapName[0] == '\0' || StrEqual(mapName, currentMap, false))
            continue;
        if (!IsMapValid(mapName))
            continue;

        menu.AddItem(mapName, mapName);
        added++;
    }

    if (added == 0)
    {
        delete menu;
        PrintToChat(client, "%t", "Map List Empty");
        return;
    }

    menu.Display(client, 30);
}

public int Handler_MapMenu(Menu menu, MenuAction action, int client, int param2)
{
    if (action == MenuAction_End)
    {
        delete menu;
    }
    else if (action == MenuAction_Cancel && param2 == MenuCancel_ExitBack)
    {
        if (IsClientInGame(client))
            ShowMainVoteMenu(client);
    }
    else if (action == MenuAction_Select)
    {
        if (!IsClientInGame(client) || !CanCallerStartVote(client, true))
            return 0;

        if (!IsVoteAdmin(client))
        {
            float mapGrace = g_cvMapDelay.FloatValue;
            float elapsed = GetEngineTime() - g_flMapStartTime;
            if (elapsed < mapGrace)
            {
                PrintToChat(client, "%t", "Map Vote Grace Period", RoundToCeil(mapGrace - elapsed));
                return 0;
            }
        }

        char mapName[PLATFORM_MAX_PATH];
        menu.GetItem(param2, mapName, sizeof(mapName));

        char currentMap[PLATFORM_MAX_PATH];
        GetCurrentMap(currentMap, sizeof(currentMap));
        if (StrEqual(mapName, currentMap, false) || !IsMapValid(mapName))
        {
            PrintToChat(client, "%t", "Map Invalid");
            return 0;
        }

        StartMapVote(client, mapName);
    }
    return 0;
}

static void StartMapVote(int caller, const char[] mapName)
{
    int voters[MAXPLAYERS];
    int voterCount = CollectHumanVoters(voters, sizeof(voters), 0, -1);
    if (voterCount <= 0)
    {
        PrintToChat(caller, "%t", "Vote No Voters");
        return;
    }

    ClearActiveVoteState();
    g_eActiveVote = VoteType_Map;
    g_iVoteCallerUserId = GetClientUserId(caller);
    GetClientCooldownKey(caller, g_sVoteCallerKey, sizeof(g_sVoteCallerKey));
    GetClientName(caller, g_sVoteCallerName, sizeof(g_sVoteCallerName));
    strcopy(g_sVoteValue, sizeof(g_sVoteValue), mapName);

    if (!LaunchYesNoVote(voters, voterCount, caller))
    {
        ClearActiveVoteState();
        PrintToChat(caller, "%t", "Vote Already Active");
        return;
    }

    PrintToChatAll("%t", "Vote Started Map", g_sVoteCallerName, g_sVoteValue);
    if (IsVoteDecided())
        FinishActiveVote();
}

// ============================================================================
// Shared Localized Live-Updating Yes/No Vote Panel & Tallying
// ============================================================================

static bool AllEligibleVoted()
{
    for (int i = 1; i <= MaxClients; i++)
    {
        if (g_bClientEligible[i] && g_eClientVote[i] == VoteChoice_None && IsClientInGame(i) && !IsFakeClient(i))
            return false;
    }
    return true;
}

static bool IsVoteDecided()
{
    if (g_eActiveVote == VoteType_None)
        return false;

    if (AllEligibleVoted())
        return true;

    if (IsNonVoteAsNoActive(g_eActiveVote))
    {
        int castVotes = g_iYesVotes + g_iNoVotes;
        int eligible = (g_iEligibleCount > castVotes) ? g_iEligibleCount : castVotes;
        if (eligible > 0)
        {
            int remaining = eligible - castVotes;
            float req = GetActiveVoteRequiredRatio();

            // Pass is already guaranteed even if every remaining eligible voter votes No.
            if ((float(g_iYesVotes) / float(eligible)) + 0.0001 >= req)
                return true;

            // Pass is mathematically impossible even if every remaining eligible voter votes Yes.
            if ((float(g_iYesVotes + remaining) / float(eligible)) + 0.0001 < req)
                return true;
        }
    }

    return false;
}

static void FormatVoteSummary(int client, char[] buffer, int maxlen, int yesVotes, int noVotes, int nonVoters)
{
    if (nonVoters > 0)
        Format(buffer, maxlen, "%T", "Vote Summary Abstain", client, yesVotes, noVotes, nonVoters);
    else
        Format(buffer, maxlen, "%T", "Vote Summary", client, yesVotes, noVotes);
}

static bool LaunchYesNoVote(int[] voters, int voterCount, int caller)
{
    if (IsVoteInProgress() || g_hVoteTimer != null || voterCount <= 0)
        return false;

    int duration = g_cvDuration.IntValue;
    g_flVoteEndTime = GetEngineTime() + float(duration);
    g_iEligibleCount = 0;
    g_iYesVotes = 0;
    g_iNoVotes = 0;

    for (int i = 0; i < voterCount; i++)
    {
        int client = voters[i];
        if (client <= 0 || client > MaxClients || !IsClientInGame(client) || IsFakeClient(client))
            continue;
        g_bClientEligible[client] = true;
        g_eClientVote[client] = VoteChoice_None;
        g_bClientDismissed[client] = false;
        g_iEligibleCount++;
    }

    if (g_iEligibleCount <= 0)
        return false;

    // Auto-cast Yes for the caller if they are in the eligible voter pool.
    if (caller > 0 && caller <= MaxClients && g_bClientEligible[caller])
    {
        g_eClientVote[caller] = VoteChoice_Yes;
        g_iYesVotes = 1;
    }

    if (IsVoteDecided())
    {
        // Defer FinishActiveVote() until after caller prints "Vote Started ...",
        // marking eligible clients open so they receive the final result panel directly.
        for (int i = 1; i <= MaxClients; i++)
        {
            if (g_bClientEligible[i])
                g_bClientPanelOpen[i] = true;
        }
        return true;
    }

    for (int i = 1; i <= MaxClients; i++)
    {
        if (g_bClientEligible[i])
            SendVotePanelToClient(i);
    }

    g_hVoteTimer = CreateTimer(float(duration), Timer_VoteEnd, _, TIMER_FLAG_NO_MAPCHANGE);
    return true;
}

static void FormatVoteTitle(int client, char[] buffer, int maxlen)
{
    if (g_eActiveVote == VoteType_Kick)
    {
        Format(buffer, maxlen, "%T", "Vote Prompt Kick", client, g_sVoteCallerName, g_sVoteTargetName);
    }
    else if (g_eActiveVote == VoteType_Difficulty)
    {
        int diffIdx = FindDifficultyIndex(g_sVoteValue);
        char diffLabel[32];
        if (diffIdx >= 0)
            Format(diffLabel, sizeof(diffLabel), "%T", g_sDifficultyPhraseKeys[diffIdx], client);
        else
            strcopy(diffLabel, sizeof(diffLabel), g_sVoteValue);
        Format(buffer, maxlen, "%T", "Vote Prompt Difficulty", client, g_sVoteCallerName, diffLabel);
    }
    else if (g_eActiveVote == VoteType_Map)
    {
        Format(buffer, maxlen, "%T", "Vote Prompt Map", client, g_sVoteCallerName, g_sVoteValue);
    }
    else
    {
        strcopy(buffer, maxlen, "Vote");
    }
}

static void SendVotePanelToClient(int client)
{
    if (g_eActiveVote == VoteType_None || !IsClientInGame(client) || IsFakeClient(client))
        return;

    int remSec = RoundToCeil(g_flVoteEndTime - GetEngineTime());
    if (remSec < 1)
        remSec = 1;

    Panel panel = new Panel();
    char title[192];
    FormatVoteTitle(client, title, sizeof(title));
    panel.SetTitle(title);

    if (g_eClientVote[client] == VoteChoice_None)
    {
        char yesItem[64], noItem[64];
        Format(yesItem, sizeof(yesItem), "%T", "Vote Option Yes Count", client, g_iYesVotes);
        Format(noItem, sizeof(noItem), "%T", "Vote Option No Count", client, g_iNoVotes);
        panel.DrawItem(yesItem);
        panel.DrawItem(noItem);
    }
    else
    {
        char line[96], choiceLabel[32];
        Format(line, sizeof(line), "%T", "Vote Tally Yes", client, g_iYesVotes);
        panel.DrawText(line);
        Format(line, sizeof(line), "%T", "Vote Tally No", client, g_iNoVotes);
        panel.DrawText(line);

        Format(choiceLabel, sizeof(choiceLabel), "%T",
               (g_eClientVote[client] == VoteChoice_Yes) ? "Vote Option Yes" : "Vote Option No",
               client);
        Format(line, sizeof(line), "%T", "Vote Your Choice", client, choiceLabel);
        panel.DrawText(line);

        // Keep key 0 active so CHudMenu stays visible while keys 1-9 pass through to weapon slots.
        panel.SetKeys(1 << 9);
    }

    g_bRedrawingVotePanel = true;
    bool sent = panel.Send(client, Handler_VotePanel, remSec);
    g_bRedrawingVotePanel = false;
    delete panel;

    g_bClientPanelOpen[client] = sent;
}

static void SendFinalVoteResultPanels(bool passed, int nonVoters)
{
    for (int i = 1; i <= MaxClients; i++)
    {
        if (!g_bClientEligible[i] || g_bClientDismissed[i])
            continue;
        if (!IsClientInGame(i) || IsFakeClient(i))
            continue;
        // Respect players who switched to another menu; players who just voted
        // already have g_bClientPanelOpen[i] = true set in Handler_VotePanel.
        if (!g_bClientPanelOpen[i])
            continue;

        Panel panel = new Panel();
        char title[192], line[96];
        FormatVoteTitle(i, title, sizeof(title));
        panel.SetTitle(title);

        Format(line, sizeof(line), "%T", "Vote Tally Yes", i, g_iYesVotes);
        panel.DrawText(line);
        Format(line, sizeof(line), "%T", "Vote Tally No", i, g_iNoVotes);
        panel.DrawText(line);
        if (nonVoters > 0)
        {
            Format(line, sizeof(line), "%T", "Vote Tally Abstain", i, nonVoters);
            panel.DrawText(line);
        }
        Format(line, sizeof(line), "%T", passed ? "Vote Result Passed" : "Vote Result Failed", i);
        panel.DrawText(line);

        panel.SetKeys(1 << 9);

        g_bRedrawingVotePanel = true;
        panel.Send(i, Handler_VoteResultPanel, VOTE_RESULT_DISPLAY_TIME);
        g_bRedrawingVotePanel = false;
        delete panel;
    }
}

public Action Timer_CheckVoteDecided(Handle timer)
{
    if (g_eActiveVote != VoteType_None && IsVoteDecided())
        FinishActiveVote();
    return Plugin_Stop;
}

public void Frame_RedrawVotePanels()
{
    g_bRedrawPending = false;
    if (g_eActiveVote == VoteType_None)
        return;

    for (int i = 1; i <= MaxClients; i++)
    {
        if (!g_bClientEligible[i] || g_bClientDismissed[i])
            continue;
        if (!IsClientInGame(i) || IsFakeClient(i))
            continue;
        if (!g_bClientPanelOpen[i])
            continue;

        SendVotePanelToClient(i);
    }
}

public int Handler_VotePanel(Menu menu, MenuAction action, int client, int param2)
{
    if (g_eActiveVote == VoteType_None || client <= 0 || client > MaxClients)
        return 0;

    if (action == MenuAction_Select)
    {
        if (!g_bClientEligible[client])
            return 0;

        if (g_eClientVote[client] == VoteChoice_None)
        {
            if (param2 == 1)
            {
                g_eClientVote[client] = VoteChoice_Yes;
                g_iYesVotes++;
            }
            else if (param2 == 2)
            {
                g_eClientVote[client] = VoteChoice_No;
                g_iNoVotes++;
            }
            else
            {
                return 0;
            }

            // Keep this client marked as viewing the vote panel so it stays on screen
            // with the live tally (or final result if this was the deciding vote).
            g_bClientPanelOpen[client] = true;

            if (IsVoteDecided())
            {
                FinishActiveVote();
            }
            else if (!g_bRedrawPending)
            {
                g_bRedrawPending = true;
                RequestFrame(Frame_RedrawVotePanels);
            }
        }
        else if (param2 == 10)
        {
            // Player pressed 0 to hide the live tally panel.
            g_bClientPanelOpen[client] = false;
            g_bClientDismissed[client] = true;
        }
    }
    else if (action == MenuAction_Cancel)
    {
        if (!g_bRedrawingVotePanel)
        {
            g_bClientPanelOpen[client] = false;
            if (param2 == MenuCancel_Exit)
                g_bClientDismissed[client] = true;
        }
    }
    return 0;
}

public int Handler_VoteResultPanel(Menu menu, MenuAction action, int client, int param2)
{
    return 0;
}

public Action Timer_VoteEnd(Handle timer)
{
    g_hVoteTimer = null;
    FinishActiveVote();
    return Plugin_Stop;
}

static void FinishActiveVote()
{
    if (g_eActiveVote == VoteType_None)
        return;

    if (g_hVoteTimer != null)
    {
        delete g_hVoteTimer;
        g_hVoteTimer = null;
    }

    g_flGlobalCooldownUntil = GetEngineTime() + g_cvCooldown.FloatValue;

    int yesVotes = g_iYesVotes;
    int noVotes = g_iNoVotes;
    int castVotes = yesVotes + noVotes;

    if (castVotes <= 0)
    {
        SendFinalVoteResultPanels(false, 0);
        PrintToChatAll("%t", "Vote Failed No Votes");
        ApplyFailureCooldowns();
        ClearActiveVoteState();
        return;
    }

    int eligible = (g_iEligibleCount > castVotes) ? g_iEligibleCount : castVotes;
    bool nonVoteAsNo = IsNonVoteAsNoActive(g_eActiveVote);
    int nonVoters = nonVoteAsNo ? (eligible - castVotes) : 0;

    float requiredRatio = GetActiveVoteRequiredRatio();
    int reqPct = RoundToNearest(requiredRatio * 100.0);

    if (!nonVoteAsNo)
    {
        int minVotes = RoundToCeil(float(eligible) * g_cvMinTurnout.FloatValue);
        if (minVotes < 1)
            minVotes = 1;

        if (castVotes < minVotes)
        {
            SendFinalVoteResultPanels(false, 0);
            PrintToChatAll("%t", "Vote Failed Low Turnout", castVotes, minVotes);
            ApplyFailureCooldowns();
            ClearActiveVoteState();
            return;
        }
    }

    int denominator = nonVoteAsNo ? eligible : castVotes;
    float yesRatio = float(yesVotes) / float(denominator);
    int yesPct = RoundToNearest(yesRatio * 100.0);

    if (yesRatio + 0.0001 < requiredRatio)
    {
        SendFinalVoteResultPanels(false, nonVoters);
        for (int i = 1; i <= MaxClients; i++)
        {
            if (!IsClientInGame(i) || IsFakeClient(i))
                continue;
            char summary[96];
            FormatVoteSummary(i, summary, sizeof(summary), yesVotes, noVotes, nonVoters);
            PrintToChat(i, "%T", "Vote Failed Ratio", i, summary, yesPct, reqPct);
        }
        ApplyFailureCooldowns();
        ClearActiveVoteState();
        return;
    }

    // Vote passed!
    SendFinalVoteResultPanels(true, nonVoters);

    // Clear active vote flag before calling external natives (e.g. SBPP_BanPlayer)
    // so an exception in another plugin can never wedge ins_votes until map change.
    VoteType passedType = g_eActiveVote;
    g_eActiveVote = VoteType_None;

    switch (passedType)
    {
        case VoteType_Kick:
            ExecuteKickPass(yesVotes, noVotes, nonVoters, yesPct);
        case VoteType_Difficulty:
            ExecuteDifficultyPass(yesVotes, noVotes, nonVoters, yesPct);
        case VoteType_Map:
            ExecuteMapPass(yesVotes, noVotes, nonVoters, yesPct);
    }

    ClearActiveVoteState();
}

static void ApplyFailureCooldowns()
{
    int caller = GetClientOfUserId(g_iVoteCallerUserId);
    if (!IsVoteAdmin(caller))
    {
        SetCooldown(g_hCallerFailCooldown, g_sVoteCallerKey, g_cvFailCooldown.FloatValue);
    }

    if (g_eActiveVote == VoteType_Kick && g_sVoteTargetKey[0] != '\0')
    {
        SetCooldown(g_hTargetKickCooldown, g_sVoteTargetKey, g_cvKickTargetCooldown.FloatValue);
    }
}

// ============================================================================
// Vote Pass Actions
// ============================================================================

static void ExecuteKickPass(int yesVotes, int noVotes, int nonVoters, int yesPct)
{
    int banTime = g_cvBanTime.IntValue;
    bool useSBPP = (g_cvBanSourceBans.BoolValue && IsSourceBansAvailable());

    char reason[192];
    Format(reason, sizeof(reason), "Voted off by players (started by %s)", g_sVoteCallerName);

    int target = GetClientOfUserId(g_iVoteTargetUserId);
    if (target > 0 && IsClientInGame(target))
    {
        LogAction(0, target, "[ins_votes] Vote kick passed against %L (yes=%d, no=%d, abstain=%d, pct=%d%%, ban=%d min, sb=%d, caller=%s)",
                  target, yesVotes, noVotes, nonVoters, yesPct, banTime, useSBPP ? 1 : 0, g_sVoteCallerName);

        if (banTime > 0)
        {
            for (int i = 1; i <= MaxClients; i++)
            {
                if (!IsClientInGame(i) || IsFakeClient(i))
                    continue;
                char summary[96];
                FormatVoteSummary(i, summary, sizeof(summary), yesVotes, noVotes, nonVoters);
                PrintToChat(i, "%T", "Vote Passed Kick Ban", i, g_sVoteTargetName, banTime, summary, yesPct);
            }
            if (useSBPP)
            {
                SBPP_BanPlayer(0, target, banTime, reason);
            }
            else
            {
                char kickMsg[192];
                Format(kickMsg, sizeof(kickMsg), "%T", "Kick Disconnect Message Ban", target, banTime);
                BanClient(target, banTime, BANFLAG_AUTO, reason, kickMsg, "", 0);
            }
        }
        else
        {
            char kickMsg[192];
            Format(kickMsg, sizeof(kickMsg), "%T", "Kick Disconnect Message Only", target);
            for (int i = 1; i <= MaxClients; i++)
            {
                if (!IsClientInGame(i) || IsFakeClient(i))
                    continue;
                char summary[96];
                FormatVoteSummary(i, summary, sizeof(summary), yesVotes, noVotes, nonVoters);
                PrintToChat(i, "%T", "Vote Passed Kick Only", i, g_sVoteTargetName, summary, yesPct);
            }
            KickClient(target, "%s", kickMsg);
        }
        return;
    }

    // Target disconnected mid-vote: apply anti-evasion ban by SteamID (fallback IP)
    if (banTime > 0)
    {
        Format(reason, sizeof(reason), "Voted off by players - evaded vote (started by %s)", g_sVoteCallerName);
        bool banned = false;

        if (useSBPP)
        {
            char safeReason[192], safeId[64];
            SanitizeCommandArg(reason, safeReason, sizeof(safeReason));
            if (g_sVoteTargetAuth[0] != '\0' && CommandExists("sm_addban"))
            {
                SanitizeCommandArg(g_sVoteTargetAuth, safeId, sizeof(safeId));
                if (safeId[0] != '\0')
                {
                    ServerCommand("sm_addban %d \"%s\" \"%s\"", banTime, safeId, safeReason);
                    ServerExecute();
                    banned = true;
                }
            }
            else if (g_sVoteTargetIP[0] != '\0' && CommandExists("sm_banip"))
            {
                SanitizeCommandArg(g_sVoteTargetIP, safeId, sizeof(safeId));
                if (safeId[0] != '\0')
                {
                    ServerCommand("sm_banip \"%s\" %d \"%s\"", safeId, banTime, safeReason);
                    ServerExecute();
                    banned = true;
                }
            }
        }

        if (!banned)
        {
            if (g_sVoteTargetAuth[0] != '\0')
                banned = BanIdentity(g_sVoteTargetAuth, banTime, BANFLAG_AUTHID, reason, "", 0);
            else if (g_sVoteTargetIP[0] != '\0')
                banned = BanIdentity(g_sVoteTargetIP, banTime, BANFLAG_IP, reason, "", 0);
        }

        if (banned)
        {
            for (int i = 1; i <= MaxClients; i++)
            {
                if (!IsClientInGame(i) || IsFakeClient(i))
                    continue;
                char summary[96];
                FormatVoteSummary(i, summary, sizeof(summary), yesVotes, noVotes, nonVoters);
                PrintToChat(i, "%T", "Vote Passed Kick Evaded", i, g_sVoteTargetName, banTime, summary, yesPct);
            }
            LogAction(0, -1, "[ins_votes] Anti-evasion ban applied to %s (%s / %s, yes=%d, no=%d, abstain=%d, pct=%d%%, ban=%d min, sb=%d, caller=%s)",
                      g_sVoteTargetName, g_sVoteTargetAuth, g_sVoteTargetIP, yesVotes, noVotes, nonVoters, yesPct, banTime,
                      useSBPP ? 1 : 0, g_sVoteCallerName);
        }
        else
        {
            for (int i = 1; i <= MaxClients; i++)
            {
                if (!IsClientInGame(i) || IsFakeClient(i))
                    continue;
                char summary[96];
                FormatVoteSummary(i, summary, sizeof(summary), yesVotes, noVotes, nonVoters);
                PrintToChat(i, "%T", "Vote Passed Kick Left", i, g_sVoteTargetName, summary, yesPct);
            }
        }
    }
    else
    {
        for (int i = 1; i <= MaxClients; i++)
        {
            if (!IsClientInGame(i) || IsFakeClient(i))
                continue;
            char summary[96];
            FormatVoteSummary(i, summary, sizeof(summary), yesVotes, noVotes, nonVoters);
            PrintToChat(i, "%T", "Vote Passed Kick Left", i, g_sVoteTargetName, summary, yesPct);
        }
    }
}

static void ExecuteDifficultyPass(int yesVotes, int noVotes, int nonVoters, int yesPct)
{
    ServerCommand("insbot difficulty %s", g_sVoteValue);
    ServerExecute();

    int diffIdx = FindDifficultyIndex(g_sVoteValue);
    for (int i = 1; i <= MaxClients; i++)
    {
        if (!IsClientInGame(i) || IsFakeClient(i))
            continue;
        char diffLabel[32], summary[96];
        if (diffIdx >= 0)
            Format(diffLabel, sizeof(diffLabel), "%T", g_sDifficultyPhraseKeys[diffIdx], i);
        else
            strcopy(diffLabel, sizeof(diffLabel), g_sVoteValue);
        FormatVoteSummary(i, summary, sizeof(summary), yesVotes, noVotes, nonVoters);
        PrintToChat(i, "%T", "Vote Passed Difficulty", i, diffLabel, summary, yesPct);
    }

    LogAction(0, -1, "[ins_votes] Bot difficulty changed to '%s' by vote (%d/%d, abstain=%d, %d%%, caller=%s)",
              g_sVoteValue, yesVotes, yesVotes + noVotes + nonVoters, nonVoters, yesPct, g_sVoteCallerName);
}

static void ExecuteMapPass(int yesVotes, int noVotes, int nonVoters, int yesPct)
{
    strcopy(g_sPendingMap, sizeof(g_sPendingMap), g_sVoteValue);
    float delay = g_cvMapChangeDelay.FloatValue;

    if (delay <= 0.0)
    {
        for (int i = 1; i <= MaxClients; i++)
        {
            if (!IsClientInGame(i) || IsFakeClient(i))
                continue;
            char summary[96];
            FormatVoteSummary(i, summary, sizeof(summary), yesVotes, noVotes, nonVoters);
            PrintToChat(i, "%T", "Vote Passed Map Now", i, g_sPendingMap, summary, yesPct);
        }
        LogAction(0, -1, "[ins_votes] Changing map immediately to '%s' by vote (%d/%d, abstain=%d, %d%%, caller=%s)",
                  g_sPendingMap, yesVotes, yesVotes + noVotes + nonVoters, nonVoters, yesPct, g_sVoteCallerName);
        ForceChangeLevel(g_sPendingMap, "Player map vote");
        return;
    }

    int delaySec = RoundToCeil(delay);
    for (int i = 1; i <= MaxClients; i++)
    {
        if (!IsClientInGame(i) || IsFakeClient(i))
            continue;
        char summary[96];
        FormatVoteSummary(i, summary, sizeof(summary), yesVotes, noVotes, nonVoters);
        PrintToChat(i, "%T", "Vote Passed Map Delay", i, g_sPendingMap, delaySec, summary, yesPct);
        PrintHintText(i, "%T", "Vote Map Hint", i, g_sPendingMap, delaySec);
    }

    LogAction(0, -1, "[ins_votes] Changing map to '%s' in %.1fs by vote (%d/%d, abstain=%d, %d%%, caller=%s)",
              g_sPendingMap, delay, yesVotes, yesVotes + noVotes + nonVoters, nonVoters, yesPct, g_sVoteCallerName);

    g_hMapChangeTimer = CreateTimer(delay, Timer_ChangeMap, _, TIMER_FLAG_NO_MAPCHANGE);
}

public Action Timer_ChangeMap(Handle timer)
{
    g_hMapChangeTimer = null;
    if (g_sPendingMap[0] != '\0')
        ForceChangeLevel(g_sPendingMap, "Player map vote");
    return Plugin_Stop;
}
