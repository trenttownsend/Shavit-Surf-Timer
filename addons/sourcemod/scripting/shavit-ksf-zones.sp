/*
 * shavit's Timer - KSF JSON Zones & Map Rules
 *
 * Loads map zones, boosters, teleports, trigger/brush edits, and movement rules
 * directly from unofficial-ksf-zones JSON files using pure-SourcePawn sm-json.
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
 */

#include <sourcemod>
#include <sdktools>
#include <sdkhooks>
#include <convar_class>
#include <json>

#include <shavit/core>
#include <shavit/zones>

#pragma semicolon 1
#pragma newdecls required
#pragma dynamic 262144

#define BOX_MODEL "models/props/cs_office/vending_machine.mdl"
#define EF_NODRAW 32
#define SOLID_BSP 1
#define PI_VAL 3.14159265358979323846
#define RAD2DEG (180.0 / PI_VAL)
#define DEG2RAD (PI_VAL / 180.0)

enum struct BoxArea
{
	float lo[3];
	float hi[3];
	int param;
}

enum struct BoosterDef
{
	float lo[3];
	float hi[3];
	float push[3];
	float pitch;
	float yaw;
	float speed;
	bool once;
	bool stops;
	bool basevel;
	bool untilLanding;
}

enum struct TeleportDef
{
	float lo[3];
	float hi[3];
	float dest[3];
	bool isShift;
	bool stops;
}

enum struct TriggerEditDef
{
	char model[32];
	bool hasOff;
	bool hasOn;
	float onDelay;
	bool forEverybody;
	bool hasSpeed;
	float speed;
	bool hasPush;
	float pitch;
	float yaw;
	float pushSpeed;
	bool hasTo;
	float dest[3];
	bool hasMoved;
	float moved[3];
	bool hasBox;
	float lo[3];
	float hi[3];
}

enum struct BrushEditDef
{
	char model[32];
	bool hasOff;
	bool hasSolid;
	bool solid;
	bool hasMoved;
	float moved[3];
}

Convar gCV_Enable = null;
Convar gCV_Dir = null;
Convar gCV_Edits = null;
Convar gCV_Rules = null;
Convar gCV_UnloadSQL = null;

ConVar sv_maxvelocity = null;
bool gB_HasMaxVel = false;
float gF_MaxVel = 3500.0;
float gF_OrigMaxVel = 3500.0;
bool gB_SettingMaxVel = false;

char gS_Map[PLATFORM_MAX_PATH];
char gS_LoadedMap[PLATFORM_MAX_PATH];
bool gB_HasMapData = false;
bool gB_ZonesReady = false;
bool gB_Late = false;
bool gB_StartsStop = false;

ArrayList gA_Zones = null;
ArrayList gA_Boosters = null;
ArrayList gA_Teleports = null;
ArrayList gA_TriggerEdits = null;
ArrayList gA_BrushEdits = null;
ArrayList gA_HopLimits = null;
ArrayList gA_NoCrouch = null;
ArrayList gA_SpawnedEnts = null;

bool gB_TrackStartLimit[TRACKS_SIZE];
bool gB_StageStartLimit[MAX_STAGES + 1];

// Per-client movement rule state
bool gB_WasOnGround[MAXPLAYERS + 1];
int gI_LastLandTick[MAXPLAYERS + 1];
int gI_LastJumpTick[MAXPLAYERS + 1];
bool gB_Rehopped[MAXPLAYERS + 1];
int gI_HopStreak[MAXPLAYERS + 1];
float gF_LastHopTime[MAXPLAYERS + 1];
bool gB_CustomBoostLanded[MAXPLAYERS + 1][64];
int gI_CustomBoostEnt[64];
int gI_CustomBoostIdx[64];
int gI_CustomBoostCount = 0;
int gI_ShiftTeleEnt[64];
int gI_ShiftTeleIdx[64];
int gI_ShiftTeleCount = 0;

public Plugin myinfo =
{
	name = "[shavit-surf] KSF JSON Zones & Map Rules",
	author = "trenttownsend",
	description = "Loads KSF zones, map edits, and movement rules from unofficial-ksf-zones JSON files.",
	version = SHAVIT_SURF_VERSION,
	url = "https://github.com/trenttownsend/Shavit-Surf-Timer"
};

public APLRes AskPluginLoad2(Handle myself, bool late, char[] error, int err_max)
{
	gB_Late = late;
	RegPluginLibrary("shavit-ksf-zones");
	return APLRes_Success;
}

public void OnPluginStart()
{
	gCV_Enable = new Convar("shavit_ksf_enable", "1", "Load map zones from unofficial-ksf-zones JSON files.", 0, true, 0.0, true, 1.0);
	gCV_Dir = new Convar("shavit_ksf_dir", "unofficial-ksf-zones/zones", "Path under addons/sourcemod/data/ containing <map>.json files.");
	gCV_Edits = new Convar("shavit_ksf_edits", "1", "Apply KSF map edits (max_speed, boosters, teleports, trigger/brush changes).", 0, true, 0.0, true, 1.0);
	gCV_Rules = new Convar("shavit_ksf_rules", "1", "Enforce KSF movement rules (start_limit, hop_limit, nocrouch, starts_stop).", 0, true, 0.0, true, 1.0);
	gCV_UnloadSQL = new Convar("shavit_ksf_unload_sql", "1", "Unload existing SQL/prebuilt zones when a KSF JSON file is found for the map.", 0, true, 0.0, true, 1.0);

	Convar.AutoExecConfig();

	sv_maxvelocity = FindConVar("sv_maxvelocity");
	if (sv_maxvelocity != null)
	{
		gF_OrigMaxVel = sv_maxvelocity.FloatValue;
		sv_maxvelocity.AddChangeHook(OnMaxVelChanged);
	}

	HookEvent("round_start", Event_RoundStart, EventHookMode_PostNoCopy);
	RegAdminCmd("sm_ksf_reload", Command_Reload, ADMFLAG_RCON, "Reload KSF JSON zones and map edits for the current map.");

	gA_Zones = new ArrayList(sizeof(zone_cache_t));
	gA_Boosters = new ArrayList(sizeof(BoosterDef));
	gA_Teleports = new ArrayList(sizeof(TeleportDef));
	gA_TriggerEdits = new ArrayList(sizeof(TriggerEditDef));
	gA_BrushEdits = new ArrayList(sizeof(BrushEditDef));
	gA_HopLimits = new ArrayList(sizeof(BoxArea));
	gA_NoCrouch = new ArrayList(sizeof(BoxArea));
	gA_SpawnedEnts = new ArrayList();

	if (gB_Late)
	{
		gB_ZonesReady = true;
	}
}

public void OnMapStart()
{
	PrecacheModel(BOX_MODEL);
	GetLowercaseMapName(gS_Map);
	gS_LoadedMap[0] = '\0';
	gB_HasMapData = false;
	gB_HasMaxVel = false;
	gB_ZonesReady = false;
	gI_CustomBoostCount = 0;
	gI_ShiftTeleCount = 0;
	gA_SpawnedEnts.Clear();

	for (int i = 1; i <= MaxClients; i++)
	{
		ResetClientState(i);
	}
}

public void OnMapEnd()
{
	gB_ZonesReady = false;
	gB_HasMapData = false;

	if (gB_HasMaxVel && sv_maxvelocity != null)
	{
		gB_HasMaxVel = false;
		gB_SettingMaxVel = true;
		sv_maxvelocity.FloatValue = gF_OrigMaxVel;
		gB_SettingMaxVel = false;
	}
}

