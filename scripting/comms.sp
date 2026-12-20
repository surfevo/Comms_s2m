/**
 * vim: set ts=4 sw=4 tw=99 noet:
 * =============================================================================
 * Comms_s2m
 * Copyright (C) 2026 Michal "Slynx (˙·٠● S l y n x ●٠·˙)" Přikryl.
 * =============================================================================
 *
 * This program is free software; you can redistribute it and/or modify it under
 * the terms of the GNU General Public License, version 3.0, as published by the
 * Free Software Foundation.
 *
 * This program is distributed in the hope that it will be useful, but WITHOUT
 * ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or FITNESS
 * FOR A PARTICULAR PURPOSE.  See the GNU General Public License for more
 * details.
 *
 * You should have received a copy of the GNU General Public License along with
 * this program.  If not, see <http://www.gnu.org/licenses/>.
 *
 * As a special exception, Michal "Slynx (˙·٠● S l y n x ●٠·˙)" Přikryl gives
 * you permission to link the code of this program (as well as its derivative
 * works) to "Counter-Strike 2," "Source 2," "Steam," and any Game MODs or
 * server software running on software by Valve Corporation. You must obey the
 * GNU General Public License in all respects for all other code used.
 *
 * Additionally, this exception applies to all derivative works unless
 * otherwise stated in LICENSE.txt.
 *
 * Authors:
 *   - Michal "Slynx (˙·٠● S l y n x ●٠·˙)" Přikryl
 *
 * Project: Comms_s2m
 */

/*
 * Mute, gag and silence on Source2Mod, in SourcePawn: what SourceMod's
 * basecomm does, with timed punishments kept in a database (as SourceComms).
 *
 *   mute / gag / silence <target> [time] [reason]
 *       -> voice / chat / both. Without a time it lasts until the player
 *          leaves (SourceMod's basecomm); with one it is stored and holds
 *          across reconnects and map changes, 0 for good.
 *   unmute / ungag / unsilence <target|steamid>
 *   comms -> who is muted or gagged now
 *
 * Voice is Source2Mod's voice flags (Muted); chat is the PlayerChat hook,
 * which drops the line. The stored ones are in the table s2m_comms of a
 * connection from configs/databases.json, kept in memory as well, and read
 * again for each player who comes in -- for punishments another server wrote.
 */

#include <source2mod/api>
#undef REQUIRE_PLUGIN
#include <customhudmanager>
#define REQUIRE_PLUGIN

// Generated from plugin-metadata.json by tools/version_gen.py.
#include "version_gen"

#pragma semicolon 1
#pragma newdecls required

public Plugin myinfo =
{
	name = PLUGIN_DISPLAY_NAME,
	author = PLUGIN_AUTHOR,
	description = PLUGIN_DESCRIPTION,
	version = PLUGIN_FULL_VERSION,
	url = PLUGIN_URL
};

#define MAX_PLAYERS 64
#define MAX_NAME_LENGTH 128
#define CONSOLE_USERID -1

#define PERM_COMMS     "admin.comms"
#define PERM_PERMANENT "admin.comms.permanent"

#define TABLE "s2m_comms"

// The two punishments; a silence is both. Also the bits of a mask.
#define COMM_MUTE 0
#define COMM_GAG  1
#define MASK_MUTE    (1 << COMM_MUTE)
#define MASK_GAG     (1 << COMM_GAG)
#define MASK_SILENCE (MASK_MUTE | MASK_GAG)

// The expiry of a punishment for this session only (not stored).
#define SESSION -1

char g_TypeNames[2][] = { "mute", "gag" };

/* ============================================================================
 *   Config (configs/comms/config.json)
 * ========================================================================== */

enum struct Settings
{
	char database[64];
	int refreshSeconds;
	bool activityEnabled;
	bool activityNames;
	bool hudEnabled;        // master toggle for CustomhudManager integration
	bool hudMenu;           // use Panorama HUD for !commsmenu (false: CenterHtmlMenu)
	bool hudToasts;         // show mute/gag notifications via Panorama toasts
	bool hudStatusChip;     // show active mute/gag status chip under round timer
}

Settings g_Settings;

/* ============================================================================
 *   State
 * ========================================================================== */

ISource2ModSQLConnection g_Db;
bool g_DbReady;
char g_DbName[64];

// Stored punishments in force: SteamID64 -> expiry (unix time, 0 for good),
// and the reason; one pair of maps per type.
StringMap g_Active[2];
StringMap g_Reasons[2];

// Session punishments: the user id + 1 of the player in the slot it is for
// (0 for none: user id 0 is a real player, the first on the server) and the
// reason. A slot that changes hands has another user id.
int g_SessionUser[2][MAX_PLAYERS];
char g_SessionReason[2][MAX_PLAYERS][128];

// What each slot had at the last check, to tell a player theirs ran out.
bool g_Had[2][MAX_PLAYERS];

Source2ModTimer g_RefreshTimer;
bool g_RefreshTimerRunning;

bool g_HudLoaded;
CustomHudMenu g_CommsHudMenu[MAX_PLAYERS];
int g_MenuMask[MAX_PLAYERS];
bool g_MenuLift[MAX_PLAYERS];
int g_MenuTargetUser[MAX_PLAYERS];
bool g_ChipShown[MAX_PLAYERS];

int g_CommDurations[] = { SESSION, 10, 30, 60, 1440, 0 };
char g_CommDurationLabels[6][] = { "Session", "10m", "30m", "1h", "1d", "Permanent" };

public void OnPluginStart()
{
	Source2ModTranslations.LoadPhraseFile("common.phrases");
	Source2ModTranslations.LoadPhraseFile("comms.phrases");

	for (int t = 0; t < 2; t++)
	{
		g_Active[t] = new StringMap();
		g_Reasons[t] = new StringMap();
	}

	RegisterConfig();

	RegisterCommsCommand("mute", Cmd_Mute);
	RegisterCommsCommand("gag", Cmd_Gag);
	RegisterCommsCommand("silence", Cmd_Silence);
	RegisterCommsCommand("unmute", Cmd_Unmute);
	RegisterCommsCommand("ungag", Cmd_Ungag);
	RegisterCommsCommand("unsilence", Cmd_Unsilence);
	RegisterCommsCommand("comms", Cmd_Comms);
	RegisterCommsCommand("commsmenu", Cmd_CommsMenu);

	Source2ModHooks.Hook(HookPoint_PlayerChat, OnPlayerChat, false);
	Source2ModHooks.Hook(HookPoint_ClientPutInServer, OnClientPutInServer, true);

	// Expiry, and voice flags the core dropped: checked for everybody every
	// few seconds. Cheap -- a lookup per player.
	Source2ModScheduler.AddTimer(5.0, Timer_Check, 0, TIMER_FLAG_REPEAT);

	g_HudLoaded = Source2ModNatives.LibraryExists("CustomHud");
	Source2ModApi.Log("[Comms] Loaded (CustomHud library=%s, hud=%s, menu=%s, chip=%s)", g_HudLoaded ? "present" : "absent", g_Settings.hudEnabled ? "enabled" : "disabled", g_Settings.hudMenu ? "panorama" : "html", g_Settings.hudStatusChip ? "on" : "off");
}

public void OnPluginEnd()
{
	for (int i = 0; i < MAX_PLAYERS; i++)
		CloseCommsHudMenu(i);
}

public void OnLibraryAdded(const char[] name)
{
	if (Source2ModUtils.Equal(name, "CustomHud"))
	{
		g_HudLoaded = true;
		Source2ModApi.Log("[Comms] CustomHud library detected; Panorama comms menu/chips/toasts active");
	}
}

