#include <cassert>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#define SWELL_PROVIDED_BY_APP
#include "reaper_plugin.h"

typedef void (*TimerCb)(HWND, UINT, UINT_PTR, DWORD);
static TimerCb g_capturedTimer = nullptr;

static UINT_PTR mockSetTimer(HWND, UINT_PTR id, UINT, TimerCb cb) {
  g_capturedTimer = cb;
  return id;
}
static BOOL mockKillTimer(HWND, UINT_PTR) { return TRUE; }
static int mockGetMenuItemCount(HMENU) { return 0; }
static BOOL mockInsertMenuItem(HMENU, UINT, BOOL, const MENUITEMINFO*) { return TRUE; }
static DWORD mockCheckMenuItem(HMENU, UINT, UINT) { return 0; }
static HMENU mockCreatePopupMenu() { return (HMENU)0x10; }

#define SetTimer mockSetTimer
#define KillTimer mockKillTimer
#define GetMenuItemCount mockGetMenuItemCount
#define InsertMenuItem mockInsertMenuItem
#define CheckMenuItem mockCheckMenuItem
#define CreatePopupMenu mockCreatePopupMenu

#include "../src/main.cpp"

struct MockSource : PCM_source {
  std::string type, path;
  int nch;
  double srate, len;
  MockSource(std::string t, std::string p, int c, double sr, double l)
      : type(std::move(t)), path(std::move(p)), nch(c), srate(sr), len(l) {}
  PCM_source* Duplicate() override { return new MockSource(*this); }
  bool IsAvailable() override { return true; }
  const char* GetType() override { return type.c_str(); }
  const char* GetFileName() override { return path.c_str(); }
  bool SetFileName(const char* p) override { path = p; return true; }
  int GetNumChannels() override { return nch; }
  double GetSampleRate() override { return srate; }
  double GetLength() override { return len; }
  int PropertiesWindow(HWND) override { return 0; }
  void GetSamples(PCM_source_transfer_t* block) override {
    int avail = (int)std::llround(len * srate) - (int)std::llround(block->time_s * srate);
    int out = std::min(block->length, std::max(0, avail));
    for (int i = 0; i < out * block->nch; ++i) block->samples[i] = 0.25;
    block->samples_out = out;
  }
  void GetPeakInfo(PCM_source_peaktransfer_t*) override {}
  void SaveState(ProjectStateContext*) override {}
  int LoadState(const char*, ProjectStateContext*) override { return 0; }
  void Peaks_Clear(bool) override {}
  int PeaksBuild_Begin() override { return 0; }
  int PeaksBuild_Run() override { return 0; }
  void PeaksBuild_Finish() override {}
};

static std::string g_sinkPath, g_sinkFourCC;
static int g_sinkFrames = 0;
static double g_sinkFirstPre = 0.0;

struct MockSink : PCM_sink {
  std::string path;
  int nch;
  double srate;
  int frames = 0;
  MockSink(const char* p, const char* cfg, int sz, int c, double sr)
      : path(p), nch(c), srate(sr) {
    g_sinkPath = p;
    g_sinkFourCC = (cfg && sz >= 4) ? std::string(cfg, 4) : "";
    g_sinkFrames = 0;
    g_sinkFirstPre = -999.0;
  }
  void GetOutputInfoString(char*, int) override {}
  const char* GetFileName() override { return path.c_str(); }
  int GetNumChannels() override { return nch; }
  double GetLength() override { return frames / srate; }
  INT64 GetFileSize() override { return 0; }
  void WriteMIDI(MIDI_eventlist*, int, double) override {}
  void WriteDoubles(ReaSample** samples, int len, int, int offset, int) override {
    if (frames == 0 && len > 0 && samples[0]) g_sinkFirstPre = samples[0][offset];
    frames += len;
    g_sinkFrames += len;
  }
};