public void OnClientPutInServer(int client)
{
	ResetClientState(client);
}

public void OnClientDisconnect(int client)
{
	ResetClientState(client);
}

void ResetClientState(int client)
{
	gB_WasOnGround[client] = false;
	gI_LastLandTick[client] = 0;
	gI_LastJumpTick[client] = 0;
	gB_Rehopped[client] = false;
	gI_HopStreak[client] = 0;
	gF_LastHopTime[client] = 0.0;

	for (int i = 0; i < 64; i++)
	{
		gB_CustomBoostLanded[client][i] = false;
	}
}

public void OnConfigsExecuted()
{
	GetLowercaseMapName(gS_Map);

	if (sv_maxvelocity != null && !gB_HasMaxVel)
	{
		gF_OrigMaxVel = sv_maxvelocity.FloatValue;
	}

	if (!StrEqual(gS_Map, gS_LoadedMap))
	{
		LoadMapJson(gS_Map);
	}

	if (gB_HasMapData)
	{
		if (gCV_Edits.BoolValue)
		{
			ApplyMapEdits();
		}

		if (gB_ZonesReady)
		{
			PushZonesToShavit();
		}
	}
}

public void Shavit_LoadZonesHere()
{
	gB_ZonesReady = true;

	if (!StrEqual(gS_Map, gS_LoadedMap))
	{
		LoadMapJson(gS_Map);
	}

	if (gB_HasMapData)
	{
		PushZonesToShavit();
	}
}

public void Event_RoundStart(Event event, const char[] name, bool dontBroadcast)
{
	if (gB_HasMapData && gCV_Edits.BoolValue)
	{
		RequestFrame(Frame_ReapplyEdits);
	}
}

void Frame_ReapplyEdits()
{
	if (gB_HasMapData && gCV_Edits.BoolValue)
	{
		ApplyMapEdits();
	}
}

public void OnMaxVelChanged(ConVar convar, const char[] oldValue, const char[] newValue)
{
	if (!gB_HasMaxVel || gB_SettingMaxVel || !gCV_Edits.BoolValue)
	{
		return;
	}

	float cur = StringToFloat(newValue);
	if (FloatAbs(cur - gF_MaxVel) > 0.01)
	{
		gB_SettingMaxVel = true;
		convar.FloatValue = gF_MaxVel;
		gB_SettingMaxVel = false;
	}
}

public Action Command_Reload(int client, int args)
{
	GetLowercaseMapName(gS_Map);
	gS_LoadedMap[0] = '\0';
	LoadMapJson(gS_Map);

	if (gB_HasMapData)
	{
		PushZonesToShavit();
		if (gCV_Edits.BoolValue)
		{
			ApplyMapEdits();
		}
		ReplyToCommand(client, "[KSF] Reloaded %d zones, %d boosters, %d teleports for %s.",
			gA_Zones.Length, gA_Boosters.Length, gA_Teleports.Length, gS_Map);
	}
	else
	{
		ReplyToCommand(client, "[KSF] No JSON file found for %s.", gS_Map);
	}

	return Plugin_Handled;
}

// ---- JSON helpers -------------------------------------------------------------------------------

float JsonGetNum(JSON_Object obj, const char[] key, float def = 0.0)
{
	JSONCellType t = obj.GetType(key);
	if (t == JSON_Type_Float)
	{
		return obj.GetFloat(key, def);
	}
	if (t == JSON_Type_Int)
	{
		return float(obj.GetInt(key));
	}
	return def;
}

float JsonArrGetNum(JSON_Array arr, int idx, float def = 0.0)
{
	JSONCellType t = arr.GetType(idx);
	if (t == JSON_Type_Float)
	{
		return arr.GetFloat(idx, def);
	}
	if (t == JSON_Type_Int)
	{
		return float(arr.GetInt(idx));
	}
	return def;
}

bool JsonReadVec3(JSON_Object obj, const char[] key, float out[3])
{
	if (obj.GetType(key) != JSON_Type_Object)
	{
		return false;
	}

	JSON_Object sub = obj.GetObject(key);
	if (sub == null || !sub.IsArray)
	{
		return false;
	}

	JSON_Array arr = view_as<JSON_Array>(sub);
	if (arr.Length < 3)
	{
		return false;
	}

	out[0] = JsonArrGetNum(arr, 0);
	out[1] = JsonArrGetNum(arr, 1);
	out[2] = JsonArrGetNum(arr, 2);
	return true;
}

bool JsonReadBox(JSON_Object obj, float lo[3], float hi[3])
{
	if (!JsonReadVec3(obj, "mins", lo) || !JsonReadVec3(obj, "maxs", hi))
	{
		return false;
	}

	for (int i = 0; i < 3; i++)
	{
		if (lo[i] > hi[i])
		{
			float tmp = lo[i];
			lo[i] = hi[i];
			hi[i] = tmp;
		}
	}

	return true;
}

bool JsonIsExpired(JSON_Object obj)
{
	return obj.GetType("until") == JSON_Type_String;
}

bool JsonReadPush(JSON_Object obj, float push[3], float &pitch, float &yaw, float &speed)
{
	if (JsonReadVec3(obj, "push", push))
	{
		float flat = SquareRoot(push[0] * push[0] + push[1] * push[1]);
		speed = SquareRoot(flat * flat + push[2] * push[2]);
		pitch = ArcTangent2(-push[2], flat) * RAD2DEG;
		yaw = (flat > 0.0) ? (ArcTangent2(push[1], push[0]) * RAD2DEG) : 0.0;
		if (yaw < 0.0)
		{
			yaw += 360.0;
		}
		return true;
	}

	if (obj.GetType("push_angle") == JSON_Type_Object && (obj.GetType("push_speed") == JSON_Type_Float || obj.GetType("push_speed") == JSON_Type_Int))
	{
		JSON_Object sub = obj.GetObject("push_angle");
		if (sub != null && sub.IsArray)
		{
			JSON_Array arr = view_as<JSON_Array>(sub);
			if (arr.Length >= 2)
			{
				pitch = JsonArrGetNum(arr, 0);
				yaw = JsonArrGetNum(arr, 1);
				speed = JsonGetNum(obj, "push_speed");
				float pr = pitch * DEG2RAD;
				float yr = yaw * DEG2RAD;
				push[0] = speed * Cosine(pr) * Cosine(yr);
				push[1] = speed * Cosine(pr) * Sine(yr);
				push[2] = -speed * Sine(pr);
				return true;
			}
		}
	}

	return false;
}

// ---- Zone caching & deduplication ---------------------------------------------------------------

bool HasDuplicateBoxZone(int type, int track, int data, const float lo[3], const float hi[3])
{
	int n = gA_Zones.Length;
	for (int i = 0; i < n; i++)
	{
		zone_cache_t z;
		gA_Zones.GetArray(i, z);
		if (z.iForm != ZoneForm_Box || z.iType != type || z.iTrack != track || z.iData != data)
		{
			continue;
		}

		bool same = true;
		for (int a = 0; a < 3; a++)
		{
			if (FloatAbs(z.fCorner1[a] - lo[a]) > 0.5 || FloatAbs(z.fCorner2[a] - hi[a]) > 0.5)
			{
				same = false;
				break;
			}
		}

		if (same)
		{
			return true;
		}
	}

	return false;
}