public void OnLibraryRemoved(const char[] name)
{
	if (Source2ModUtils.Equal(name, "CustomHud"))
	{
		g_HudLoaded = false;
		for (int i = 0; i < MAX_PLAYERS; i++)
		{
			g_CommsHudMenu[i] = null;
			g_ChipShown[i] = false;
		}
		Source2ModApi.Log("[Comms] CustomHud library removed; falling back to CenterHtmlMenu");
	}
}

bool HasHud()
{
	return g_Settings.hudEnabled && g_HudLoaded && CustomHud.IsAvailable();
}

void CloseCommsHudMenu(int slot)
{
	if (slot >= 0 && slot < MAX_PLAYERS && g_CommsHudMenu[slot] != null)
	{
		delete g_CommsHudMenu[slot];
		g_CommsHudMenu[slot] = null;
	}
}

// The bare name, as Source2Mod plugins name their commands ("kick", "!kick").
// A name the engine (or another plugin) already has is registered as
// sm_<name> instead: on the console that full name, in chat "!<name>" all the
// same -- the core takes a chat command without its sm_ prefix (an older core
// needs "!sm_<name>"). Registering the taken bare name would listen on the
// engine's own command (its "exec" of every cfg, "+map" at the start). A
// name of ours from before a hot reload is ours, not taken.
void RegisterCommsCommand(const char[] name, Source2ModChatHandler handler, const char[] permission = PERM_COMMS)
{
	if (Source2ModCommands.Exists(name, true) && !IsOwnCommand(name))
	{
		char prefixed[64];
		Source2ModApi.Format(prefixed, sizeof(prefixed), "sm_%s", name);
		Source2ModCommands.RegisterConCommand(prefixed, handler, permission);
	}
	else
		Source2ModCommands.RegisterConCommand(name, handler, permission);
}

// Ours from before a hot reload: the core keeps the ConCommand and hands it
// back; its help text says so ("Registered command: <name>").
bool IsOwnCommand(const char[] name)
{
	char help[128], expected[128];
	int flags[2];
	if (!Source2ModCommands.GetInfo(name, help, sizeof(help), flags))
		return false;
	Source2ModApi.Format(expected, sizeof(expected), "Registered command: %s", name);
	return Source2ModUtils.Equal(help, expected);
}

void RegisterConfig()
{
	Source2ModConfigDefaults defaults = new Source2ModConfigDefaults();
	defaults.AddString("Database", "default", "The connection of configs/databases.json timed punishments are kept in (MySQL to share them between servers)");
	defaults.AddInt("RefreshSeconds", 60, "How often the punishments in force are read from the database again");
	defaults.AddBool("/Activity/Enabled", true, "Tell everybody in chat who was muted or gagged");
	defaults.AddBool("/Activity/ShowNames", true, "Name the admin in it (false: \"ADMIN\")");
	defaults.AddBool("/Hud/Enabled", true, "Enable optional CustomhudManager integration");
	defaults.AddBool("/Hud/Menu", true, "Use Panorama HUD for !commsmenu (false: CenterHtmlMenu)");
	defaults.AddBool("/Hud/Toasts", true, "Show mute/gag notifications as Panorama toast cards");
	defaults.AddBool("/Hud/StatusChip", true, "Show active mute/gag status chip in the top HUD bar");

	// The handle lives as long as the plugin; OnConfig gets it on every reload.
	defaults.Register("config", OnConfig);
	delete defaults;
}

public void OnConfig(Source2ModConfig config, ConfigChange reason)
{
	ISource2ModJSONValue value = config.Find("/Database");
	if (value != null)
		value.AsString(g_Settings.database, sizeof(g_Settings.database), "default");
	else
		Source2ModUtils.Copy(g_Settings.database, sizeof(g_Settings.database), "default");

	g_Settings.refreshSeconds = Clamp(CfgInt(config, "/RefreshSeconds", 60), 10, 3600);
	g_Settings.activityEnabled = CfgBool(config, "/Activity/Enabled", true);
	g_Settings.activityNames = CfgBool(config, "/Activity/ShowNames", true);
	g_Settings.hudEnabled = CfgBool(config, "/Hud/Enabled", true);
	g_Settings.hudMenu = CfgBool(config, "/Hud/Menu", true);
	g_Settings.hudToasts = CfgBool(config, "/Hud/Toasts", true);
	g_Settings.hudStatusChip = CfgBool(config, "/Hud/StatusChip", true);

	if (g_Db == null || !Source2ModUtils.Equal(g_DbName, g_Settings.database))
		ConnectDatabase();

	if (g_RefreshTimerRunning)
		Source2ModScheduler.KillTimer(g_RefreshTimer);
	g_RefreshTimer = Source2ModScheduler.AddTimer(float(g_Settings.refreshSeconds), Timer_Refresh, 0, TIMER_FLAG_REPEAT);
	g_RefreshTimerRunning = true;
}

int CfgInt(Source2ModConfig config, const char[] pointer, int def)
{
	ISource2ModJSONValue value = config.Find(pointer);
	return value != null ? value.AsInt(def) : def;
}

bool CfgBool(Source2ModConfig config, const char[] pointer, bool def)
{
	ISource2ModJSONValue value = config.Find(pointer);
	return value != null ? value.AsBool(def) : def;
}

int Clamp(int value, int lo, int hi)
{
	return value < lo ? lo : (value > hi ? hi : value);
}

/* ============================================================================
 *   The database
 * ========================================================================== */

void ConnectDatabase()
{
	g_DbReady = false;
	if (g_Db != null)
		delete g_Db;

	Source2ModUtils.Copy(g_DbName, sizeof(g_DbName), g_Settings.database);
	g_Db = Source2ModSQL.CreateNamedConnection(g_DbName);
	if (g_Db == null)
	{
		Source2ModApi.LogError("No connection \"%s\" in configs/databases.json: only session punishments work", g_DbName);
		return;
	}
	g_Db.Connect(OnDbConnected);
}

public void OnDbConnected(bool success, any data)
{
	if (!success)
	{
		Source2ModApi.LogError("Could not connect to the database \"%s\": only session punishments work", g_DbName);
		return;
	}

	if (g_Db.GetDriver() == SQLDriver_MySQL)
	{
		g_Db.Query("CREATE TABLE IF NOT EXISTS " ... TABLE ... " ("
			... "id INT NOT NULL AUTO_INCREMENT PRIMARY KEY, "
			... "steamid VARCHAR(32) NOT NULL DEFAULT '', "
			... "type VARCHAR(8) NOT NULL DEFAULT '', "
			... "name VARCHAR(128) NOT NULL DEFAULT '', "
			... "reason VARCHAR(255) NOT NULL DEFAULT '', "
			... "admin_steamid VARCHAR(32) NOT NULL DEFAULT '', "
			... "admin_name VARCHAR(128) NOT NULL DEFAULT '', "
			... "created INT NOT NULL DEFAULT 0, "
			... "expires INT NOT NULL DEFAULT 0, "
			... "removed INT NOT NULL DEFAULT 0, "
			... "removed_by VARCHAR(128) NOT NULL DEFAULT '', "
			... "INDEX (steamid)) DEFAULT CHARSET=utf8mb4", OnTableReady);
	}
	else
	{
		g_Db.Query("CREATE TABLE IF NOT EXISTS " ... TABLE ... " ("
			... "id INTEGER PRIMARY KEY AUTOINCREMENT, "
			... "steamid TEXT NOT NULL DEFAULT '', "
			... "type TEXT NOT NULL DEFAULT '', "
			... "name TEXT NOT NULL DEFAULT '', "
			... "reason TEXT NOT NULL DEFAULT '', "
			... "admin_steamid TEXT NOT NULL DEFAULT '', "
			... "admin_name TEXT NOT NULL DEFAULT '', "
			... "created INTEGER NOT NULL DEFAULT 0, "
			... "expires INTEGER NOT NULL DEFAULT 0, "
			... "removed INTEGER NOT NULL DEFAULT 0, "
			... "removed_by TEXT NOT NULL DEFAULT '')", OnSqliteTable);
	}
}