static int m_playState = 0;
static double m_time = 10.0;
static bool m_hasInputFX = true;
static bool m_hasTap = true;
static int m_recMon = 1;
static int m_recArm = 1;
static int m_recInput = 0;
static int m_items = 0;
static MockSource* m_src = nullptr;
static double m_startOffs = 0.0;
static bool m_usePlayPosOverride = false;
static double m_playPosOverride = -1.0;
static double m_itemPos = 3700.0;
static std::vector<double> m_gmem(2000000, 0.0);
static std::string m_gmemName;
static double m_hwBuf[48000];
static int m_cmdToggle = 0, m_cmdUnlim = 0;
static int m_nextCmd = 60000;
static int m_undoBegin = 0, m_undoEnd = 0;
static std::string m_undoLabel;
static std::string m_keepOriginal = "1";
static std::string m_settingsScript;
static int m_settingsCommand = 0;

static double* f_GetHwBuf(bool, int);
static int f_RegHook(bool isAdd, audio_hook_register_t* reg) {
  if (isAdd && reg) {
    reg->input_nch = 1;
    reg->GetBuffer = f_GetHwBuf;
  }
  return 1;
}
static int f_GetPlayState() { return m_playState; }
static ReaProject* f_EnumProj(int i, char*, int) { return i == -1 ? (ReaProject*)0x1 : nullptr; }
static int f_CountTracks(ReaProject*) { return 1; }
static MediaTrack* f_GetTrack(ReaProject*, int) { return (MediaTrack*)0x2; }
static double f_GetTrackInfo(MediaTrack*, const char* k) {
  if (strcmp(k, "I_RECARM") == 0) return (double)m_recArm;
  if (strcmp(k, "I_RECMON") == 0) return (double)m_recMon;
  if (strcmp(k, "I_RECINPUT") == 0) return (double)m_recInput;
  return 0.0;
}
static int f_GetNumAudioInputs() { return 2; }
static int f_GetRecCnt(MediaTrack*) { return (m_hasInputFX ? 1 : 0) + (m_hasTap ? 1 : 0); }
static bool f_GetFXName(MediaTrack*, int idx, char* b, int sz) {
  int i = idx - 0x1000000;
  if (m_hasTap && i == (m_hasInputFX ? 1 : 0)) snprintf(b, sz, "JS: QuickPunch_InputFX_Tap");
  else snprintf(b, sz, "VST3: RX 11 Mouth De-click");
  return true;
}
static bool f_FXEn(MediaTrack*, int) { return true; }
static bool f_FXOff(MediaTrack*, int) { return false; }
static int f_CountItems(MediaTrack*) { return m_items; }
static MediaItem* f_GetItem(MediaTrack*, int idx) { return (MediaItem*)(intptr_t)(0x10 + idx); }
static int f_CountTakes(MediaItem*) { return 1; }
static MediaItem_Take* f_GetTake(MediaItem*, int) { return (MediaItem_Take*)0x4; }
static void* f_TakeInfoPtr(MediaItem_Take*, const char* k, void* v) {
  if (strcmp(k, "P_SOURCE") == 0) { if (v) m_src = (MockSource*)v; return m_src; }
  return nullptr;
}
static double f_TakeInfoVal(MediaItem_Take*, const char* k) {
  if (strcmp(k, "D_STARTOFFS") == 0) return m_startOffs;
  if (strcmp(k, "D_PLAYRATE") == 0) return 1.0;
  return 0.0;
}
static bool f_SetTakeInfoVal(MediaItem_Take*, const char* k, double v) {
  if (strcmp(k, "D_STARTOFFS") == 0) m_startOffs = v;
  return true;
}
static void f_SrcType(PCM_source* s, char* b, int sz) { snprintf(b, sz, "%s", s->GetType()); }
static void f_SrcFile(PCM_source* s, char* b, int sz) { snprintf(b, sz, "%s", s->GetFileName()); }
static PCM_sink* f_Sink(ReaProject*, const char* fn, const char* c, int sz, int nch, int sr, bool) {
  return new MockSink(fn, c, sz, nch, sr);
}
static PCM_source* f_SrcFromFile(const char* fn) {
  std::string t = strstr(fn, ".flac") ? "FLAC" : "WAVE";
  return new MockSource(t, fn, 1, 48000.0, 7.0);
}
static void f_Peaks(PCM_source*, int) {}
static void f_UpdArr() {}
static void f_MarkDirty(ReaProject*) {}
static void f_Undo(ReaProject*, const char*, int, int) {}
static void f_UndoBegin() { ++m_undoBegin; }
static void f_UndoEnd(const char* label, int) {
  ++m_undoEnd;
  m_undoLabel = label ? label : "";
}
static void f_RefTb(int, int) {}
static void f_AddExtMenu() {}
static double f_Time() { return m_time; }
static double f_GetCursorPos() { return 3600.0; }
static double f_GetPlayPos2() {
  return m_usePlayPosOverride ? m_playPosOverride : 3600.0 + (m_time - 10.0);
}
static double f_GetItemInfoVal(MediaItem*, const char* k) {
  if (strcmp(k, "D_POSITION") == 0) return m_itemPos;
  return 0.0;
}
static const char* f_GetExt(const char*, const char* key) {
  if (strcmp(key, "keep_original") == 0) return m_keepOriginal.c_str();
  return "";
}
static void f_SetExt(const char*, const char*, const char*, bool) {}
static bool f_UserIn(const char*, int, const char*, char*, int) { return false; }
static const char* f_ResourcePath() { return "/tmp/reaper-resource"; }
static int f_AddScript(bool, int, const char* path, bool) {
  m_settingsScript = path ? path : "";
  return 45678;
}
static void f_MainCommand(int command, int) {
  if (command == 45678) m_settingsCommand = command;
}
static const char* f_GmemAttach(const char* n) {
  static std::string p; p = m_gmemName; m_gmemName = n ? n : ""; return p.c_str();
}
static double f_GmemRead(int i) {
  if (m_gmemName != "QuickPunch_Tap" || i < 0 || i >= (int)m_gmem.size()) return 0.0;
  return m_gmem[i];
}
static double* f_GetHwBuf(bool, int) { return m_hwBuf; }