void QueueBoxZone(int type, int track, int data, int speedLimitFlags, const float lo[3], const float hi[3])
{
	if (HasDuplicateBoxZone(type, track, data, lo, hi))
	{
		return;
	}

	zone_cache_t cache;
	cache.iType = type;
	cache.iTrack = track;
	cache.iEntity = -1;
	cache.iDatabaseID = -1;
	cache.iFlags = ZF_ExactBox;
	cache.iData = data;
	cache.iSpeedLimitFlags = speedLimitFlags;
	cache.fCorner1 = lo;
	cache.fCorner2 = hi;
	cache.iForm = ZoneForm_Box;
	strcopy(cache.sSource, sizeof(cache.sSource), "ksf");

	gA_Zones.PushArray(cache);
}

int FindActiveTriggerByModel(const char[] model, int &formOut, float loOut[3], float hiOut[3])
{
	// Only hook trigger_multiple: trigger_teleport moves the player in StartTouch
	// before StartTouchPost runs, which would corrupt sub-tick end offset traces.
	int ent = -1;
	while ((ent = FindEntityByClassname(ent, "trigger_multiple")) != -1)
	{
		char mdl[32];
		GetEntPropString(ent, Prop_Data, "m_ModelName", mdl, sizeof(mdl));
		if (!StrEqual(mdl, model))
		{
			continue;
		}

		if (HasEntProp(ent, Prop_Data, "m_bDisabled") && GetEntProp(ent, Prop_Data, "m_bDisabled") != 0)
		{
			continue;
		}

		float orig[3], mins[3], maxs[3];
		GetEntPropVector(ent, Prop_Send, "m_vecOrigin", orig);
		GetEntPropVector(ent, Prop_Send, "m_vecMins", mins);
		GetEntPropVector(ent, Prop_Send, "m_vecMaxs", maxs);
		AddVectors(orig, mins, loOut);
		AddVectors(orig, maxs, hiOut);
		formOut = ZoneForm_trigger_multiple;
		return ent;
	}

	return -1;
}

bool BoxContainedInAny(const float lo[3], const float hi[3], const float boundsLo[16][3], const float boundsHi[16][3], int count)
{
	for (int i = 0; i < count; i++)
	{
		bool inside = true;
		for (int a = 0; a < 3; a++)
		{
			if (lo[a] < boundsLo[i][a] - 2.0 || hi[a] > boundsHi[i][a] + 2.0)
			{
				inside = false;
				break;
			}
		}
		if (inside)
		{
			return true;
		}
	}
	return false;
}

void QueueBoxesAndTriggers(JSON_Object zobj, const char[] boxKey, const char[] trigKey, int type, int track, int data, int speedLimitFlags, bool allowTriggerHook)
{
	float hookedLo[16][3];
	float hookedHi[16][3];
	int hookedCount = 0;

	if (allowTriggerHook && trigKey[0] != '\0' && zobj.GetType(trigKey) == JSON_Type_Object)
	{
		JSON_Object sub = zobj.GetObject(trigKey);
		if (sub != null && sub.IsArray)
		{
			JSON_Array tarr = view_as<JSON_Array>(sub);
			for (int i = 0; i < tarr.Length && hookedCount < 16; i++)
			{
				if (tarr.GetType(i) != JSON_Type_String)
				{
					continue;
				}
				char mdl[32];
				tarr.GetString(i, mdl, sizeof(mdl));
				int form;
				float tlo[3], thi[3];
				if (FindActiveTriggerByModel(mdl, form, tlo, thi) != -1)
				{
					zone_cache_t cache;
					cache.iType = type;
					cache.iTrack = track;
					cache.iEntity = -1;
					cache.iDatabaseID = -1;
					cache.iFlags = ZF_Model | ZF_FilterIgnore;
					cache.iData = data;
					cache.iSpeedLimitFlags = speedLimitFlags;
					cache.fCorner1 = tlo;
					cache.fCorner2 = thi;
					cache.iForm = form;
					strcopy(cache.sSource, sizeof(cache.sSource), "ksf");
					strcopy(cache.sTarget, sizeof(cache.sTarget), mdl);

					gA_Zones.PushArray(cache);
					hookedLo[hookedCount] = tlo;
					hookedHi[hookedCount] = thi;
					hookedCount++;
				}
			}
		}
	}

	if (zobj.GetType(boxKey) != JSON_Type_Object)
	{
		return;
	}

	JSON_Object bsub = zobj.GetObject(boxKey);
	if (bsub == null || !bsub.IsArray)
	{
		return;
	}

	JSON_Array barr = view_as<JSON_Array>(bsub);
	for (int i = 0; i < barr.Length; i++)
	{
		JSON_Object box = barr.GetObject(i);
		if (box == null || JsonIsExpired(box))
		{
			continue;
		}

		float lo[3], hi[3];
		if (!JsonReadBox(box, lo, hi))
		{
			continue;
		}

		if (hookedCount > 0 && BoxContainedInAny(lo, hi, hookedLo, hookedHi, hookedCount))
		{
			continue;
		}

		QueueBoxZone(type, track, data, speedLimitFlags, lo, hi);
	}
}

void QueueBoxList(JSON_Object parent, const char[] key, int type, int track, int data)
{
	if (parent.GetType(key) != JSON_Type_Object)
	{
		return;
	}

	JSON_Object sub = parent.GetObject(key);
	if (sub == null || !sub.IsArray)
	{
		return;
	}

	JSON_Array arr = view_as<JSON_Array>(sub);
	for (int i = 0; i < arr.Length; i++)
	{
		JSON_Object box = arr.GetObject(i);
		if (box == null || JsonIsExpired(box))
		{
			continue;
		}

		float lo[3], hi[3];
		if (JsonReadBox(box, lo, hi))
		{
			QueueBoxZone(type, track, data, 0, lo, hi);
		}
	}
}

// ---- Parse map JSON -----------------------------------------------------------------------------

void ClearParsedData()
{
	gA_Zones.Clear();
	gA_Boosters.Clear();
	gA_Teleports.Clear();
	gA_TriggerEdits.Clear();
	gA_BrushEdits.Clear();
	gA_HopLimits.Clear();
	gA_NoCrouch.Clear();
	gB_HasMaxVel = false;
	gB_StartsStop = false;

	for (int t = 0; t < TRACKS_SIZE; t++)
	{
		gB_TrackStartLimit[t] = true;
	}
	for (int s = 0; s <= MAX_STAGES; s++)
	{
		gB_StageStartLimit[s] = true;
	}
}