public void OnSqliteTable(ISource2ModSQLQuery query, any data)
{
	if (query == null)
	{
		Source2ModApi.LogError("Could not create the table " ... TABLE);
		return;
	}
	g_Db.Query("CREATE INDEX IF NOT EXISTS " ... TABLE ... "_steamid ON " ... TABLE ... " (steamid)", OnTableReady);
}

public void OnTableReady(ISource2ModSQLQuery query, any data)
{
	if (query == null)
	{
		Source2ModApi.LogError("Could not create the table " ... TABLE);
		return;
	}
	g_DbReady = true;
	LoadActive();
}

public void Timer_Refresh(any data)
{
	LoadActive();
}

public void Source2Mod_OnLevelInit(const char[] mapName, const char[] mapEntities, const char[] oldLevel, const char[] landmarkName, bool loadGame, bool background)
{
	LoadActive();
}

// Every stored punishment in force, into fresh maps that replace the old ones.
void LoadActive()
{
	if (!g_DbReady)
		return;
	char query[256];
	Source2ModApi.Format(query, sizeof(query),
		"SELECT steamid, type, expires, reason FROM " ... TABLE ... " WHERE removed = 0 AND (expires = 0 OR expires > %d)",
		Source2ModUtils.GetTime());
	g_Db.Query(query, OnActiveLoaded);
}

public void OnActiveLoaded(ISource2ModSQLQuery query, any data)
{
	if (query == null)
	{
		Source2ModApi.LogError("Could not read the punishments; the ones in memory stay");
		return;
	}

	StringMap active[2], reasons[2];
	for (int t = 0; t < 2; t++)
	{
		active[t] = new StringMap();
		reasons[t] = new StringMap();
	}
	ReadRows(query.GetResultSet(), active, reasons);

	for (int t = 0; t < 2; t++)
	{
		delete g_Active[t];
		delete g_Reasons[t];
		g_Active[t] = active[t];
		g_Reasons[t] = reasons[t];
	}
	CheckAll();
}

// Rows of (steamid, type, expires, reason) into the maps.
void ReadRows(ISource2ModSQLResult rows, StringMap active[2], StringMap reasons[2])
{
	char steamId[32], type[8], reason[256];
	while (rows != null && rows.FetchRow())
	{
		rows.GetString(0, steamId, sizeof(steamId));
		rows.GetString(1, type, sizeof(type));
		int expires = rows.GetInt(2);
		rows.GetString(3, reason, sizeof(reason));
		int t = TypeOf(type);
		if (t != -1 && steamId[0] != '\0')
			AddToCache(active[t], reasons[t], steamId, expires, reason);
	}
}

int TypeOf(const char[] name)
{
	for (int t = 0; t < 2; t++)
		if (Source2ModUtils.Equal(name, g_TypeNames[t]))
			return t;
	return -1;
}

// Two of one SteamID: the one that lasts longer counts.
void AddToCache(StringMap active, StringMap reasons, const char[] steamId, int expires, const char[] reason)
{
	int known;
	if (active.GetValue(steamId, known) && (known == 0 || (expires != 0 && expires <= known)))
		return;
	active.SetValue(steamId, expires);
	reasons.SetString(steamId, reason);
}

/* ============================================================================
 *   Who has what
 * ========================================================================== */

CCSPlayerController Human(int slot)
{
	if (slot < 0 || slot >= MAX_PLAYERS)
		return view_as<CCSPlayerController>(NULL_ENTITY);
	CCSPlayerController player = CCSPlayerController.FromSlot(CPlayerSlot(slot));
	if (player == NULL_ENTITY || player.IsBot())
		return view_as<CCSPlayerController>(NULL_ENTITY);
	return player;
}

void SteamIdOf(int slot, char[] buffer, int maxlen)
{
	Source2ModClients.GetAuthId(CPlayerSlot(slot), AuthIdForm_SteamID64, buffer, maxlen, false);
}

/**
 * Whether the player in `slot` has punishment `t` now: its expiry (SESSION,
 * 0 for good, or a unix time) and reason.
 */
bool Has(int slot, int t, int &expires, char[] reason, int maxlen)
{
	if (Human(slot) == NULL_ENTITY)
		return false;

	int userId = Source2ModClients.GetUserId(CPlayerSlot(slot));
	if (g_SessionUser[t][slot] == userId + 1)
	{
		expires = SESSION;
		Source2ModUtils.Copy(reason, maxlen, g_SessionReason[t][slot]);
		return true;
	}

	char steamId[32];
	SteamIdOf(slot, steamId, sizeof(steamId));
	if (steamId[0] == '\0' || !g_Active[t].GetValue(steamId, expires))
		return false;
	if (expires != 0 && expires <= Source2ModUtils.GetTime())
	{
		g_Active[t].Remove(steamId);
		g_Reasons[t].Remove(steamId);
		return false;
	}
	if (!g_Reasons[t].GetString(steamId, reason, maxlen))
		reason[0] = '\0';
	return true;
}

bool HasAny(int slot, int t)
{
	int expires;
	char reason[4];
	return Has(slot, t, expires, reason, sizeof(reason));
}

// The voice flags of one player as they should be, and a word when a
// punishment of theirs ran out since the last check.
void Check(int slot)
{
	if (Human(slot) == NULL_ENTITY)
	{
		g_Had[COMM_MUTE][slot] = g_Had[COMM_GAG][slot] = false;
		g_ChipShown[slot] = false;
		return;
	}
	for (int t = 0; t < 2; t++)
	{
		bool has = HasAny(slot, t);
		if (g_Had[t][slot] && !has)
		{
			PrintTo(slot, "%t", t == COMM_MUTE ? "Mute Expired" : "Gag Expired");
			if (HasHud() && g_Settings.hudToasts)
				CustomHud.ShowToast(CPlayerSlot(slot), HudToast_Success, "COMMS RESTORED", t == COMM_MUTE ? "Voice mute expired" : "Chat gag expired", 4.0);
		}
		g_Had[t][slot] = has;
	}
	Source2ModVoice.SetVoiceFlags(slot, g_Had[COMM_MUTE][slot] ? view_as<int>(Source2ModVoice_Muted) : view_as<int>(Source2ModVoice_Normal));
	if (HasHud())
	{
		if (g_Settings.hudStatusChip && (g_Had[COMM_MUTE][slot] || g_Had[COMM_GAG][slot]))
		{
			if (g_Had[COMM_MUTE][slot] && g_Had[COMM_GAG][slot])
			{
				CustomHud.ShowStatus(CPlayerSlot(slot), 0, "COMMS", "SILENCED", HudColor_Red);
				g_ChipShown[slot] = true;
			}
			else if (g_Had[COMM_MUTE][slot])
			{
				CustomHud.ShowStatus(CPlayerSlot(slot), 0, "VOICE", "MUTED", HudColor_Red);
				g_ChipShown[slot] = true;
			}
			else if (g_Had[COMM_GAG][slot])
			{
				CustomHud.ShowStatus(CPlayerSlot(slot), 0, "CHAT", "GAGGED", HudColor_Orange);
				g_ChipShown[slot] = true;
			}
		}
		else if (g_ChipShown[slot])
		{
			CustomHud.HideStatus(CPlayerSlot(slot), 0);
			g_ChipShown[slot] = false;
		}
	}
}

