#pragma semicolon 1
#pragma newdecls required

#include <sourcemod>

#define PLUGIN_VERSION "1.0.0"

public Plugin myinfo =
{
    name        = "INS:MIC Player Votes",
    author      = "",
    description = "Player voting system (!vote) for Insurgency: MIC — Kick (30m ban), InsBots Difficulty, and Immediate Map Change.",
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

// Active vote context
VoteType  g_eActiveVote = VoteType_None;
int       g_iVoteCallerUserId = 0;
char      g_sVoteCallerKey[64];
char      g_sVoteCallerName[MAX_NAME_LENGTH];
int       g_iVoteTargetUserId = 0;
char      g_sVoteTargetName[MAX_NAME_LENGTH];
char      g_sVoteTargetAuth[64];
char      g_sVoteTargetIP[64];
char      g_sVoteTargetKey[64];
char      g_sVoteValue[PLATFORM_MAX_PATH]; // difficulty key or map name

public void OnPluginStart()
{
    LoadTranslations("ins_votes.phrases");

    g_cvEnabled            = CreateConVar("sm_insvote_enabled",              "1",    "Enable or disable !vote (1 = enabled, 0 = disabled)", FCVAR_NOTIFY, true, 0.0, true, 1.0);
    g_cvDuration           = CreateConVar("sm_insvote_duration",             "20",   "Vote duration in seconds", _, true, 5.0, true, 120.0);
    g_cvRatio              = CreateConVar("sm_insvote_ratio",                "0.60", "Minimum Yes fraction of votes cast for Difficulty and Map votes", _, true, 0.01, true, 1.0);
    g_cvKickRatio          = CreateConVar("sm_insvote_kick_ratio",           "0.65", "Minimum Yes fraction of votes cast for Kick votes", _, true, 0.01, true, 1.0);
    g_cvMinTurnout         = CreateConVar("sm_insvote_min_turnout",          "0.50", "Minimum fraction of eligible human voters who must cast a vote", _, true, 0.0, true, 1.0);
    g_cvCooldown           = CreateConVar("sm_insvote_cooldown",             "45",   "Global cooldown in seconds after any vote ends", _, true, 0.0, true, 600.0);
    g_cvFailCooldown       = CreateConVar("sm_insvote_fail_cooldown",        "120",  "Per-caller cooldown in seconds after initiating a failed vote", _, true, 0.0, true, 1800.0);
    g_cvKickTargetCooldown = CreateConVar("sm_insvote_kick_target_cooldown", "180",  "Per-target cooldown in seconds after a failed kick vote", _, true, 0.0, true, 1800.0);
    g_cvMapDelay           = CreateConVar("sm_insvote_map_delay",            "60",   "Grace period in seconds after map start before map votes are allowed", _, true, 0.0, true, 600.0);
    g_cvMapChangeDelay     = CreateConVar("sm_insvote_map_change_delay",     "3.0",  "Delay in seconds before ForceChangeLevel after a map vote passes", _, true, 0.0, true, 15.0);
    g_cvKickMinHumans      = CreateConVar("sm_insvote_kick_min_humans",      "3",    "Minimum eligible human players required to start a kick vote", _, true, 2.0, true, 64.0);
    g_cvKickTeamOnly       = CreateConVar("sm_insvote_kick_teamonly",        "0",    "0 = all human players vote on kicks, 1 = target's team only", _, true, 0.0, true, 1.0);
    g_cvBanTime            = CreateConVar("sm_insvote_ban_time",             "30",   "Temporary ban duration in minutes when a kick vote passes (0 = kick only)", _, true, 0.0, true, 1440.0);
    g_cvBanSourceBans      = CreateConVar("sm_insvote_ban_sourcebans",       "1",    "1 = fire OnBanClient/OnBanIdentity (SourceBans++ network-wide), 0 = local server ban only", _, true, 0.0, true, 1.0);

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
    g_sPendingMap[0] = '\0';
    ClearActiveVoteState();
    RefreshMapList();
}

public void OnMapEnd()
{
    g_hMapChangeTimer = null;
    ClearActiveVoteState();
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
}

static bool IsVoteAdmin(int client)
{
    return (client > 0 && CheckCommandAccess(client, "sm_insvote_bypass", ADMFLAG_VOTE, true));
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
        if (teamFilter != -1 && GetClientTeam(i) != teamFilter)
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
        if (teamFilter != -1 && GetClientTeam(i) != teamFilter)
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
    int banTime = g_cvBanTime.IntValue;
    if (banTime > 0)
        Format(itemText, sizeof(itemText), "%T", "Main Menu Kick Ban", client, banTime);
    else
        Format(itemText, sizeof(itemText), "%T", "Main Menu Kick Only", client);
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
        if (teamFilter != -1 && GetClientTeam(i) != teamFilter)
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

        int teamFilter = g_cvKickTeamOnly.BoolValue ? GetClientTeam(target) : -1;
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

    if (!LaunchYesNoVote(voters, voterCount))
    {
        ClearActiveVoteState();
        PrintToChat(caller, "%t", "Vote Already Active");
        return;
    }

    int banTime = g_cvBanTime.IntValue;
    if (banTime > 0)
        PrintToChatAll("%t", "Vote Started Kick Ban", g_sVoteCallerName, g_sVoteTargetName, banTime);
    else
        PrintToChatAll("%t", "Vote Started Kick Only", g_sVoteCallerName, g_sVoteTargetName);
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

    if (!LaunchYesNoVote(voters, voterCount))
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

    if (!LaunchYesNoVote(voters, voterCount))
    {
        ClearActiveVoteState();
        PrintToChat(caller, "%t", "Vote Already Active");
        return;
    }

    PrintToChatAll("%t", "Vote Started Map", g_sVoteCallerName, g_sVoteValue);
}

// ============================================================================
// Shared Localized Yes/No Vote Menu & Tallying
// ============================================================================

static bool LaunchYesNoVote(int[] voters, int voterCount)
{
    Menu vote = new Menu(Handler_VoteMenu, MENU_ACTIONS_ALL);
    vote.SetTitle("Vote");
    vote.AddItem("yes", "Yes");
    vote.AddItem("no", "No");
    vote.ExitButton = false;
    vote.VoteResultCallback = Handler_VoteResults;

    int duration = g_cvDuration.IntValue;
    if (!vote.DisplayVote(voters, voterCount, duration))
    {
        delete vote;
        return false;
    }
    return true;
}

static void FormatVoteTitle(int client, char[] buffer, int maxlen)
{
    if (g_eActiveVote == VoteType_Kick)
    {
        int banTime = g_cvBanTime.IntValue;
        if (banTime > 0)
            Format(buffer, maxlen, "%T", "Vote Prompt Kick Ban", client, g_sVoteTargetName, banTime);
        else
            Format(buffer, maxlen, "%T", "Vote Prompt Kick Only", client, g_sVoteTargetName);
    }
    else if (g_eActiveVote == VoteType_Difficulty)
    {
        int diffIdx = FindDifficultyIndex(g_sVoteValue);
        char diffLabel[32];
        if (diffIdx >= 0)
            Format(diffLabel, sizeof(diffLabel), "%T", g_sDifficultyPhraseKeys[diffIdx], client);
        else
            strcopy(diffLabel, sizeof(diffLabel), g_sVoteValue);
        Format(buffer, maxlen, "%T", "Vote Prompt Difficulty", client, diffLabel);
    }
    else if (g_eActiveVote == VoteType_Map)
    {
        Format(buffer, maxlen, "%T", "Vote Prompt Map", client, g_sVoteValue);
    }
    else
    {
        strcopy(buffer, maxlen, "Vote");
    }
}

public int Handler_VoteMenu(Menu menu, MenuAction action, int param1, int param2)
{
    if (action == MenuAction_End)
    {
        delete menu;
    }
    else if (action == MenuAction_Display)
    {
        Panel panel = view_as<Panel>(param2);
        char title[192];
        FormatVoteTitle(param1, title, sizeof(title));
        panel.SetTitle(title);
    }
    else if (action == MenuAction_DisplayItem)
    {
        char info[16], disp[64];
        menu.GetItem(param2, info, sizeof(info));
        if (StrEqual(info, "yes"))
            Format(disp, sizeof(disp), "%T", "Vote Option Yes", param1);
        else
            Format(disp, sizeof(disp), "%T", "Vote Option No", param1);
        return RedrawMenuItem(disp);
    }
    else if (action == MenuAction_VoteCancel)
    {
        if (g_eActiveVote != VoteType_None)
        {
            g_flGlobalCooldownUntil = GetEngineTime() + g_cvCooldown.FloatValue;
            if (param1 == VoteCancel_NoVotes)
            {
                PrintToChatAll("%t", "Vote Failed No Votes");
                ApplyFailureCooldowns();
            }
            else
            {
                PrintToChatAll("%t", "Vote Cancelled");
            }
            ClearActiveVoteState();
        }
    }
    return 0;
}

public void Handler_VoteResults(Menu menu, int num_votes, int num_clients,
                                const int[][] client_info, int num_items,
                                const int[][] item_info)
{
    if (g_eActiveVote == VoteType_None)
        return;

    g_flGlobalCooldownUntil = GetEngineTime() + g_cvCooldown.FloatValue;

    int yesVotes = 0;
    int noVotes = 0;
    for (int i = 0; i < num_items; i++)
    {
        char info[16];
        menu.GetItem(item_info[i][VOTEINFO_ITEM_INDEX], info, sizeof(info));
        if (StrEqual(info, "yes"))
            yesVotes = item_info[i][VOTEINFO_ITEM_VOTES];
        else if (StrEqual(info, "no"))
            noVotes = item_info[i][VOTEINFO_ITEM_VOTES];
    }

    int totalVotes = yesVotes + noVotes;
    int minVotes = RoundToCeil(float(num_clients) * g_cvMinTurnout.FloatValue);
    if (minVotes < 1)
        minVotes = 1;

    float requiredRatio = (g_eActiveVote == VoteType_Kick)
                        ? g_cvKickRatio.FloatValue
                        : g_cvRatio.FloatValue;
    int reqPct = RoundToNearest(requiredRatio * 100.0);

    if (totalVotes < minVotes)
    {
        PrintToChatAll("%t", "Vote Failed Low Turnout", totalVotes, minVotes);
        ApplyFailureCooldowns();
        ClearActiveVoteState();
        return;
    }

    float yesRatio = float(yesVotes) / float(totalVotes);
    int yesPct = RoundToNearest(yesRatio * 100.0);

    if (yesRatio + 0.0001 < requiredRatio)
    {
        PrintToChatAll("%t", "Vote Failed Ratio", yesVotes, noVotes, yesPct, reqPct);
        ApplyFailureCooldowns();
        ClearActiveVoteState();
        return;
    }

    // Vote passed!
    switch (g_eActiveVote)
    {
        case VoteType_Kick:
            ExecuteKickPass(yesVotes, noVotes, yesPct);
        case VoteType_Difficulty:
            ExecuteDifficultyPass(yesVotes, noVotes, yesPct);
        case VoteType_Map:
            ExecuteMapPass(yesVotes, noVotes, yesPct);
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

static void ExecuteKickPass(int yesVotes, int noVotes, int yesPct)
{
    int banTime = g_cvBanTime.IntValue;
    char cmdTag[32];
    if (g_cvBanSourceBans.BoolValue)
        strcopy(cmdTag, sizeof(cmdTag), "sm_insvote_kick");
    else
        cmdTag[0] = '\0';

    char reason[192];
    Format(reason, sizeof(reason), "Voted off by players (started by %s)", g_sVoteCallerName);

    int target = GetClientOfUserId(g_iVoteTargetUserId);
    if (target > 0 && IsClientInGame(target))
    {
        char kickMsg[192];
        if (banTime > 0)
        {
            Format(kickMsg, sizeof(kickMsg), "%T", "Kick Disconnect Message Ban", target, banTime);
            PrintToChatAll("%t", "Vote Passed Kick Ban", g_sVoteTargetName, banTime, yesVotes, noVotes, yesPct);
            BanClient(target, banTime, BANFLAG_AUTO, reason, kickMsg, cmdTag, 0);
        }
        else
        {
            Format(kickMsg, sizeof(kickMsg), "%T", "Kick Disconnect Message Only", target);
            PrintToChatAll("%t", "Vote Passed Kick Only", g_sVoteTargetName, yesVotes, noVotes, yesPct);
            KickClient(target, "%s", kickMsg);
        }
        LogAction(0, target, "[ins_votes] Vote kick passed against %L (ban=%d min, sb=%d, caller=%s)",
                  target, banTime, g_cvBanSourceBans.BoolValue ? 1 : 0, g_sVoteCallerName);
        return;
    }

    // Target disconnected mid-vote: apply anti-evasion ban by SteamID (fallback IP)
    if (banTime > 0)
    {
        Format(reason, sizeof(reason), "Voted off by players - evaded vote (started by %s)", g_sVoteCallerName);
        bool banned = false;
        if (g_sVoteTargetAuth[0] != '\0')
        {
            banned = BanIdentity(g_sVoteTargetAuth, banTime, BANFLAG_AUTHID, reason, cmdTag, 0);
        }
        else if (g_sVoteTargetIP[0] != '\0')
        {
            banned = BanIdentity(g_sVoteTargetIP, banTime, BANFLAG_IP, reason, cmdTag, 0);
        }

        if (banned)
        {
            PrintToChatAll("%t", "Vote Passed Kick Evaded", g_sVoteTargetName, banTime, yesVotes, noVotes, yesPct);
            LogAction(0, -1, "[ins_votes] Anti-evasion ban applied to %s (%s / %s, ban=%d min, sb=%d, caller=%s)",
                      g_sVoteTargetName, g_sVoteTargetAuth, g_sVoteTargetIP, banTime,
                      g_cvBanSourceBans.BoolValue ? 1 : 0, g_sVoteCallerName);
        }
        else
        {
            PrintToChatAll("%t", "Vote Passed Kick Left", g_sVoteTargetName, yesVotes, noVotes, yesPct);
        }
    }
    else
    {
        PrintToChatAll("%t", "Vote Passed Kick Left", g_sVoteTargetName, yesVotes, noVotes, yesPct);
    }
}

static void ExecuteDifficultyPass(int yesVotes, int noVotes, int yesPct)
{
    ServerCommand("insbot difficulty %s", g_sVoteValue);
    ServerExecute();

    int diffIdx = FindDifficultyIndex(g_sVoteValue);
    for (int i = 1; i <= MaxClients; i++)
    {
        if (!IsClientInGame(i) || IsFakeClient(i))
            continue;
        char diffLabel[32];
        if (diffIdx >= 0)
            Format(diffLabel, sizeof(diffLabel), "%T", g_sDifficultyPhraseKeys[diffIdx], i);
        else
            strcopy(diffLabel, sizeof(diffLabel), g_sVoteValue);
        PrintToChat(i, "%T", "Vote Passed Difficulty", i, diffLabel, yesVotes, noVotes, yesPct);
    }

    LogAction(0, -1, "[ins_votes] Bot difficulty changed to '%s' by vote (%d/%d, %d%%, caller=%s)",
              g_sVoteValue, yesVotes, yesVotes + noVotes, yesPct, g_sVoteCallerName);
}

static void ExecuteMapPass(int yesVotes, int noVotes, int yesPct)
{
    strcopy(g_sPendingMap, sizeof(g_sPendingMap), g_sVoteValue);
    float delay = g_cvMapChangeDelay.FloatValue;

    if (delay <= 0.0)
    {
        PrintToChatAll("%t", "Vote Passed Map Now", g_sPendingMap, yesVotes, noVotes, yesPct);
        LogAction(0, -1, "[ins_votes] Changing map immediately to '%s' by vote (%d/%d, %d%%, caller=%s)",
                  g_sPendingMap, yesVotes, yesVotes + noVotes, yesPct, g_sVoteCallerName);
        ForceChangeLevel(g_sPendingMap, "Player map vote");
        return;
    }

    int delaySec = RoundToCeil(delay);
    PrintToChatAll("%t", "Vote Passed Map Delay", g_sPendingMap, delaySec, yesVotes, noVotes, yesPct);
    for (int i = 1; i <= MaxClients; i++)
    {
        if (IsClientInGame(i) && !IsFakeClient(i))
            PrintHintText(i, "%T", "Vote Map Hint", i, g_sPendingMap, delaySec);
    }

    LogAction(0, -1, "[ins_votes] Changing map to '%s' in %.1fs by vote (%d/%d, %d%%, caller=%s)",
              g_sPendingMap, delay, yesVotes, yesVotes + noVotes, yesPct, g_sVoteCallerName);

    g_hMapChangeTimer = CreateTimer(delay, Timer_ChangeMap, _, TIMER_FLAG_NO_MAPCHANGE);
}

public Action Timer_ChangeMap(Handle timer)
{
    g_hMapChangeTimer = null;
    if (g_sPendingMap[0] != '\0')
        ForceChangeLevel(g_sPendingMap, "Player map vote");
    return Plugin_Stop;
}