static int f_Reg(const char* n, void* info) {
  if (strcmp(n, "custom_action") == 0) {
    auto* a = (custom_action_register_t*)info;
    int id = m_nextCmd++;
    if (strcmp(a->idStr, "QUICKPUNCH_TOGGLE") == 0) m_cmdToggle = id;
    if (strcmp(a->idStr, "QUICKPUNCH_UNLIMITED") == 0) m_cmdUnlim = id;
    return id;
  }
  return 1;
}
static void* f_GetFunc(const char* n) {
  if (strcmp(n, "Audio_RegHardwareHook") == 0) return (void*)f_RegHook;
  if (strcmp(n, "GetPlayState") == 0) return (void*)f_GetPlayState;
  if (strcmp(n, "EnumProjects") == 0) return (void*)f_EnumProj;
  if (strcmp(n, "CountTracks") == 0) return (void*)f_CountTracks;
  if (strcmp(n, "GetTrack") == 0) return (void*)f_GetTrack;
  if (strcmp(n, "GetMediaTrackInfo_Value") == 0) return (void*)f_GetTrackInfo;
  if (strcmp(n, "GetNumAudioInputs") == 0) return (void*)f_GetNumAudioInputs;
  if (strcmp(n, "TrackFX_GetRecCount") == 0) return (void*)f_GetRecCnt;
  if (strcmp(n, "TrackFX_GetFXName") == 0) return (void*)f_GetFXName;
  if (strcmp(n, "TrackFX_GetEnabled") == 0) return (void*)f_FXEn;
  if (strcmp(n, "TrackFX_GetOffline") == 0) return (void*)f_FXOff;
  if (strcmp(n, "CountTrackMediaItems") == 0) return (void*)f_CountItems;
  if (strcmp(n, "GetTrackMediaItem") == 0) return (void*)f_GetItem;
  if (strcmp(n, "CountTakes") == 0) return (void*)f_CountTakes;
  if (strcmp(n, "GetTake") == 0) return (void*)f_GetTake;
  if (strcmp(n, "GetSetMediaItemTakeInfo") == 0) return (void*)f_TakeInfoPtr;
  if (strcmp(n, "GetMediaItemTakeInfo_Value") == 0) return (void*)f_TakeInfoVal;
  if (strcmp(n, "SetMediaItemTakeInfo_Value") == 0) return (void*)f_SetTakeInfoVal;
  if (strcmp(n, "GetMediaSourceType") == 0) return (void*)f_SrcType;
  if (strcmp(n, "GetMediaSourceFileName") == 0) return (void*)f_SrcFile;
  if (strcmp(n, "PCM_Sink_CreateEx") == 0) return (void*)f_Sink;
  if (strcmp(n, "PCM_Source_CreateFromFile") == 0) return (void*)f_SrcFromFile;
  if (strcmp(n, "PCM_Source_BuildPeaks") == 0) return (void*)f_Peaks;
  if (strcmp(n, "UpdateArrange") == 0) return (void*)f_UpdArr;
  if (strcmp(n, "MarkProjectDirty") == 0) return (void*)f_MarkDirty;
  if (strcmp(n, "Undo_OnStateChangeEx2") == 0) return (void*)f_Undo;
  if (strcmp(n, "Undo_BeginBlock") == 0) return (void*)f_UndoBegin;
  if (strcmp(n, "Undo_EndBlock") == 0) return (void*)f_UndoEnd;
  if (strcmp(n, "RefreshToolbar2") == 0) return (void*)f_RefTb;
  if (strcmp(n, "AddExtensionsMainMenu") == 0) return (void*)f_AddExtMenu;
  if (strcmp(n, "time_precise") == 0) return (void*)f_Time;
  if (strcmp(n, "GetCursorPosition") == 0) return (void*)f_GetCursorPos;
  if (strcmp(n, "GetPlayPosition2") == 0) return (void*)f_GetPlayPos2;
  if (strcmp(n, "GetMediaItemInfo_Value") == 0) return (void*)f_GetItemInfoVal;
  if (strcmp(n, "GetExtState") == 0) return (void*)f_GetExt;
  if (strcmp(n, "SetExtState") == 0) return (void*)f_SetExt;
  if (strcmp(n, "GetUserInputs") == 0) return (void*)f_UserIn;
  if (strcmp(n, "GetResourcePath") == 0) return (void*)f_ResourcePath;
  if (strcmp(n, "AddRemoveReaScript") == 0) return (void*)f_AddScript;
  if (strcmp(n, "Main_OnCommand") == 0) return (void*)f_MainCommand;
  if (strcmp(n, "gmem_attach") == 0) return (void*)f_GmemAttach;
  if (strcmp(n, "gmem_read") == 0) return (void*)f_GmemRead;
  return nullptr;
}