void CheckAll()
{
	for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
		Check(i);
}

public void Timer_Check(any data)
{
	CheckAll();
}

/* ============================================================================
 *   Chat and connect
 * ========================================================================== */

// A gagged player's line goes nowhere; they are told why. A "!command" still
// runs: the core dispatched it before the line got here.
public Source2ModAction OnPlayerChat(PlayerChatContext ctx, bool post)
{
	CCSPlayerController player = ctx.controller;
	if (player == NULL_ENTITY || player.IsBot())
		return Action_Ignore;

	int slot = player.GetSlot();
	int expires;
	char reason[256];
	if (!Has(slot, COMM_GAG, expires, reason, sizeof(reason)))
		return Action_Ignore;

	char left[64];
	LeftText(CPlayerSlot(slot), expires, left, sizeof(left));
	if (reason[0] != '\0')
		PrintTo(slot, "%t", "You Are Gagged Reason", left, reason);
	else
		PrintTo(slot, "%t", "You Are Gagged", left);
	if (HasHud() && g_Settings.hudToasts)
		CustomHud.ShowToast(CPlayerSlot(slot), HudToast_Warning, "CHAT GAGGED", left, 3.0);
	return Action_Supersede;
}

// Voice flags at once, and the database asked once more for this SteamID:
// a punishment another server wrote since the last refresh.
public Source2ModAction OnClientPutInServer(ClientPutInServerContext ctx, bool post)
{
	int slot = ctx.slot.Get();
	if (ctx.type != 0 || slot < 0 || slot >= MAX_PLAYERS)
		return Action_Ignore;

	g_Had[COMM_MUTE][slot] = g_Had[COMM_GAG][slot] = false;
	Check(slot);

	if (!g_DbReady)
		return Action_Ignore;
	char steamId[32], escaped[64], query[384];
	ctx.GetXuid(steamId, sizeof(steamId));
	g_Db.Escape(steamId, escaped, sizeof(escaped));
	Source2ModApi.Format(query, sizeof(query),
		"SELECT steamid, type, expires, reason FROM " ... TABLE ... " WHERE removed = 0 AND (expires = 0 OR expires > %d) AND steamid = '%s'",
		Source2ModUtils.GetTime(), escaped);
	g_Db.Query(query, OnPlayerChecked, Source2ModClients.GetUserId(ctx.slot));
	return Action_Ignore;
}

public void OnPlayerChecked(ISource2ModSQLQuery query, any userId)
{
	if (query == null)
		return;
	ReadRows(query.GetResultSet(), g_Active, g_Reasons);
	CPlayerSlot slot = Source2ModClients.FromUserId(userId);
	if (slot.Get() >= 0 && slot.Get() < MAX_PLAYERS)
		Check(slot.Get());
}

/* ============================================================================
 *   Times
 * ========================================================================== */

/**
 * "30", "30m", "2h", "1d", "1w"; 0 for good.
 * @return The minutes, -1 for anything else
 */
int ParseMinutes(const char[] text)
{
	int len = Source2ModUtils.Length(text);
	if (len == 0)
		return -1;
	int unit = 1;
	int digits = len;
	switch (text[len - 1])
	{
		case 'm', 'M': { unit = 1; digits--; }
		case 'h', 'H': { unit = 60; digits--; }
		case 'd', 'D': { unit = 60 * 24; digits--; }
		case 'w', 'W': { unit = 60 * 24 * 7; digits--; }
	}
	if (digits == 0 || digits > 7)
		return -1;
	int value = 0;
	for (int i = 0; i < digits; i++)
	{
		if (text[i] < '0' || text[i] > '9')
			return -1;
		value = value * 10 + (text[i] - '0');
	}
	return value * unit;
}

// "1w 2d 3h 4m", without the parts that are 0; at least "1m".
void FormatDuration(int minutes, char[] buffer, int maxlen)
{
	if (minutes < 1)
		minutes = 1;
	int weeks = minutes / (60 * 24 * 7);
	minutes %= 60 * 24 * 7;
	int days = minutes / (60 * 24);
	minutes %= 60 * 24;
	int hours = minutes / 60;
	minutes %= 60;

	buffer[0] = '\0';
	if (weeks > 0) Source2ModApi.Format(buffer, maxlen, "%s%dw ", buffer, weeks);
	if (days > 0) Source2ModApi.Format(buffer, maxlen, "%s%dd ", buffer, days);
	if (hours > 0) Source2ModApi.Format(buffer, maxlen, "%s%dh ", buffer, hours);
	if (minutes > 0) Source2ModApi.Format(buffer, maxlen, "%s%dm ", buffer, minutes);
	int len = Source2ModUtils.Length(buffer);
	if (len > 0)
		buffer[len - 1] = '\0';
}

// How long a new punishment is: "until they leave", "permanently", "for 2h".
void DurationText(CPlayerSlot reader, int minutes, char[] buffer, int maxlen)
{
	if (minutes == SESSION)
		Source2ModTranslations.FormatPhrase(buffer, maxlen, reader, "For Session");
	else if (minutes == 0)
		Source2ModTranslations.FormatPhrase(buffer, maxlen, reader, "Permanently");
	else
	{
		char span[48];
		FormatDuration(minutes, span, sizeof(span));
		Source2ModTranslations.FormatPhrase(buffer, maxlen, reader, "For Duration", span);
	}
}

// How long one still has: the same, from an expiry.
void LeftText(CPlayerSlot reader, int expires, char[] buffer, int maxlen)
{
	if (expires == SESSION || expires == 0)
		DurationText(reader, expires, buffer, maxlen);
	else
		DurationText(reader, (expires - Source2ModUtils.GetTime() + 59) / 60, buffer, maxlen);
}

/* ============================================================================
 *   Chat and console output
 * ========================================================================== */

// One line in a player's chat, behind the plugin's prefix (the "Prefix"
// phrase, in green). The leading space keeps the client from dropping the
// first colour code.
void ChatTo(int slot, const char[] text)
{
	CCSPlayerController player = Human(slot);
	if (player == NULL_ENTITY)
		return;
	char prefix[64], line[640];
	Source2ModTranslations.Translate("Prefix", CPlayerSlot(slot), prefix, sizeof(prefix));
	Source2ModApi.Format(line, sizeof(line), " %s%s%s %s", CHAT_GREEN, prefix, CHAT_DEFAULT, text);
	player.PrintToChat(line);
}

void PrintTo(int slot, const char[] format, any ...)
{
	char text[512];
	Source2ModTranslations.SetFormatTarget(CPlayerSlot(slot));
	Source2ModApi.Format(text, sizeof(text), format, ...);
	Source2ModTranslations.SetFormatTarget(SOURCE2MOD_LANG_SERVER);
	ChatTo(slot, text);
}

void Reply(Source2ModCommandContext ctx, const char[] format, any ...)
{
	char text[512];
	CPlayerSlot slot = ctx.GetPlayerSlot();
	Source2ModTranslations.SetFormatTarget(slot);
	Source2ModApi.Format(text, sizeof(text), format, ...);
	Source2ModTranslations.SetFormatTarget(SOURCE2MOD_LANG_SERVER);

	if (Human(slot.Get()) == NULL_ENTITY)
		Source2ModCommands.ReplyToCommand(ctx, "%s", text);
	else
		ChatTo(slot.Get(), text);
}

