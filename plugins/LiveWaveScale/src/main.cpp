// REAPER LiveWaveScale - Pro Tools style live recording waveform scaling
// Standalone REAPER extension plugin (zero conflict with REAPER QuickPunch).
// Toggleable via Options -> Live waveform scale (Pro Tools style).

#define REAPERAPI_MINIMAL
#define REAPERAPI_WANT_Audio_RegHardwareHook
#define REAPERAPI_WANT_CountTrackMediaItems
#define REAPERAPI_WANT_CountTracks
#define REAPERAPI_WANT_CreateTakeAudioAccessor
#define REAPERAPI_WANT_DestroyAudioAccessor
#define REAPERAPI_WANT_GetActiveTake
#define REAPERAPI_WANT_GetAudioAccessorSamples
#define REAPERAPI_WANT_GetAudioAccessorStartTime
#define REAPERAPI_WANT_GetCursorPosition
#define REAPERAPI_WANT_GetExtState
#define REAPERAPI_WANT_GetMainHwnd
#define REAPERAPI_WANT_GetMediaItemInfo_Value
#define REAPERAPI_WANT_GetMediaItemTake_Peaks
#define REAPERAPI_WANT_GetMediaItemTake_Source
#define REAPERAPI_WANT_GetMediaItemTakeInfo_Value
#define REAPERAPI_WANT_GetMediaSourceNumChannels
#define REAPERAPI_WANT_GetMediaSourceSampleRate
#define REAPERAPI_WANT_GetMediaTrackInfo_Value
#define REAPERAPI_WANT_GetNumAudioInputs
#define REAPERAPI_WANT_GetOutputLatency
#define REAPERAPI_WANT_GetPlayPosition
#define REAPERAPI_WANT_GetPlayState
#define REAPERAPI_WANT_GetSet_ArrangeView2
#define REAPERAPI_WANT_GetTake
#define REAPERAPI_WANT_GetTrack
#define REAPERAPI_WANT_GetTrackMediaItem
#define REAPERAPI_WANT_RefreshToolbar2
#define REAPERAPI_WANT_SetExtState
#define REAPERAPI_WANT_get_config_var
#define REAPERAPI_WANT_projectconfig_var_addr
#define REAPERAPI_WANT_projectconfig_var_getoffs

#include <algorithm>
#include <atomic>
#include <cstring>

#include "wave_overlay.h"

#define REAPERAPI_IMPLEMENT
#include "reaper_plugin_functions.h"

#ifndef _WIN32
#include "swell/swell.h"
#undef min
#undef max
#endif

static constexpr int MAX_HW_CH = 32;
static const char* EXT_SEC = "LiveWaveScale";
static const char* EXT_KEY_ENABLED = "enabled";

static reaper_plugin_info_t* g_rec = nullptr;
static HWND g_mainHwnd = nullptr;
static int g_cmdToggle = 0;
static bool g_enabled = true;

static audio_hook_register_t g_audioHook{};
static bool g_hookRegistered = false;
static std::atomic<int> g_numAudioInputs{2};

static void OnAudioBuffer(bool isPost, int len, double srate, audio_hook_register_t* reg) {
  if (isPost || !g_enabled || !reg || !reg->GetBuffer || len <= 0) return;

  int curState = GetPlayState();
  if ((curState & 4) == 0 || srate < 8000.0) return;

  int rawNch = reg->input_nch;
  if (rawNch <= 0) rawNch = g_numAudioInputs.load(std::memory_order_relaxed);
  int nch = std::min(rawNch, MAX_HW_CH);
  if (nch <= 0) return;

  const double* chPtrs[MAX_HW_CH];
  for (int ch = 0; ch < nch; ++ch) {
    chPtrs[ch] = reg->GetBuffer(false, ch);
  }
  WaveOverlay_OnAudioBlockDouble(chPtrs, nch, len, srate, curState);
}