void LoadMapJson(const char[] mapname)
{
	ClearParsedData();
	gB_HasMapData = false;
	strcopy(gS_LoadedMap, sizeof(gS_LoadedMap), mapname);

	if (!gCV_Enable.BoolValue)
	{
		return;
	}

	char dir[PLATFORM_MAX_PATH];
	gCV_Dir.GetString(dir, sizeof(dir));

	char path[PLATFORM_MAX_PATH];
	BuildPath(Path_SM, path, sizeof(path), "data/%s/%s.json", dir, mapname);

	if (!FileExists(path))
	{
		return;
	}

	JSON_Object root = json_read_from_file(path);
	if (root == null)
	{
		char err[256];
		json_get_last_error(err, sizeof(err));
		LogError("shavit-ksf-zones: failed to parse %s: %s", path, err);
		return;
	}

	char mapType[32];
	if (root.GetType("type") == JSON_Type_String)
	{
		root.GetString("type", mapType, sizeof(mapType));
	}
	bool isStagedLinear = StrEqual(mapType, "staged-linear");

	if (root.GetType("max_speed") == JSON_Type_Int || root.GetType("max_speed") == JSON_Type_Float)
	{
		gF_MaxVel = JsonGetNum(root, "max_speed", 3500.0);
		if (gF_MaxVel > 0.0)
		{
			gB_HasMaxVel = true;
		}
	}

	if (root.GetType("starts_stop") == JSON_Type_Bool)
	{
		gB_StartsStop = root.GetBool("starts_stop");
	}

	bool trackPresent[TRACKS_SIZE];
	trackPresent[Track_Main] = true;

	bool ksfRulesActive = gCV_Rules.BoolValue;

	int maxStage = 0;

	if (root.GetType("zones") == JSON_Type_Object)
	{
		JSON_Object zsub = root.GetObject("zones");
		if (zsub != null && zsub.IsArray)
		{
			JSON_Array zarr = view_as<JSON_Array>(zsub);
			for (int i = 0; i < zarr.Length; i++)
			{
				JSON_Object z = zarr.GetObject(i);
				if (z == null || z.GetType("zone") != JSON_Type_String)
				{
					continue;
				}

				char zname[32];
				z.GetString("zone", zname, sizeof(zname));

				bool hasStartLimit = (z.GetType("start_limit") == JSON_Type_Bool);
				bool startLimitVal = hasStartLimit ? z.GetBool("start_limit") : true;
				bool autohopAll = (z.GetType("autohop_everywhere") == JSON_Type_Bool && z.GetBool("autohop_everywhere"));

				if (StrEqual(zname, "map"))
				{
					gB_TrackStartLimit[Track_Main] = startLimitVal;
					gB_StageStartLimit[1] = startLimitVal;
					int slFlags = (!ksfRulesActive && startLimitVal) ? DEFAULT_SPEEDLIMITFLAG : 0;

					QueueBoxesAndTriggers(z, "start", "start_triggers", Zone_Start, Track_Main, 0, slFlags, true);
					QueueBoxesAndTriggers(z, "end", "end_triggers", Zone_End, Track_Main, 0, 0, true);
					QueueBoxList(z, "autohop", Zone_Autobhop, Track_Main, 0);
					QueueBoxList(z, "nojump", Zone_NoJump, Track_Main, 0);

					if (autohopAll)
					{
						float lo[3] = { -16000.0, -16000.0, -16000.0 };
						float hi[3] = { 16000.0, 16000.0, 16000.0 };
						QueueBoxZone(Zone_Autobhop, Track_Main, 0, 0, lo, hi);
					}

					if (z.GetType("checkpoints") == JSON_Type_Object)
					{
						JSON_Object csub = z.GetObject("checkpoints");
						if (csub != null && csub.IsArray)
						{
							JSON_Array carr = view_as<JSON_Array>(csub);
							for (int c = 0; c < carr.Length; c++)
							{
								JSON_Object cp = carr.GetObject(c);
								if (cp == null || JsonIsExpired(cp))
								{
									continue;
								}
								int cpNum = (cp.GetType("number") == JSON_Type_Int) ? cp.GetInt("number") : (c + 1);
								float lo[3], hi[3];
								if (cpNum >= 1 && cpNum <= MAX_STAGES && JsonReadBox(cp, lo, hi))
								{
									QueueBoxZone(Zone_Checkpoint, Track_Main, cpNum, 0, lo, hi);
								}
							}
						}
					}
				}
				else if (strncmp(zname, "stage ", 6) == 0)
				{
					int stageNum = StringToInt(zname[6]);
					if (stageNum < 1 || stageNum > MAX_STAGES)
					{
						continue;
					}

					if (stageNum > maxStage)
					{
						maxStage = stageNum;
					}

					bool stageLimit = hasStartLimit ? startLimitVal : (stageNum == 1 ? gB_TrackStartLimit[Track_Main] : !isStagedLinear);
					gB_StageStartLimit[stageNum] = stageLimit;

					if (stageNum >= 2)
					{
						int slFlags = (!ksfRulesActive && stageLimit) ? DEFAULT_SPEEDLIMITFLAG : 0;
						QueueBoxesAndTriggers(z, "start", "start_triggers", Zone_Stage, Track_Main, stageNum, slFlags, true);
					}

					QueueBoxList(z, "autohop", Zone_Autobhop, Track_Main, 0);
					QueueBoxList(z, "nojump", Zone_NoJump, Track_Main, 0);
				}
				else if (strncmp(zname, "bonus ", 6) == 0)
				{
					int bonusNum = StringToInt(zname[6]);
					int track = Track_Bonus + (bonusNum - 1);
					if (bonusNum < 1 || track > Track_Bonus_Last)
					{
						continue;
					}

					trackPresent[track] = true;
					gB_TrackStartLimit[track] = startLimitVal;
					int slFlags = (!ksfRulesActive && startLimitVal) ? DEFAULT_SPEEDLIMITFLAG : 0;

					QueueBoxesAndTriggers(z, "start", "start_triggers", Zone_Start, track, 0, slFlags, true);
					QueueBoxesAndTriggers(z, "end", "end_triggers", Zone_End, track, 0, 0, true);
					QueueBoxList(z, "autohop", Zone_Autobhop, track, 0);
					QueueBoxList(z, "nojump", Zone_NoJump, track, 0);

					if (autohopAll)
					{
						float lo[3] = { -16000.0, -16000.0, -16000.0 };
						float hi[3] = { 16000.0, 16000.0, 16000.0 };
						QueueBoxZone(Zone_Autobhop, track, 0, 0, lo, hi);
					}
				}
			}

			// Pass 2: add non-ends_in_next_start stage end boxes as Zone_Stage(k+1) AFTER
			// all stage start zones so GetStageZoneIndex(k+1) always teleports to stage k+1's start.
			for (int i = 0; i < zarr.Length; i++)
			{
				JSON_Object z = zarr.GetObject(i);
				if (z == null || z.GetType("zone") != JSON_Type_String)
				{
					continue;
				}

				char zname[32];
				z.GetString("zone", zname, sizeof(zname));
				if (strncmp(zname, "stage ", 6) != 0)
				{
					continue;
				}

				int stageNum = StringToInt(zname[6]);
				if (stageNum < 1 || stageNum >= maxStage)
				{
					continue;
				}

				if (z.GetType("ends_in_next_start") == JSON_Type_Bool && z.GetBool("ends_in_next_start"))
				{
					continue;
				}

				int nextStage = stageNum + 1;
				int slFlags = (!ksfRulesActive && gB_StageStartLimit[nextStage]) ? DEFAULT_SPEEDLIMITFLAG : 0;
				QueueBoxesAndTriggers(z, "end", "end_triggers", Zone_Stage, Track_Main, nextStage, slFlags, true);
			}
		}
	}

	// Map-wide autohop and nojump boxes apply to all tracks present on the map.
	for (int t = 0; t < TRACKS_SIZE; t++)
	{
		if (!trackPresent[t])
		{
			continue;
		}
		QueueBoxList(root, "map_autohop", Zone_Autobhop, t, 0);
		QueueBoxList(root, "map_nojump", Zone_NoJump, t, 0);
	}

	// Gravity zones
	if (root.GetType("gravity") == JSON_Type_Object)
	{
		JSON_Object gsub = root.GetObject("gravity");
		if (gsub != null && gsub.IsArray)
		{
			JSON_Array garr = view_as<JSON_Array>(gsub);
			for (int i = 0; i < garr.Length; i++)
			{
				JSON_Object gobj = garr.GetObject(i);
				if (gobj == null || JsonIsExpired(gobj))
				{
					continue;
				}
				float lo[3], hi[3];
				float gval = JsonGetNum(gobj, "gravity", 0.0);
				if (gval > 0.0 && JsonReadBox(gobj, lo, hi))
				{
					for (int t = 0; t < TRACKS_SIZE; t++)
					{
						if (trackPresent[t])
						{
							QueueBoxZone(Zone_Gravity, t, view_as<int>(gval), 0, lo, hi);
						}
					}
				}
			}
		}
	}

	// Boosters
	if (root.GetType("boosters") == JSON_Type_Object)
	{
		JSON_Object bsub = root.GetObject("boosters");
		if (bsub != null && bsub.IsArray)
		{
			JSON_Array barr = view_as<JSON_Array>(bsub);
			for (int i = 0; i < barr.Length; i++)
			{
				JSON_Object bobj = barr.GetObject(i);
				if (bobj == null || JsonIsExpired(bobj))
				{
					continue;
				}

				BoosterDef b;
				if (!JsonReadBox(bobj, b.lo, b.hi))
				{
					continue;
				}

				b.stops = (bobj.GetType("stops") == JSON_Type_Bool && bobj.GetBool("stops"));
				b.once = (bobj.GetType("once") == JSON_Type_Bool && bobj.GetBool("once"));
				b.basevel = (bobj.GetType("basevelocity") == JSON_Type_Bool && bobj.GetBool("basevelocity"));
				b.untilLanding = (bobj.GetType("until_landing") == JSON_Type_Bool && bobj.GetBool("until_landing"));

				if (!b.stops && !JsonReadPush(bobj, b.push, b.pitch, b.yaw, b.speed))
				{
					continue;
				}

				gA_Boosters.PushArray(b);
			}
		}
	}

	// Teleports
	if (root.GetType("teleports") == JSON_Type_Object)
	{
		JSON_Object tsub = root.GetObject("teleports");
		if (tsub != null && tsub.IsArray)
		{
			JSON_Array tarr = view_as<JSON_Array>(tsub);
			for (int i = 0; i < tarr.Length; i++)
			{
				JSON_Object tobj = tarr.GetObject(i);
				if (tobj == null || JsonIsExpired(tobj))
				{
					continue;
				}

				TeleportDef td;
				float at[3];
				if (JsonReadVec3(tobj, "at", at))
				{
					td.lo[0] = at[0] - 32.0; td.lo[1] = at[1] - 32.0; td.lo[2] = at[2] - 48.0;
					td.hi[0] = at[0] + 32.0; td.hi[1] = at[1] + 32.0; td.hi[2] = at[2] + 48.0;
				}
				else if (!JsonReadBox(tobj, td.lo, td.hi))
				{
					continue;
				}

				if (JsonReadVec3(tobj, "to", td.dest))
				{
					td.isShift = false;
				}
				else if (JsonReadVec3(tobj, "by", td.dest))
				{
					td.isShift = true;
				}
				else
				{
					continue;
				}

				td.stops = (tobj.GetType("stops") == JSON_Type_Bool && tobj.GetBool("stops"));
				gA_Teleports.PushArray(td);
			}
		}
	}

	// Changed triggers
	if (root.GetType("changed_triggers") == JSON_Type_Object)
	{
		JSON_Object csub = root.GetObject("changed_triggers");
		if (csub != null && csub.IsArray)
		{
			JSON_Array carr = view_as<JSON_Array>(csub);
			for (int i = 0; i < carr.Length; i++)
			{
				JSON_Object cobj = carr.GetObject(i);
				if (cobj == null || JsonIsExpired(cobj) || cobj.GetType("trigger") != JSON_Type_String)
				{
					continue;
				}

				TriggerEditDef te;
				cobj.GetString("trigger", te.model, sizeof(te.model));
				te.hasOff = (cobj.GetType("off") == JSON_Type_Bool && cobj.GetBool("off"));
				if (cobj.GetType("on") == JSON_Type_Bool && cobj.GetBool("on"))
				{
					te.hasOn = true;
					te.onDelay = 0.0;
				}
				else if (cobj.GetType("on") == JSON_Type_Int || cobj.GetType("on") == JSON_Type_Float)
				{
					te.hasOn = true;
					te.onDelay = JsonGetNum(cobj, "on");
				}
				te.forEverybody = (cobj.GetType("for_everybody") == JSON_Type_Bool && cobj.GetBool("for_everybody"));

				if (cobj.GetType("speed") == JSON_Type_Int || cobj.GetType("speed") == JSON_Type_Float)
				{
					te.hasSpeed = true;
					te.speed = JsonGetNum(cobj, "speed");
				}

				float dummyPush[3];
				if (JsonReadPush(cobj, dummyPush, te.pitch, te.yaw, te.pushSpeed))
				{
					te.hasPush = true;
				}

				te.hasTo = JsonReadVec3(cobj, "to", te.dest);
				te.hasMoved = JsonReadVec3(cobj, "moved", te.moved);
				te.hasBox = JsonReadBox(cobj, te.lo, te.hi);

				gA_TriggerEdits.PushArray(te);
			}
		}
	}

	// Changed brushes
	if (root.GetType("changed_brushes") == JSON_Type_Object)
	{
		JSON_Object bsub = root.GetObject("changed_brushes");
		if (bsub != null && bsub.IsArray)
		{
			JSON_Array barr = view_as<JSON_Array>(bsub);
			for (int i = 0; i < barr.Length; i++)
			{
				JSON_Object bobj = barr.GetObject(i);
				if (bobj == null || JsonIsExpired(bobj) || bobj.GetType("brush") != JSON_Type_String)
				{
					continue;
				}

				BrushEditDef be;
				bobj.GetString("brush", be.model, sizeof(be.model));
				be.hasOff = (bobj.GetType("off") == JSON_Type_Bool && bobj.GetBool("off"));
				if (bobj.GetType("solid") == JSON_Type_Bool)
				{
					be.hasSolid = true;
					be.solid = bobj.GetBool("solid");
				}
				be.hasMoved = JsonReadVec3(bobj, "moved", be.moved);

				gA_BrushEdits.PushArray(be);
			}
		}
	}

	// Hop limits
	if (root.GetType("hop_limit") == JSON_Type_Object)
	{
		JSON_Object hsub = root.GetObject("hop_limit");
		if (hsub != null && hsub.IsArray)
		{
			JSON_Array harr = view_as<JSON_Array>(hsub);
			for (int i = 0; i < harr.Length; i++)
			{
				JSON_Object hobj = harr.GetObject(i);
				if (hobj == null || JsonIsExpired(hobj))
				{
					continue;
				}
				BoxArea area;
				if (JsonReadBox(hobj, area.lo, area.hi))
				{
					area.param = (hobj.GetType("hops") == JSON_Type_Int) ? hobj.GetInt("hops", 5) : 5;
					gA_HopLimits.PushArray(area);
				}
			}
		}
	}

	// Nocrouch areas
	if (root.GetType("nocrouch") == JSON_Type_Object)
	{
		JSON_Object nsub = root.GetObject("nocrouch");
		if (nsub != null && nsub.IsArray)
		{
			JSON_Array narr = view_as<JSON_Array>(nsub);
			for (int i = 0; i < narr.Length; i++)
			{
				JSON_Object nobj = narr.GetObject(i);
				if (nobj == null || JsonIsExpired(nobj))
				{
					continue;
				}
				BoxArea area;
				if (JsonReadBox(nobj, area.lo, area.hi))
				{
					area.param = 0;
					gA_NoCrouch.PushArray(area);
				}
			}
		}
	}

	json_cleanup_and_delete(root);
	gB_HasMapData = true;
	PrintToServer("[shavit-ksf-zones] Loaded %s: %d zones, %d boosters, %d teleports, %d trigger edits, %d hop_limit areas",
		mapname, gA_Zones.Length, gA_Boosters.Length, gA_Teleports.Length, gA_TriggerEdits.Length, gA_HopLimits.Length);
}