void CallerName(int slot, char[] buffer, int maxlen)
{
	CCSPlayerController player = Human(slot);
	if (player != NULL_ENTITY)
		player.GetPlayerName(buffer, maxlen);
	else
		Source2ModUtils.Copy(buffer, maxlen, "Console");
}

void CallerSteamId(int slot, char[] buffer, int maxlen)
{
	if (Human(slot) != NULL_ENTITY)
		Source2ModPermissions.GetPlayerSteamID(CPlayerSlot(slot), buffer, maxlen);
	else
		Source2ModUtils.Copy(buffer, maxlen, "console");
}

// The phrase of an action on a mask: "Activity Muted", "Activity Unsilenced".
void ActionPhrase(int mask, bool lift, char[] buffer, int maxlen)
{
	char what[16];
	if (lift)
		Source2ModUtils.Copy(what, sizeof(what), mask == MASK_SILENCE ? "Unsilenced" : (mask == MASK_MUTE ? "Unmuted" : "Ungagged"));
	else
		Source2ModUtils.Copy(what, sizeof(what), mask == MASK_SILENCE ? "Silenced" : (mask == MASK_MUTE ? "Muted" : "Gagged"));
	Source2ModApi.Format(buffer, maxlen, "Activity %s", what);
}

/**
 * What an admin did, in everybody's chat (each in their language) and the
 * log: {1} the admin, {2} who, {3} for how long, {4} the reason.
 */
void ShowAction(int admin, int mask, bool lift, const char[] target, int minutes, const char[] reason)
{
	char phrase[48], adminName[MAX_NAME_LENGTH], shown[MAX_NAME_LENGTH], duration[64], text[512];
	ActionPhrase(mask, lift, phrase, sizeof(phrase));
	if (!lift && reason[0] != '\0')
		StrCat(phrase, sizeof(phrase), " Reason");
	CallerName(admin, adminName, sizeof(adminName));

	if (g_Settings.activityEnabled)
	{
		for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
		{
			if (Human(i) == NULL_ENTITY)
				continue;
			if (g_Settings.activityNames || i == admin)
				Source2ModUtils.Copy(shown, sizeof(shown), adminName);
			else
				Source2ModTranslations.Translate("Anonymous Admin", CPlayerSlot(i), shown, sizeof(shown));
			DurationText(CPlayerSlot(i), minutes, duration, sizeof(duration));
			Source2ModTranslations.FormatPhrase(text, sizeof(text), CPlayerSlot(i), phrase, shown, target, duration, reason);
			ChatTo(i, text);
		}
	}

	char steamId[32];
	CallerSteamId(admin, steamId, sizeof(steamId));
	DurationText(SOURCE2MOD_LANG_SERVER, minutes, duration, sizeof(duration));
	Source2ModTranslations.FormatPhrase(text, sizeof(text), SOURCE2MOD_LANG_SERVER, phrase, adminName, target, duration, reason);
	Source2ModApi.Log("(%s) %s", steamId, text);
}

void StrCat(char[] buffer, int maxlen, const char[] text)
{
	Source2ModApi.Format(buffer, maxlen, "%s%s", buffer, text);
}

/* ============================================================================
 *   Arguments
 *
 * Split here rather than by the engine: its tokenizer breaks at ':' as well,
 * so a SteamID target ("STEAM_1:0:12345") or a reason with a colon would
 * arrive in pieces. ArgS() is the line after the command as it was typed; it
 * is split on spaces, a "quoted" part kept whole. Argument 1 is the first.
 * ========================================================================== */

bool FindArg(const char[] line, int index, int &start, int &length)
{
	int pos = 0, current = 0;
	while (line[pos] != '\0')
	{
		while (line[pos] == ' ' || line[pos] == '\t')
			pos++;
		if (line[pos] == '\0')
			break;

		current++;
		bool quoted = line[pos] == '"';
		int begin = quoted ? pos + 1 : pos;
		int end = begin;
		while (line[end] != '\0' && (quoted ? line[end] != '"' : (line[end] != ' ' && line[end] != '\t')))
			end++;

		if (current == index)
		{
			start = begin;
			length = end - begin;
			return true;
		}
		pos = (quoted && line[end] == '"') ? end + 1 : end;
	}
	return false;
}

int CountArgs(const char[] line)
{
	int count = 0, start, length;
	while (FindArg(line, count + 1, start, length))
		count++;
	return count;
}

void GetArg(const char[] line, int index, char[] buffer, int maxlen)
{
	int start, length;
	buffer[0] = '\0';
	if (!FindArg(line, index, start, length))
		return;
	int n = length < maxlen - 1 ? length : maxlen - 1;
	for (int i = 0; i < n; i++)
		buffer[i] = line[start + i];
	buffer[n] = '\0';
}

// From argument `from` on: one "quoted" argument without its quotes, else
// the rest of the line as typed.
void RestOf(const char[] line, int from, char[] buffer, int maxlen)
{
	int start, length;
	buffer[0] = '\0';
	if (!FindArg(line, from, start, length))
		return;
	if (CountArgs(line) == from)
	{
		GetArg(line, from, buffer, maxlen);
		return;
	}
	if (start > 0 && line[start - 1] == '"')
		start--;
	Source2ModUtils.Copy(buffer, maxlen, line[start]);
}

/* ============================================================================
 *   Punishing
 * ========================================================================== */

public void Cmd_Mute(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)    { Punish(ctx, args, MASK_MUTE, "Mute Usage"); }
public void Cmd_Gag(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)     { Punish(ctx, args, MASK_GAG, "Gag Usage"); }
public void Cmd_Silence(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post) { Punish(ctx, args, MASK_SILENCE, "Silence Usage"); }

/**
 * <target> [time] [reason]. The second argument is a time when it reads as
 * one ("30", "2h", "0"); anything else starts the reason, and the
 * punishment lasts this session only.
 */
void Punish(Source2ModCommandContext ctx, Source2ModCommandArgs args, int mask, const char[] usage)
{
	char line[512], pattern[128], timeText[32], reason[256];
	args.ArgS(line, sizeof(line));
	if (CountArgs(line) < 1)
	{
		int caller = ctx.GetPlayerSlot().Get();
		if (Human(caller) != NULL_ENTITY)
		{
			g_MenuMask[caller] = mask;
			g_MenuLift[caller] = false;
			OpenCommsPlayersMenu(caller);
			return;
		}
		Reply(ctx, "%t", usage);
		return;
	}
	GetArg(line, 1, pattern, sizeof(pattern));
	GetArg(line, 2, timeText, sizeof(timeText));

	int minutes = timeText[0] != '\0' ? ParseMinutes(timeText) : -1;
	if (minutes >= 0)
		RestOf(line, 3, reason, sizeof(reason));
	else
	{
		minutes = SESSION;
		RestOf(line, 2, reason, sizeof(reason));
	}

	int admin = ctx.GetPlayerSlot().Get();
	if (minutes == 0 && Human(admin) != NULL_ENTITY && !Source2ModPermissions.PlayerHasPermission(CPlayerSlot(admin), PERM_PERMANENT))
	{
		Reply(ctx, "%t", "No Permanent");
		return;
	}
	if (minutes != SESSION && !g_DbReady)
	{
		Reply(ctx, "%t", "Database Not Ready");
		return;
	}

	int targets[MAX_PLAYERS];
	char name[128];
	bool isPhrase;
	int count = Source2ModTargeting.ProcessTargetString(pattern, ctx.GetPlayerSlot(), Target_NoBots, targets, MAX_PLAYERS, name, sizeof(name), isPhrase);
	if (count <= 0)
	{
		char error[128];
		Source2ModTargeting.GetTargetErrorPhrase(count, error, sizeof(error));
		Reply(ctx, "%t", error);
		return;
	}

	for (int i = 0; i < count; i++)
		PunishOne(admin, targets[i], mask, minutes, reason);

	// The activity names the group as the core put it ("all terrorists"),
	// in each reader's language when it is a phrase.
	char target[128];
	if (isPhrase)
		Source2ModTranslations.Translate(name, SOURCE2MOD_LANG_SERVER, target, sizeof(target));
	else
		Source2ModUtils.Copy(target, sizeof(target), name);
	ShowAction(admin, mask, false, target, minutes, reason);
}