static void runPunchCycle(const char* recType, const char* recPath, double playDur) {
  g_sinkPath.clear();
  g_sinkFourCC.clear();
  g_sinkFrames = 0;
  m_undoBegin = 0;
  m_undoEnd = 0;
  m_undoLabel.clear();
  m_items = 0;
  m_startOffs = 0.0;
  m_itemPos = 3700.0;
  m_src = new MockSource(recType, recPath, 1, 48000.0, 2.0);

  if (playDur > 0.0) {
    m_playState = 1;
    g_capturedTimer(nullptr, 0, 0, 0);
    // Feed audio blocks while playing so g_playAccumBuf accumulates
    int secs = (int)std::ceil(playDur);
    for (int s = 0; s < secs; ++s) {
      g_audioHook.OnAudioBuffer(false, 48000, 48000.0, &g_audioHook);
      g_capturedTimer(nullptr, 0, 0, 0);
    }
    m_time += playDur;
  }
  m_playState = 5; // Record punch-in
  g_capturedTimer(nullptr, 0, 0, 0);
  m_items = 1;
  m_playState = 0; // Stop
  g_capturedTimer(nullptr, 0, 0, 0);
  m_time += 0.25;
  g_capturedTimer(nullptr, 0, 0, 0);
}

static void runSeekDuringRecord(const char* path, double itemPos) {
  g_sinkPath.clear();
  g_sinkFourCC.clear();
  g_sinkFrames = 0;
  m_undoBegin = 0;
  m_undoEnd = 0;
  m_undoLabel.clear();
  m_items = 0;
  m_startOffs = 0.0;
  m_itemPos = itemPos;
  m_src = new MockSource("FLAC", path, 1, 48000.0, 2.0);
  m_time = 2000.0;
  m_usePlayPosOverride = true;
  m_playPosOverride = 100.0;

  // Play from 100s, then punch in at 102s with a valid two-second pre-roll.
  m_playState = 1;
  g_capturedTimer(nullptr, 0, 0, 0);
  g_audioHook.OnAudioBuffer(false, 48000, 48000.0, &g_audioHook);
  m_time += 2.0;
  m_playPosOverride = 102.0;
  g_capturedTimer(nullptr, 0, 0, 0);
  m_playState = 5;
  g_capturedTimer(nullptr, 0, 0, 0);

  // A ruler jump to 105s must not attach 100-102s pre-roll to that new segment.
  m_items = 1;
  m_playPosOverride = 105.0;
  m_time += 0.03;
  g_capturedTimer(nullptr, 0, 0, 0);
  assert(g_snap.seekDuringRecord);

  m_playState = 0;
  g_capturedTimer(nullptr, 0, 0, 0);
  m_time += 0.20;
  g_capturedTimer(nullptr, 0, 0, 0);
  m_usePlayPosOverride = false;
}