void PushZonesToShavit()
{
	if (!gB_HasMapData || !gCV_Enable.BoolValue)
	{
		return;
	}

	ArrayList savedSpawns = null;
	if (gCV_UnloadSQL.BoolValue)
	{
		int count = Shavit_GetZoneCount();
		savedSpawns = new ArrayList(sizeof(zone_cache_t));
		for (int i = 0; i < count; i++)
		{
			zone_cache_t existing;
			Shavit_GetZone(i, existing);
			if (existing.iType == Zone_CustomSpawn)
			{
				savedSpawns.PushArray(existing);
			}
		}

		Shavit_UnloadZones();

		for (int i = 0; i < savedSpawns.Length; i++)
		{
			zone_cache_t sp;
			savedSpawns.GetArray(i, sp);
			Shavit_AddZone(sp);
		}
		delete savedSpawns;
	}

	int added = 0;
	int dropped = 0;
	for (int i = 0; i < gA_Zones.Length; i++)
	{
		zone_cache_t cache;
		gA_Zones.GetArray(i, cache);
		if (Shavit_AddZone(cache) >= 0)
		{
			added++;
		}
		else
		{
			dropped++;
		}
	}

	if (dropped > 0)
	{
		LogError("shavit-ksf-zones: %d zones exceeded MAX_ZONES (%d) on %s", dropped, MAX_ZONES, gS_Map);
	}
}