void PunishOne(int admin, int slot, int mask, int minutes, const char[] reason)
{
	char steamId[32], name[MAX_NAME_LENGTH];
	SteamIdOf(slot, steamId, sizeof(steamId));
	CCSPlayerController.FromSlot(CPlayerSlot(slot)).GetPlayerName(name, sizeof(name));
	int userId = Source2ModClients.GetUserId(CPlayerSlot(slot));
	int expires = minutes == SESSION ? SESSION : (minutes == 0 ? 0 : Source2ModUtils.GetTime() + minutes * 60);

	for (int t = 0; t < 2; t++)
	{
		if (!(mask & (1 << t)))
			continue;

		// A stored one needs the SteamID; without it (still connecting) it is
		// this session's.
		if (expires == SESSION || steamId[0] == '\0')
		{
			g_SessionUser[t][slot] = userId + 1;
			Source2ModUtils.Copy(g_SessionReason[t][slot], sizeof(g_SessionReason[][]), reason);
			continue;
		}
		AddToCache(g_Active[t], g_Reasons[t], steamId, expires, reason);
		StoreRow(admin, steamId, t, name, expires, reason);
	}

	// The player hears about it in their language, and now.
	char left[64], text[384];
	DurationText(CPlayerSlot(slot), minutes, left, sizeof(left));
	char phrase[48];
	Source2ModApi.Format(phrase, sizeof(phrase), "You Were %s", mask == MASK_SILENCE ? "Silenced" : (mask == MASK_MUTE ? "Muted" : "Gagged"));
	Source2ModTranslations.FormatPhrase(text, sizeof(text), CPlayerSlot(slot), phrase, left);
	ChatTo(slot, text);
	if (HasHud() && g_Settings.hudToasts)
		CustomHud.ShowToast(CPlayerSlot(slot), HudToast_Danger, "COMMS RESTRICTED", text, 5.0);
	Check(slot);
}

void StoreRow(int admin, const char[] steamId, int t, const char[] name, int expires, const char[] reason)
{
	char adminName[MAX_NAME_LENGTH], adminSteamId[32];
	CallerName(admin, adminName, sizeof(adminName));
	CallerSteamId(admin, adminSteamId, sizeof(adminSteamId));

	char eSteam[64], eName[2 * MAX_NAME_LENGTH + 1], eReason[512], eAdminSteam[64], eAdminName[2 * MAX_NAME_LENGTH + 1];
	g_Db.Escape(steamId, eSteam, sizeof(eSteam));
	g_Db.Escape(name, eName, sizeof(eName));
	g_Db.Escape(reason, eReason, sizeof(eReason));
	g_Db.Escape(adminSteamId, eAdminSteam, sizeof(eAdminSteam));
	g_Db.Escape(adminName, eAdminName, sizeof(eAdminName));

	char query[2048];
	Source2ModApi.Format(query, sizeof(query),
		"INSERT INTO " ... TABLE ... " (steamid, type, name, reason, admin_steamid, admin_name, created, expires) VALUES ('%s', '%s', '%s', '%s', '%s', '%s', %d, %d)",
		eSteam, g_TypeNames[t], eName, eReason, eAdminSteam, eAdminName, Source2ModUtils.GetTime(), expires);
	g_Db.Query(query, OnRowStored);
}

public void OnRowStored(ISource2ModSQLQuery query, any data)
{
	if (query == null)
		Source2ModApi.LogError("Could not write a punishment to the database; it holds until the next refresh only");
}

/* ============================================================================
 *   Lifting
 * ========================================================================== */

public void Cmd_Unmute(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)    { Lift(ctx, args, MASK_MUTE, "Unmute Usage"); }
public void Cmd_Ungag(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)     { Lift(ctx, args, MASK_GAG, "Ungag Usage"); }
public void Cmd_Unsilence(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post) { Lift(ctx, args, MASK_SILENCE, "Unsilence Usage"); }

/**
 * <target|steamid>: the players the pattern means, or -- when it matches
 * nobody on the server -- a SteamID in any form, for somebody who left.
 */
void Lift(Source2ModCommandContext ctx, Source2ModCommandArgs args, int mask, const char[] usage)
{
	char line[512], pattern[128];
	args.ArgS(line, sizeof(line));
	if (CountArgs(line) < 1)
	{
		int caller = ctx.GetPlayerSlot().Get();
		if (Human(caller) != NULL_ENTITY)
		{
			g_MenuMask[caller] = mask;
			g_MenuLift[caller] = true;
			OpenCommsPlayersMenu(caller);
			return;
		}
		Reply(ctx, "%t", usage);
		return;
	}
	GetArg(line, 1, pattern, sizeof(pattern));
	int admin = ctx.GetPlayerSlot().Get();

	int targets[MAX_PLAYERS];
	char name[128];
	bool isPhrase;
	int count = Source2ModTargeting.ProcessTargetString(pattern, ctx.GetPlayerSlot(), Target_NoBots, targets, MAX_PLAYERS, name, sizeof(name), isPhrase);
	if (count > 0)
	{
		char steamId[32];
		for (int i = 0; i < count; i++)
		{
			for (int t = 0; t < 2; t++)
				if (mask & (1 << t))
					g_SessionUser[t][targets[i]] = 0;
			SteamIdOf(targets[i], steamId, sizeof(steamId));
			LiftStored(admin, steamId, mask);
			Check(targets[i]);
		}
		char target[128];
		if (isPhrase)
			Source2ModTranslations.Translate(name, SOURCE2MOD_LANG_SERVER, target, sizeof(target));
		else
			Source2ModUtils.Copy(target, sizeof(target), name);
		ShowAction(admin, mask, true, target, SESSION, "");
		return;
	}

	char steamId[32];
	if (!Source2ModClients.ConvertSteamId(pattern, AuthIdForm_SteamID64, steamId, sizeof(steamId)))
	{
		char error[128];
		Source2ModTargeting.GetTargetErrorPhrase(count, error, sizeof(error));
		Reply(ctx, "%t", error);
		return;
	}
	if (!g_DbReady)
	{
		Reply(ctx, "%t", "Database Not Ready");
		return;
	}
	LiftStored(admin, steamId, mask);
	ShowAction(admin, mask, true, steamId, SESSION, "");
}