int main() {
  reaper_plugin_info_t rec = {REAPER_PLUGIN_VERSION, (HWND)0x1, f_Reg, f_GetFunc};
  assert(ReaperPluginEntry(nullptr, &rec) == 1);
  assert(g_capturedTimer != nullptr);
  OnCommand(g_cmdSetLen, 0);
  assert(m_settingsCommand == 45678);
  assert(m_settingsScript.find("Scripts/QuickPunch/QuickPunch Settings.lua") != std::string::npos);
  printf("Settings action opens the ReaImGui companion: PASSED\n");

  for (int i = 0; i < 48000; ++i) m_hwBuf[i] = 0.55;
  g_audioHook.input_nch = 1;
  g_audioHook.GetBuffer = f_GetHwBuf;

  m_gmem[0] = 48000.0;
  m_gmem[1] = 480000.0;
  m_gmem[2] = 300000.0;
  m_gmem[3] = 2.0;
  for (int i = 0; i < 480000 * 2; ++i) m_gmem[16 + i] = 0.88;

  // Scenario 1: Unlimited from Play (15s Play -> FLAC + Input FX Tap)
  g_unlimitedFromPlay = true;
  m_hasInputFX = true; m_hasTap = true;
  FILE* original = fopen("/tmp/take1.flac", "wb");
  assert(original != nullptr);
  fputs("original must survive QuickPunch finalize", original);
  fclose(original);
  runPunchCycle("FLAC", "/tmp/take1.flac", 6.0);
  assert(g_sinkPath == "/tmp/take1-pre.flac");
  assert(g_sinkFourCC == "calf");
  assert(g_sinkFrames == 8 * 48000); // 6s pre + 2s orig
  assert(std::abs(g_sinkFirstPre - 0.88) < 1e-6);
  assert(std::abs(m_startOffs - 6.0) < 1e-6);
  original = fopen("/tmp/take1.flac", "rb");
  assert(original != nullptr); // undo must be able to restore this source
  fclose(original);
  assert(m_undoBegin == 1 && m_undoEnd == 1);
  assert(m_undoLabel == "QuickPunch Finalize");
  std::remove("/tmp/take1.flac");
  printf("Scenario 1 (FLAC + Tap + undo step + original preserved): PASSED\n");

  // Save disk space: delete the original only after -pre is attached.
  m_keepOriginal = "0";
  original = fopen("/tmp/take1-save.flac", "wb");
  assert(original != nullptr);
  fputs("delete in space-saving mode", original);
  fclose(original);
  runPunchCycle("FLAC", "/tmp/take1-save.flac", 6.0);
  assert(g_sinkPath == "/tmp/take1-save-pre.flac");
  original = fopen("/tmp/take1-save.flac", "rb");
  assert(original == nullptr);
  assert(m_undoBegin == 1 && m_undoEnd == 1);
  m_keepOriginal = "1";
  printf("Save disk space removes only the original: PASSED\n");

  // Scenario 2: Unlimited from Play (15s Play > 10s ring -> accumCopy preserves all 15s!)
  m_hasInputFX = true; m_hasTap = false;
  runPunchCycle("FLAC", "/tmp/take2.flac", 15.0);
  assert(g_sinkPath == "/tmp/take2-pre.flac");
  assert(g_sinkFourCC == "calf");
  assert(g_sinkFrames == 17 * 48000); // 15s pre + 2s orig
  assert(std::abs(g_sinkFirstPre - 0.55) < 1e-6);
  assert(std::abs(m_startOffs - 15.0) < 1e-6);
  printf("Scenario 2 (Unlimited 15s Play -> full 15s accumulated): PASSED\n");

  // Scenario 3: Fixed max length mode (10s) with 15s Play -> capped at 10s
  OnCommand(m_cmdUnlim, 0);
  assert(g_unlimitedFromPlay == false);
  runPunchCycle("WAVE", "/tmp/take3.wav", 15.0);
  assert(g_sinkPath == "/tmp/take3-pre.wav");
  assert(g_sinkFourCC == "evaw");
  assert(std::abs(m_startOffs - 10.0) < 1e-6);
  printf("Scenario 3 (Fixed max length 10s cap): PASSED\n");

  // Scenario 4: Clamp to Play start (1.5s < 10s)
  runPunchCycle("FLAC", "/tmp/take4.flac", 1.5);
  assert(std::abs(m_startOffs - 1.5) < 1e-6);
  printf("Scenario 4 (Clamp to Play start 1.5s): PASSED\n");

  // Scenario 5: Record from Stop -> 0s pre-record, no empty undo step
  runPunchCycle("FLAC", "/tmp/take5.flac", 0.0);
  assert(g_sinkPath.empty());
  assert(m_startOffs == 0.0);
  assert(m_undoBegin == 0 && m_undoEnd == 0);
  printf("Scenario 5 (Record from Stop -> 0s + no empty undo): PASSED\n");

  // Scenario 6: Unsupported format (AIFF) skipped, no empty undo step
  runPunchCycle("AIFF", "/tmp/take6.aiff", 4.0);
  assert(g_sinkPath.empty());
  assert(m_undoBegin == 0 && m_undoEnd == 0);
  printf("Scenario 6 (Unsupported AIFF + no empty undo): PASSED\n");

  // Scenario 7: A seek keeps pre-roll on the original segment, never on a new position.
  m_hasInputFX = false; m_hasTap = false;
  g_unlimitedFromPlay = true;
  runSeekDuringRecord("/tmp/seek-original.flac", 102.0);
  assert(g_sinkPath == "/tmp/seek-original-pre.flac");
  assert(g_sinkFrames == 4 * 48000); // valid 2s pre-roll + 2s original
  assert(std::abs(m_startOffs - 2.0) < 1e-6);
  printf("Scenario 7a (Seek preserves pre-roll on original segment): PASSED\n");

  runSeekDuringRecord("/tmp/seek-moved.flac", 105.0);
  assert(g_sinkPath.empty()); // never attach old-position pre-roll to the moved segment
  assert(m_undoBegin == 0 && m_undoEnd == 0);
  printf("Scenario 7b (Seek does not attach stale pre-roll to moved segment): PASSED\n");

  // Scenario 8: Multi-punch in single Play (punch-out -> 2nd punch-in has NO silence pad)
  g_unlimitedFromPlay = true;
  m_hasInputFX = false; m_hasTap = false;
  m_recArm = 1; m_recInput = 0;
  m_time += 0.30;
  g_capturedTimer(nullptr, 0, 0, 0);
  // 1) Play for 3s
  m_playState = 1;
  g_capturedTimer(nullptr, 0, 0, 0);
  for (int s = 0; s < 3; ++s) {
    g_audioHook.OnAudioBuffer(false, 48000, 48000.0, &g_audioHook);
    g_capturedTimer(nullptr, 0, 0, 0);
  }
  m_time += 3.0;
  // 2) 1st Record for 4s (audio hook frozen during Rec)
  g_sinkPath.clear(); g_sinkFrames = 0; m_items = 0; m_startOffs = 0.0;
  m_src = new MockSource("FLAC", "/tmp/mp1.flac", 1, 48000.0, 4.0);
  m_playState = 5;
  g_capturedTimer(nullptr, 0, 0, 0);
  m_items = 1;
  m_time += 4.0;
  // 3) Punch-out back to Play (stays playing for 5s)
  m_playState = 1;
  g_capturedTimer(nullptr, 0, 0, 0);
  m_time += 0.25;
  g_capturedTimer(nullptr, 0, 0, 0); // finalizes 1st item
  assert(g_sinkPath == "/tmp/mp1-pre.flac");
  assert(std::abs(m_startOffs - 3.0) < 1e-6);
  for (int s = 0; s < 5; ++s) {
    g_audioHook.OnAudioBuffer(false, 48000, 48000.0, &g_audioHook);
    g_capturedTimer(nullptr, 0, 0, 0);
  }
  m_time += 4.75; // total 5.0s since punch-out
  // 4) 2nd Record -> Stop
  g_sinkPath.clear(); g_sinkFrames = 0; m_startOffs = 0.0;
  m_src = new MockSource("FLAC", "/tmp/mp2.flac", 1, 48000.0, 2.0);
  m_playState = 5;
  g_capturedTimer(nullptr, 0, 0, 0);
  m_items = 2;
  m_time += 2.0;
  m_playState = 0;
  g_capturedTimer(nullptr, 0, 0, 0);
  m_time += 0.25;
  g_capturedTimer(nullptr, 0, 0, 0);
  assert(g_sinkPath == "/tmp/mp2-pre.flac");
  assert(std::abs(g_sinkFirstPre - 0.55) < 1e-6);
  assert(std::abs(m_startOffs - 5.0) < 1e-6);
  printf("Scenario 8 (Multi-punch in single Play -> no silence pad): PASSED\n");

  // Scenario 9: Unarmed or MIDI -> hook unregistered
  m_recArm = 0;
  m_time += 0.30;
  g_capturedTimer(nullptr, 0, 0, 0);
  assert(g_hookRegistered == false);
  m_recArm = 1; m_recInput = 4096;
  m_time += 0.30;
  g_capturedTimer(nullptr, 0, 0, 0);
  assert(g_hookRegistered == false);
  printf("Scenario 9 (Incompatible/unarmed -> hook unregistered): PASSED\n");

  ReaperPluginEntry(nullptr, nullptr);
  return 0;
}