// ---- Map edits spawning & application -----------------------------------------------------------

void KillSpawnedEntities()
{
	for (int i = 0; i < gA_SpawnedEnts.Length; i++)
	{
		int ent = EntRefToEntIndex(gA_SpawnedEnts.Get(i));
		if (ent != INVALID_ENT_REFERENCE && IsValidEntity(ent))
		{
			AcceptEntityInput(ent, "Kill");
		}
	}
	gA_SpawnedEnts.Clear();
	gI_CustomBoostCount = 0;
	gI_ShiftTeleCount = 0;
}

void ConfigureBoxTrigger(int ent, const float lo[3], const float hi[3])
{
	float mid[3], mins[3], maxs[3];
	for (int a = 0; a < 3; a++)
	{
		mid[a] = (lo[a] + hi[a]) * 0.5;
		mins[a] = lo[a] - mid[a];
		maxs[a] = hi[a] - mid[a];
	}

	SetEntityModel(ent, BOX_MODEL);
	SetEntPropVector(ent, Prop_Send, "m_vecMins", mins);
	SetEntPropVector(ent, Prop_Send, "m_vecMaxs", maxs);
	SetEntProp(ent, Prop_Send, "m_nSolidType", SOLID_BBOX);
	SetEntProp(ent, Prop_Send, "m_fEffects", GetEntProp(ent, Prop_Send, "m_fEffects") | EF_NODRAW);
	TeleportEntity(ent, mid, NULL_VECTOR, NULL_VECTOR);
}

void ApplyMapEdits()
{
	KillSpawnedEntities();

	if (gB_HasMaxVel && sv_maxvelocity != null)
	{
		gB_SettingMaxVel = true;
		sv_maxvelocity.FloatValue = gF_MaxVel;
		gB_SettingMaxVel = false;
	}

	// Boosters
	for (int i = 0; i < gA_Boosters.Length; i++)
	{
		BoosterDef b;
		gA_Boosters.GetArray(i, b);

		if (!b.stops && !b.basevel && !b.untilLanding)
		{
			int ent = CreateEntityByName("trigger_push");
			if (ent == -1)
			{
				continue;
			}

			char dir[64], spd[32], sf[16];
			FormatEx(dir, sizeof(dir), "%.6f %.6f 0", b.pitch, b.yaw);
			FormatEx(spd, sizeof(spd), "%.6f", b.speed);
			IntToString(b.once ? (1 | 128) : 1, sf, sizeof(sf));

			DispatchKeyValue(ent, "pushdir", dir);
			DispatchKeyValue(ent, "speed", spd);
			DispatchKeyValue(ent, "spawnflags", sf);
			DispatchKeyValue(ent, "alternateticksfix", "0");
			DispatchSpawn(ent);
			ActivateEntity(ent);
			ConfigureBoxTrigger(ent, b.lo, b.hi);
			gA_SpawnedEnts.Push(EntIndexToEntRef(ent));
		}
		else if (gI_CustomBoostCount < 64)
		{
			int ent = CreateEntityByName("trigger_multiple");
			if (ent == -1)
			{
				continue;
			}

			DispatchKeyValue(ent, "wait", "0");
			DispatchKeyValue(ent, "spawnflags", "1");
			DispatchSpawn(ent);
			ActivateEntity(ent);
			ConfigureBoxTrigger(ent, b.lo, b.hi);
			SDKHook(ent, SDKHook_StartTouchPost, Hook_CustomBoostStartTouch);
			SDKHook(ent, SDKHook_TouchPost, Hook_CustomBoostTouch);
			SDKHook(ent, SDKHook_EndTouchPost, Hook_CustomBoostEndTouch);

			gI_CustomBoostEnt[gI_CustomBoostCount] = EntIndexToEntRef(ent);
			gI_CustomBoostIdx[gI_CustomBoostCount] = i;
			gI_CustomBoostCount++;
			gA_SpawnedEnts.Push(EntIndexToEntRef(ent));
		}
	}

	// Teleports
	for (int i = 0; i < gA_Teleports.Length; i++)
	{
		TeleportDef td;
		gA_Teleports.GetArray(i, td);

		if (!td.isShift)
		{
			int dest = CreateEntityByName("info_teleport_destination");
			int ent = CreateEntityByName("trigger_teleport");
			if (dest == -1 || ent == -1)
			{
				if (dest != -1) AcceptEntityInput(dest, "Kill");
				if (ent != -1) AcceptEntityInput(ent, "Kill");
				continue;
			}

			char dname[48];
			FormatEx(dname, sizeof(dname), "ksf_tele_dest_%d", i);
			DispatchKeyValue(dest, "targetname", dname);
			DispatchSpawn(dest);
			TeleportEntity(dest, td.dest, NULL_VECTOR, NULL_VECTOR);

			DispatchKeyValue(ent, "target", dname);
			DispatchKeyValue(ent, "spawnflags", "1");
			DispatchSpawn(ent);
			ActivateEntity(ent);
			ConfigureBoxTrigger(ent, td.lo, td.hi);

			gA_SpawnedEnts.Push(EntIndexToEntRef(dest));
			gA_SpawnedEnts.Push(EntIndexToEntRef(ent));
		}
		else if (gI_ShiftTeleCount < 64)
		{
			int ent = CreateEntityByName("trigger_multiple");
			if (ent == -1)
			{
				continue;
			}
			DispatchKeyValue(ent, "wait", "0");
			DispatchKeyValue(ent, "spawnflags", "1");
			DispatchSpawn(ent);
			ActivateEntity(ent);
			ConfigureBoxTrigger(ent, td.lo, td.hi);
			SDKHook(ent, SDKHook_StartTouchPost, Hook_ShiftTeleTouch);

			gI_ShiftTeleEnt[gI_ShiftTeleCount] = EntIndexToEntRef(ent);
			gI_ShiftTeleIdx[gI_ShiftTeleCount] = i;
			gI_ShiftTeleCount++;
			gA_SpawnedEnts.Push(EntIndexToEntRef(ent));
		}
	}

	// Changed triggers
	for (int i = 0; i < gA_TriggerEdits.Length; i++)
	{
		TriggerEditDef te;
		gA_TriggerEdits.GetArray(i, te);
		ApplyTriggerEdit(te, i);
	}

	// Changed brushes
	for (int i = 0; i < gA_BrushEdits.Length; i++)
	{
		BrushEditDef be;
		gA_BrushEdits.GetArray(i, be);
		ApplyBrushEdit(be);
	}
}