// Out of memory at once; the rows are marked, not deleted.
void LiftStored(int admin, const char[] steamId, int mask)
{
	if (steamId[0] == '\0')
		return;
	for (int t = 0; t < 2; t++)
	{
		if (!(mask & (1 << t)))
			continue;
		g_Active[t].Remove(steamId);
		g_Reasons[t].Remove(steamId);
	}
	if (!g_DbReady)
		return;

	char adminName[MAX_NAME_LENGTH], eAdmin[2 * MAX_NAME_LENGTH + 1], eSteam[64], types[32], query[512];
	CallerName(admin, adminName, sizeof(adminName));
	g_Db.Escape(adminName, eAdmin, sizeof(eAdmin));
	g_Db.Escape(steamId, eSteam, sizeof(eSteam));
	Source2ModUtils.Copy(types, sizeof(types), mask == MASK_SILENCE ? "'mute', 'gag'" : (mask == MASK_MUTE ? "'mute'" : "'gag'"));
	Source2ModApi.Format(query, sizeof(query),
		"UPDATE " ... TABLE ... " SET removed = %d, removed_by = '%s' WHERE removed = 0 AND steamid = '%s' AND type IN (%s)",
		Source2ModUtils.GetTime(), eAdmin, eSteam, types);
	g_Db.Query(query, OnRowStored);
}

/* ============================================================================
 *   comms
 * ========================================================================== */

// Everybody on the server who is muted or gagged, and for how long.
public void Cmd_Comms(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)
{
	CPlayerSlot reader = ctx.GetPlayerSlot();
	CCSPlayerController caller = Human(reader.Get());
	char line[512], name[MAX_NAME_LENGTH], reason[256], left[64], kind[32];
	int shown = 0;

	for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
	{
		if (Human(i) == NULL_ENTITY)
			continue;
		for (int t = 0; t < 2; t++)
		{
			int expires;
			if (!Has(i, t, expires, reason, sizeof(reason)))
				continue;
			CCSPlayerController.FromSlot(CPlayerSlot(i)).GetPlayerName(name, sizeof(name));
			LeftText(caller != NULL_ENTITY ? reader : SOURCE2MOD_LANG_SERVER, expires, left, sizeof(left));
			Source2ModUtils.Copy(kind, sizeof(kind), g_TypeNames[t]);
			Source2ModApi.Format(line, sizeof(line), "  %-32s %-5s %s%s%s", name, kind, left, reason[0] != '\0' ? " -- " : "", reason);
			if (caller != NULL_ENTITY)
				caller.PrintToConsole(line);
			else
				Source2ModCommands.ReplyToCommand(ctx, "%s", line);
			shown++;
		}
	}

	if (shown == 0)
		Reply(ctx, "%t", "Nobody Punished");
	else if (caller != NULL_ENTITY && ctx.IsFromChat())
		Reply(ctx, "%t", "See Console");
}

/* ============================================================================
 *   Comms Menu (Panorama HUD with CenterHtmlMenu fallback)
 * ========================================================================== */

public void Cmd_CommsMenu(Source2ModCommandContext ctx, Source2ModCommandArgs args, bool post)
{
	int slot = ctx.GetPlayerSlot().Get();
	if (Human(slot) == NULL_ENTITY)
		return;
	OpenCommsMainMenu(slot);
}

void OpenCommsMainMenu(int slot)
{
	if (HasHud() && g_Settings.hudMenu)
	{
		CloseCommsHudMenu(slot);
		CustomHudMenu menu = new CustomHudMenu("COMMS MANAGEMENT");
		menu.Position = HudMenu_Left;
		menu.DimBackground = false;
		menu.CaptureInput = false;
		menu.CaptureWhenDead = true;
		menu.AddOption("Mute Player\nVOICE", HudComms_Action, MASK_MUTE);
		menu.AddOption("Gag Player\nCHAT", HudComms_Action, MASK_GAG);
		menu.AddOption("Silence Player\nVOICE + CHAT", HudComms_Action, MASK_SILENCE);
		menu.AddOption("Unmute Player\nRESTORE", HudComms_Action, MASK_MUTE | 16);
		menu.AddOption("Ungag Player\nRESTORE", HudComms_Action, MASK_GAG | 16);
		menu.AddOption("Unsilence Player\nRESTORE", HudComms_Action, MASK_SILENCE | 16);
		g_CommsHudMenu[slot] = menu;
		menu.Open(CPlayerSlot(slot));
		return;
	}

	CenterHtmlMenu menu = new CenterHtmlMenu("Comms Management");
	menu.PostSelect = PostSelect_Close;
	menu.OnEnd(CommsMenu_End);
	menu.AddMenuOption("Mute Player", HtmlComms_Action, MASK_MUTE);
	menu.AddMenuOption("Gag Player", HtmlComms_Action, MASK_GAG);
	menu.AddMenuOption("Silence Player", HtmlComms_Action, MASK_SILENCE);
	menu.AddMenuOption("Unmute Player", HtmlComms_Action, MASK_MUTE | 16);
	menu.AddMenuOption("Ungag Player", HtmlComms_Action, MASK_GAG | 16);
	menu.AddMenuOption("Unsilence Player", HtmlComms_Action, MASK_SILENCE | 16);
	Source2ModMenus.OpenCenterHtmlMenu(CCSPlayerController.FromSlot(CPlayerSlot(slot)), menu);
}

public void CommsMenu_End(CCSPlayerController player, CenterHtmlMenu menu, CenterHtmlMenuEnd reason)
{
	delete menu;
}

public void HudComms_Action(CCSPlayerController player, CustomHudMenu menu, int option, any data)
{
	int slot = player.GetSlot();
	g_MenuMask[slot] = data & 3;
	g_MenuLift[slot] = (data & 16) != 0;
	Source2ModScheduler.NextFrame(Task_OpenCommsPlayers, Source2ModClients.GetUserId(CPlayerSlot(slot)));
}

public void HtmlComms_Action(CCSPlayerController player, CenterHtmlMenu menu, int option, any data)
{
	int slot = player.GetSlot();
	g_MenuMask[slot] = data & 3;
	g_MenuLift[slot] = (data & 16) != 0;
	Source2ModScheduler.NextFrame(Task_OpenCommsPlayers, Source2ModClients.GetUserId(CPlayerSlot(slot)));
}

public void Task_OpenCommsPlayers(any userId)
{
	CPlayerSlot s = Source2ModClients.FromUserId(userId);
	if (s.Get() >= 0 && Human(s.Get()) != NULL_ENTITY)
		OpenCommsPlayersMenu(s.Get());
}