static void CALLBACK TimerProc(HWND, UINT, UINT_PTR, DWORD) {
  int curPlayState = GetPlayState();

#ifdef __APPLE__
  // Keep immediate transport transitions, but do only cheap GetPlayState calls
  // on most idle ticks. Full maintenance runs about five times per second.
  static int idleTicks = 0;
  static int lastPlayState = -1;
  bool isRec = (curPlayState & 4) != 0;
  bool needsMaintenance = (g_enabled != g_hookRegistered) || WaveOverlay_IsPostRecordPending();
  if (!isRec && curPlayState == lastPlayState && !needsMaintenance) {
    if (++idleTicks < 13) return;
  }
  idleTicks = 0;
  lastPlayState = curPlayState;
#endif

  int hwIn = GetNumAudioInputs();
  if (hwIn > 0) g_numAudioInputs.store(hwIn, std::memory_order_relaxed);

  if (g_enabled) {
    if (!g_hookRegistered) {
      memset(&g_audioHook, 0, sizeof(g_audioHook));
      g_audioHook.OnAudioBuffer = OnAudioBuffer;
      g_hookRegistered = (Audio_RegHardwareHook(true, &g_audioHook) != 0);
    }
  } else if (g_hookRegistered) {
    Audio_RegHardwareHook(false, &g_audioHook);
    g_hookRegistered = false;
  }

  double playPos = GetPlayPosition ? GetPlayPosition() : 0.0;
  WaveOverlay_Tick(curPlayState, playPos, g_enabled);
}

static bool OnCommand(int command, int flag) {
  (void)flag;
  if (command == g_cmdToggle) {
    g_enabled = !g_enabled;
    SetExtState(EXT_SEC, EXT_KEY_ENABLED, g_enabled ? "1" : "0", true);
    RefreshToolbar2(0, g_cmdToggle);
    if (!g_enabled) {
      WaveOverlay_Tick(0, 0.0, false);
    }
    return true;
  }
  return false;
}

static bool OnCommand2(KbdSectionInfo* sec, int command, int val, int valhw, int relmode, HWND hwnd) {
  (void)sec; (void)val; (void)valhw; (void)relmode; (void)hwnd;
  return OnCommand(command, 0);
}

static int ToggleStateCallback(int command) {
  if (command == g_cmdToggle) return g_enabled ? 1 : 0;
  return -1;
}

static void MenuHook(const char* menuidstr, HMENU menu, int flag) {
  if (!menuidstr || !menu || flag != 0) return;
  if (strcmp(menuidstr, "Main options") == 0) {
    MENUITEMINFO mi{};
    mi.cbSize = sizeof(mi);
    mi.fMask = MIIM_ID | MIIM_TYPE | MIIM_STATE;
    mi.fType = MFT_STRING;
    mi.fState = g_enabled ? MFS_CHECKED : MFS_UNCHECKED;
    mi.wID = g_cmdToggle;
    mi.dwTypeData = (char*)"Live waveform scale (Pro Tools style)";
    InsertMenuItem(menu, GetMenuItemCount(menu), TRUE, &mi);
  }
}

extern "C" REAPER_PLUGIN_DLL_EXPORT int ReaperPluginEntry(
    REAPER_PLUGIN_HINSTANCE hInstance, reaper_plugin_info_t* rec) {
  (void)hInstance;
  if (!rec) {
    if (g_mainHwnd) KillTimer(g_mainHwnd, 9043);
    if (g_hookRegistered && Audio_RegHardwareHook) {
      Audio_RegHardwareHook(false, &g_audioHook);
      g_hookRegistered = false;
    }
    WaveOverlay_Shutdown();
    return 0;
  }
  if (rec->caller_version != REAPER_PLUGIN_VERSION || !rec->GetFunc) return 0;

  g_rec = rec;
  if (REAPERAPI_LoadAPI(rec->GetFunc) > 0) return 0;

  g_mainHwnd = rec->hwnd_main;

  const char* enStr = GetExtState(EXT_SEC, EXT_KEY_ENABLED);
  if (enStr && enStr[0]) g_enabled = (strcmp(enStr, "0") != 0);

  static custom_action_register_t actToggle = {
      0, "LIVEWAVESCALE_TOGGLE", "REAPER LiveWaveScale: Toggle", nullptr};
  g_cmdToggle = rec->Register("custom_action", &actToggle);

  rec->Register("hookcommand2", (void*)OnCommand2);
  rec->Register("hookcommand", (void*)OnCommand);
  rec->Register("toggleaction", (void*)ToggleStateCallback);
  rec->Register("hookcustommenu", (void*)MenuHook);

  SetTimer(g_mainHwnd, 9043, 15, TimerProc);
  return 1;
}