void ApplyTriggerEdit(TriggerEditDef te, int editIdx)
{
	int maxEnts = GetMaxEntities();
	for (int ent = MaxClients + 1; ent < maxEnts; ent++)
	{
		if (!IsValidEntity(ent) || !HasEntProp(ent, Prop_Data, "m_ModelName"))
		{
			continue;
		}

		char mdl[32];
		GetEntPropString(ent, Prop_Data, "m_ModelName", mdl, sizeof(mdl));
		if (!StrEqual(mdl, te.model))
		{
			continue;
		}

		if (te.hasOff)
		{
			AcceptEntityInput(ent, "Disable");
		}
		if (te.hasOn)
		{
			if (te.onDelay > 0.0)
			{
				CreateTimer(te.onDelay, Timer_EnableEntity, EntIndexToEntRef(ent), TIMER_FLAG_NO_MAPCHANGE);
			}
			else
			{
				AcceptEntityInput(ent, "Enable");
			}
		}
		if (te.forEverybody)
		{
			DispatchKeyValue(ent, "filtername", "");
		}
		if (te.hasSpeed)
		{
			char spd[32];
			FormatEx(spd, sizeof(spd), "%.6f", te.speed);
			DispatchKeyValue(ent, "speed", spd);
		}
		if (te.hasPush)
		{
			char dir[64], spd[32];
			FormatEx(dir, sizeof(dir), "%.6f %.6f 0", te.pitch, te.yaw);
			FormatEx(spd, sizeof(spd), "%.6f", te.pushSpeed);
			DispatchKeyValue(ent, "pushdir", dir);
			DispatchKeyValue(ent, "speed", spd);
		}
		if (te.hasTo)
		{
			int dest = CreateEntityByName("info_teleport_destination");
			if (dest != -1)
			{
				char dname[48];
				FormatEx(dname, sizeof(dname), "ksf_redir_dest_%d", editIdx);
				DispatchKeyValue(dest, "targetname", dname);
				DispatchSpawn(dest);
				TeleportEntity(dest, te.dest, NULL_VECTOR, NULL_VECTOR);
				DispatchKeyValue(ent, "target", dname);
				gA_SpawnedEnts.Push(EntIndexToEntRef(dest));
			}
		}
		if (te.hasMoved)
		{
			float orig[3];
			GetEntPropVector(ent, Prop_Send, "m_vecOrigin", orig);
			AddVectors(orig, te.moved, orig);
			TeleportEntity(ent, orig, NULL_VECTOR, NULL_VECTOR);
		}
		if (te.hasBox)
		{
			ConfigureBoxTrigger(ent, te.lo, te.hi);
		}
	}
}

void ApplyBrushEdit(BrushEditDef be)
{
	int maxEnts = GetMaxEntities();
	for (int ent = MaxClients + 1; ent < maxEnts; ent++)
	{
		if (!IsValidEntity(ent) || !HasEntProp(ent, Prop_Data, "m_ModelName"))
		{
			continue;
		}

		char mdl[32];
		GetEntPropString(ent, Prop_Data, "m_ModelName", mdl, sizeof(mdl));
		if (!StrEqual(mdl, be.model))
		{
			continue;
		}

		if (be.hasOff)
		{
			AcceptEntityInput(ent, "Disable");
			SetEntProp(ent, Prop_Send, "m_nSolidType", SOLID_NONE);
		}
		if (be.hasSolid)
		{
			if (be.solid)
			{
				AcceptEntityInput(ent, "Enable");
				SetEntProp(ent, Prop_Send, "m_nSolidType", SOLID_BSP);
			}
			else
			{
				SetEntProp(ent, Prop_Send, "m_nSolidType", SOLID_NONE);
			}
		}
		if (be.hasMoved)
		{
			float orig[3];
			GetEntPropVector(ent, Prop_Send, "m_vecOrigin", orig);
			AddVectors(orig, be.moved, orig);
			TeleportEntity(ent, orig, NULL_VECTOR, NULL_VECTOR);
		}
	}
}

public Action Timer_EnableEntity(Handle timer, int ref)
{
	int ent = EntRefToEntIndex(ref);
	if (ent != INVALID_ENT_REFERENCE && IsValidEntity(ent))
	{
		AcceptEntityInput(ent, "Enable");
	}
	return Plugin_Stop;
}

// ---- Custom booster / shift-teleport touch handlers ---------------------------------------------

int FindCustomBoostSlot(int entity)
{
	int ref = EntIndexToEntRef(entity);
	for (int i = 0; i < gI_CustomBoostCount; i++)
	{
		if (gI_CustomBoostEnt[i] == ref)
		{
			return i;
		}
	}
	return -1;
}

public void Hook_CustomBoostStartTouch(int entity, int other)
{
	if (other < 1 || other > MaxClients || !IsClientInGame(other) || !IsPlayerAlive(other))
	{
		return;
	}

	int slot = FindCustomBoostSlot(entity);
	if (slot == -1)
	{
		return;
	}

	gB_CustomBoostLanded[other][slot] = false;
	BoosterDef b;
	gA_Boosters.GetArray(gI_CustomBoostIdx[slot], b);

	if (b.stops)
	{
		SetClientVelocity(other, ZERO_VECTOR);
	}
	else if (b.basevel)
	{
		float bv[3];
		GetEntPropVector(other, Prop_Data, "m_vecBaseVelocity", bv);
		AddVectors(bv, b.push, bv);
		SetEntPropVector(other, Prop_Data, "m_vecBaseVelocity", bv);
		SetEntityFlags(other, GetEntityFlags(other) | FL_BASEVELOCITY);
	}
}

public void Hook_CustomBoostTouch(int entity, int other)
{
	if (other < 1 || other > MaxClients || !IsClientInGame(other) || !IsPlayerAlive(other))
	{
		return;
	}

	int slot = FindCustomBoostSlot(entity);
	if (slot == -1)
	{
		return;
	}

	BoosterDef b;
	gA_Boosters.GetArray(gI_CustomBoostIdx[slot], b);

	if (b.untilLanding)
	{
		if (GetEntPropEnt(other, Prop_Send, "m_hGroundEntity") != -1)
		{
			gB_CustomBoostLanded[other][slot] = true;
			return;
		}
		if (gB_CustomBoostLanded[other][slot])
		{
			return;
		}
		float vel[3];
		GetEntPropVector(other, Prop_Data, "m_vecVelocity", vel);
		float dt = GetTickInterval();
		vel[0] += b.push[0] * dt;
		vel[1] += b.push[1] * dt;
		vel[2] += b.push[2] * dt;
		SetClientVelocity(other, vel);
	}
}