void OpenCommsPlayersMenu(int slot)
{
	char title[48];
	if (g_MenuLift[slot])
		Source2ModUtils.Copy(title, sizeof(title), g_MenuMask[slot] == MASK_SILENCE ? "UNSILENCE PLAYER" : (g_MenuMask[slot] == MASK_MUTE ? "UNMUTE PLAYER" : "UNGAG PLAYER"));
	else
		Source2ModUtils.Copy(title, sizeof(title), g_MenuMask[slot] == MASK_SILENCE ? "SILENCE PLAYER" : (g_MenuMask[slot] == MASK_MUTE ? "MUTE PLAYER" : "GAG PLAYER"));

	if (HasHud())
	{
		CloseCommsHudMenu(slot);
		CustomHudMenu menu = new CustomHudMenu(title);
		menu.Position = HudMenu_Left;
		menu.DimBackground = false;
		menu.CaptureInput = false;
		menu.CaptureWhenDead = true;

		char name[MAX_NAME_LENGTH], label[192], sub[32];
		int count = 0;
		for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
		{
			CCSPlayerController p = Human(i);
			if (p == NULL_ENTITY)
				continue;
			bool muted = HasAny(i, COMM_MUTE);
			bool gagged = HasAny(i, COMM_GAG);
			if (g_MenuLift[slot] && !((g_MenuMask[slot] & MASK_MUTE) && muted) && !((g_MenuMask[slot] & MASK_GAG) && gagged))
				continue;
			p.GetPlayerName(name, sizeof(name));
			bool immune = (i != slot) && !Source2ModPermissions.CanTarget(CPlayerSlot(slot), CPlayerSlot(i));
			if (immune) Source2ModUtils.Copy(sub, sizeof(sub), "IMMUNE");
			else if (muted && gagged) Source2ModUtils.Copy(sub, sizeof(sub), "SILENCED");
			else if (muted) Source2ModUtils.Copy(sub, sizeof(sub), "MUTED");
			else if (gagged) Source2ModUtils.Copy(sub, sizeof(sub), "GAGGED");
			else Source2ModUtils.Copy(sub, sizeof(sub), "ACTIVE");
			Source2ModApi.Format(label, sizeof(label), "%s\n%s", name, sub);
			menu.AddOption(label, HudComms_Player, Source2ModClients.GetUserId(CPlayerSlot(i)), immune);
			count++;
		}
		if (count == 0)
			menu.AddOption("No players available", HudComms_Player, -1, true);
		g_CommsHudMenu[slot] = menu;
		menu.Open(CPlayerSlot(slot));
		return;
	}

	CenterHtmlMenu menu = new CenterHtmlMenu(title);
	menu.PostSelect = PostSelect_Close;
	menu.OnEnd(CommsMenu_End);
	char name[MAX_NAME_LENGTH];
	int count = 0;
	for (int i = 0; i < MaxClients && i < MAX_PLAYERS; i++)
	{
		CCSPlayerController p = Human(i);
		if (p == NULL_ENTITY)
			continue;
		bool muted = HasAny(i, COMM_MUTE);
		bool gagged = HasAny(i, COMM_GAG);
		if (g_MenuLift[slot] && !((g_MenuMask[slot] & MASK_MUTE) && muted) && !((g_MenuMask[slot] & MASK_GAG) && gagged))
			continue;
		p.GetPlayerName(name, sizeof(name));
		bool immune = (i != slot) && !Source2ModPermissions.CanTarget(CPlayerSlot(slot), CPlayerSlot(i));
		menu.AddMenuOption(name, HtmlComms_Player, Source2ModClients.GetUserId(CPlayerSlot(i)), immune);
		count++;
	}
	if (count == 0)
		menu.AddMenuOption("No players available", HtmlComms_Player, -1, true);
	Source2ModMenus.OpenCenterHtmlMenu(CCSPlayerController.FromSlot(CPlayerSlot(slot)), menu);
}

public void HudComms_Player(CCSPlayerController player, CustomHudMenu menu, int option, any data)
{
	int slot = player.GetSlot();
	if (data < 0)
	{
		CloseCommsHudMenu(slot);
		return;
	}
	g_MenuTargetUser[slot] = data;
	if (g_MenuLift[slot])
	{
		CloseCommsHudMenu(slot);
		ExecuteCommsMenu(slot, SESSION);
	}
	else
		Source2ModScheduler.NextFrame(Task_OpenCommsDuration, Source2ModClients.GetUserId(CPlayerSlot(slot)));
}

public void HtmlComms_Player(CCSPlayerController player, CenterHtmlMenu menu, int option, any data)
{
	int slot = player.GetSlot();
	if (data < 0)
		return;
	g_MenuTargetUser[slot] = data;
	if (g_MenuLift[slot])
		ExecuteCommsMenu(slot, SESSION);
	else
		Source2ModScheduler.NextFrame(Task_OpenCommsDuration, Source2ModClients.GetUserId(CPlayerSlot(slot)));
}

public void Task_OpenCommsDuration(any userId)
{
	CPlayerSlot s = Source2ModClients.FromUserId(userId);
	if (s.Get() >= 0 && Human(s.Get()) != NULL_ENTITY)
		OpenCommsDurationMenu(s.Get());
}

void OpenCommsDurationMenu(int slot)
{
	bool canPerm = Source2ModPermissions.PlayerHasPermission(CPlayerSlot(slot), PERM_PERMANENT);
	if (HasHud() && g_Settings.hudMenu)
	{
		CloseCommsHudMenu(slot);
		CustomHudMenu menu = new CustomHudMenu("COMMS DURATION");
		menu.Position = HudMenu_Left;
		menu.Grid = true;
		menu.DimBackground = false;
		menu.CaptureInput = false;
		menu.CaptureWhenDead = true;
		char label[48];
		for (int i = 0; i < sizeof(g_CommDurations); i++)
		{
			bool disabled = (g_CommDurations[i] == 0 && !canPerm) || (g_CommDurations[i] != SESSION && !g_DbReady);
			Source2ModApi.Format(label, sizeof(label), "%s\n%s", g_CommDurationLabels[i], g_CommDurations[i] == SESSION ? "TEMP" : (g_CommDurations[i] == 0 ? "FOREVER" : "TIMED"));
			menu.AddOption(label, HudComms_Duration, g_CommDurations[i], disabled);
		}
		g_CommsHudMenu[slot] = menu;
		menu.Open(CPlayerSlot(slot));
		return;
	}

	CenterHtmlMenu menu = new CenterHtmlMenu("Comms Duration");
	menu.PostSelect = PostSelect_Close;
	menu.OnEnd(CommsMenu_End);
	for (int i = 0; i < sizeof(g_CommDurations); i++)
	{
		bool disabled = (g_CommDurations[i] == 0 && !canPerm) || (g_CommDurations[i] != SESSION && !g_DbReady);
		menu.AddMenuOption(g_CommDurationLabels[i], HtmlComms_Duration, g_CommDurations[i], disabled);
	}
	Source2ModMenus.OpenCenterHtmlMenu(CCSPlayerController.FromSlot(CPlayerSlot(slot)), menu);
}

public void HudComms_Duration(CCSPlayerController player, CustomHudMenu menu, int option, any data)
{
	int slot = player.GetSlot();
	CloseCommsHudMenu(slot);
	ExecuteCommsMenu(slot, data);
}

public void HtmlComms_Duration(CCSPlayerController player, CenterHtmlMenu menu, int option, any data)
{
	ExecuteCommsMenu(player.GetSlot(), data);
}

void ExecuteCommsMenu(int admin, int minutes)
{
	if (!Source2ModPermissions.PlayerHasPermission(CPlayerSlot(admin), PERM_COMMS))
		return;
	CPlayerSlot targetSlot = Source2ModClients.FromUserId(g_MenuTargetUser[admin]);
	int target = targetSlot.Get();
	if (target < 0 || Human(target) == NULL_ENTITY)
		return;
	if (target != admin && !Source2ModPermissions.CanTarget(CPlayerSlot(admin), targetSlot))
		return;

	char name[MAX_NAME_LENGTH];
	Human(target).GetPlayerName(name, sizeof(name));

	if (g_MenuLift[admin])
	{
		for (int t = 0; t < 2; t++)
			if (g_MenuMask[admin] & (1 << t))
				g_SessionUser[t][target] = 0;
		char steamId[32];
		SteamIdOf(target, steamId, sizeof(steamId));
		LiftStored(admin, steamId, g_MenuMask[admin]);
		Check(target);
		ShowAction(admin, g_MenuMask[admin], true, name, SESSION, "");
		if (HasHud() && g_Settings.hudToasts)
			CustomHud.ShowToast(targetSlot, HudToast_Success, "COMMS RESTORED", "Restriction lifted by admin", 4.0);
		return;
	}

	if (minutes == 0 && !Source2ModPermissions.PlayerHasPermission(CPlayerSlot(admin), PERM_PERMANENT))
		return;
	if (minutes != SESSION && !g_DbReady)
		return;

	PunishOne(admin, target, g_MenuMask[admin], minutes, "");
	ShowAction(admin, g_MenuMask[admin], false, name, minutes, "");
}