public void Hook_CustomBoostEndTouch(int entity, int other)
{
	if (other < 1 || other > MaxClients)
	{
		return;
	}

	int slot = FindCustomBoostSlot(entity);
	if (slot != -1)
	{
		gB_CustomBoostLanded[other][slot] = false;
	}
}

public void Hook_ShiftTeleTouch(int entity, int other)
{
	if (other < 1 || other > MaxClients || !IsClientInGame(other) || !IsPlayerAlive(other))
	{
		return;
	}

	int ref = EntIndexToEntRef(entity);
	for (int i = 0; i < gI_ShiftTeleCount; i++)
	{
		if (gI_ShiftTeleEnt[i] == ref)
		{
			TeleportDef td;
			gA_Teleports.GetArray(gI_ShiftTeleIdx[i], td);
			float pos[3];
			GetClientAbsOrigin(other, pos);
			AddVectors(pos, td.dest, pos);
			TeleportEntity(other, pos, NULL_VECTOR, td.stops ? ZERO_VECTOR : NULL_VECTOR);
			return;
		}
	}
}

// ---- KSF movement rules (start_limit, hop_limit, nocrouch, starts_stop) -------------------------

void SetClientVelocity(int client, const float vel[3])
{
	SetEntPropVector(client, Prop_Data, "m_vecBaseVelocity", ZERO_VECTOR);
	SetEntPropVector(client, Prop_Data, "m_vecVelocity", vel);
	SetEntPropVector(client, Prop_Data, "m_vecAbsVelocity", vel);
}

bool PlayerTouchesBox(int client, const float lo[3], const float hi[3])
{
	float pos[3], mins[3], maxs[3];
	GetEntPropVector(client, Prop_Send, "m_vecOrigin", pos);
	GetEntPropVector(client, Prop_Send, "m_vecMins", mins);
	GetEntPropVector(client, Prop_Send, "m_vecMaxs", maxs);

	return (pos[0] + maxs[0] > lo[0] && pos[0] + mins[0] < hi[0]
		&&  pos[1] + maxs[1] > lo[1] && pos[1] + mins[1] < hi[1]
		&&  pos[2] + maxs[2] > lo[2] && pos[2] + mins[2] < hi[2]);
}

public void Shavit_OnEnterZone(int client, int type, int track, int id, int entity, int data)
{
	if (!gB_HasMapData || !gCV_Rules.BoolValue || !gB_StartsStop)
	{
		return;
	}

	if (type == Zone_Stage && track == Track_Main && IsClientInGame(client) && IsPlayerAlive(client))
	{
		SetClientVelocity(client, ZERO_VECTOR);
	}
}

public Action OnPlayerRunCmd(int client, int &buttons, int &impulse, float vel[3], float angles[3], int &weapon, int &subtype, int &cmdnum, int &tickcount, int &seed, int mouse[2])
{
	if (!gB_HasMapData || !gCV_Rules.BoolValue || IsFakeClient(client) || !IsPlayerAlive(client))
	{
		return Plugin_Continue;
	}

	if (GetEntityMoveType(client) != MOVETYPE_WALK)
	{
		gB_WasOnGround[client] = false;
		gB_Rehopped[client] = false;
		return Plugin_Continue;
	}

	bool changed = false;

	// nocrouch areas
	if (gA_NoCrouch.Length > 0 && (buttons & IN_DUCK) != 0)
	{
		for (int i = 0; i < gA_NoCrouch.Length; i++)
		{
			BoxArea area;
			gA_NoCrouch.GetArray(i, area);
			if (PlayerTouchesBox(client, area.lo, area.hi))
			{
				buttons &= ~IN_DUCK;
				changed = true;
				break;
			}
		}
	}

	bool onGround = (GetEntPropEnt(client, Prop_Send, "m_hGroundEntity") != -1);
	int oldButtons = GetEntProp(client, Prop_Data, "m_nOldButtons");
	bool jumpedNow = onGround && ((buttons & IN_JUMP) != 0) && ((oldButtons & IN_JUMP) == 0);

	if (onGround && !gB_WasOnGround[client])
	{
		gI_LastLandTick[client] = tickcount;
	}

	if (jumpedNow)
	{
		if (gI_LastLandTick[client] > 0 && (tickcount - gI_LastLandTick[client]) <= 3)
		{
			gB_Rehopped[client] = true;
		}
		else
		{
			gB_Rehopped[client] = false;
		}
		gI_LastJumpTick[client] = tickcount;

		// hop_limit check
		if (gA_HopLimits.Length > 0)
		{
			for (int i = 0; i < gA_HopLimits.Length; i++)
			{
				BoxArea area;
				gA_HopLimits.GetArray(i, area);
				if (PlayerTouchesBox(client, area.lo, area.hi))
				{
					float now = GetGameTime();
					if (now - gF_LastHopTime[client] <= 1.0)
					{
						gI_HopStreak[client]++;
					}
					else
					{
						gI_HopStreak[client] = 1;
					}
					gF_LastHopTime[client] = now;

					if (gI_HopStreak[client] >= area.param)
					{
						float curVel[3];
						GetEntPropVector(client, Prop_Data, "m_vecAbsVelocity", curVel);
						curVel[0] *= (2.0 / 3.0);
						curVel[1] *= (2.0 / 3.0);
						SetClientVelocity(client, curVel);
						gI_HopStreak[client] = 0;
					}
					break;
				}
			}
		}
	}
	else if (onGround && (tickcount - gI_LastLandTick[client]) > 3)
	{
		gB_Rehopped[client] = false;
	}

	// KSF start_limit (350 air >= 0.6s after jump, 330 ground or < 0.6s after jump, 270 re-hop)
	if (Shavit_GetTimerStatus(client) == Timer_Running && (GetEntityFlags(client) & FL_BASEVELOCITY) == 0)
	{
		int track = Shavit_GetClientTrack(client);
		bool applyStartLimit = false;
		float timerAge = Shavit_GetClientTime(client);

		if (Shavit_InsideZone(client, Zone_Start, track))
		{
			applyStartLimit = gB_TrackStartLimit[track] && timerAge <= 0.8;
		}
		else if (track == Track_Main)
		{
			int stage = 0;
			int unusedFlags = 0;
			if (Shavit_InsideZoneStage(client, stage, unusedFlags) && stage >= 1 && stage <= MAX_STAGES && stage == Shavit_GetClientLastStage(client))
			{
				float stageAge = Shavit_IsOnlyStageMode(client) ? timerAge : Shavit_GetClientStageTime(client);
				applyStartLimit = gB_StageStartLimit[stage] && stageAge <= 0.8;
			}
		}

		if (applyStartLimit)
		{
			float curVel[3];
			GetEntPropVector(client, Prop_Data, "m_vecAbsVelocity", curVel);
			float xy = SquareRoot(curVel[0] * curVel[0] + curVel[1] * curVel[1]);

			float cap = 350.0;
			int shortJumpTicks = RoundToNearest(0.6 / GetTickInterval());
			if (gB_Rehopped[client])
			{
				cap = 270.0;
			}
			else if (onGround || (gI_LastJumpTick[client] > 0 && (tickcount - gI_LastJumpTick[client]) < shortJumpTicks))
			{
				cap = 330.0;
			}

			if (xy > cap)
			{
				float scale = cap / xy;
				curVel[0] *= scale;
				curVel[1] *= scale;
				SetClientVelocity(client, curVel);
			}
		}
	}

	gB_WasOnGround[client] = onGround;
	return changed ? Plugin_Changed : Plugin_Continue;
}
