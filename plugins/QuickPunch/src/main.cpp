// REAPER QuickPunch - Pro Tools style QuickPunch for REAPER
// Supports:
//   - FLAC and WAV (24-bit) via PCM_Source + PCM_Sink_CreateEx
//   - Unlimited pre-record from Play start (or fixed max length 0.1..300s)
//   - Input FX via QuickPunch_InputFX_Tap JSFX (when monitoring is ON) or hardware fallback
//   - Sample-accurate Pearson cross-correlation seam alignment + micro-crossfade
//   - Zero audio-thread overhead when no compatible audio tracks are armed
//   - Mid-recording seek support: avoids reusing stale pre-roll on moved segments

#define REAPERAPI_MINIMAL
#define REAPERAPI_WANT_AddExtensionsMainMenu
#define REAPERAPI_WANT_AddRemoveReaScript
#define REAPERAPI_WANT_Audio_RegHardwareHook
#define REAPERAPI_WANT_CountTakes
#define REAPERAPI_WANT_CountTrackMediaItems
#define REAPERAPI_WANT_CountTracks
#define REAPERAPI_WANT_EnumProjects
#define REAPERAPI_WANT_GetCursorPosition
#define REAPERAPI_WANT_GetExtState
#define REAPERAPI_WANT_GetMediaItemInfo_Value
#define REAPERAPI_WANT_GetMediaItemTakeInfo_Value
#define REAPERAPI_WANT_GetMediaSourceFileName
#define REAPERAPI_WANT_GetMediaSourceType
#define REAPERAPI_WANT_GetMediaTrackInfo_Value
#define REAPERAPI_WANT_GetNumAudioInputs
#define REAPERAPI_WANT_GetPlayPosition2
#define REAPERAPI_WANT_GetPlayState
#define REAPERAPI_WANT_GetResourcePath
#define REAPERAPI_WANT_GetSetMediaItemTakeInfo
#define REAPERAPI_WANT_GetTake
#define REAPERAPI_WANT_GetTrack
#define REAPERAPI_WANT_GetTrackMediaItem
#define REAPERAPI_WANT_GetUserInputs
#define REAPERAPI_WANT_Main_OnCommand
#define REAPERAPI_WANT_MarkProjectDirty
#define REAPERAPI_WANT_PCM_Sink_CreateEx
#define REAPERAPI_WANT_PCM_Source_BuildPeaks
#define REAPERAPI_WANT_PCM_Source_CreateFromFile
#define REAPERAPI_WANT_RefreshToolbar2
#define REAPERAPI_WANT_SetExtState
#define REAPERAPI_WANT_SetMediaItemTakeInfo_Value
#define REAPERAPI_WANT_TrackFX_GetEnabled
#define REAPERAPI_WANT_TrackFX_GetFXName
#define REAPERAPI_WANT_TrackFX_GetOffline
#define REAPERAPI_WANT_TrackFX_GetRecCount
#define REAPERAPI_WANT_Undo_BeginBlock
#define REAPERAPI_WANT_Undo_EndBlock
#define REAPERAPI_WANT_UpdateArrange
#define REAPERAPI_WANT_time_precise

#define REAPERAPI_IMPLEMENT
#include "reaper_plugin.h"
#include "reaper_plugin_functions.h"
#undef min
#undef max

#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>

#ifdef _WIN32
#include <windows.h>
#else
#include <unistd.h>
#endif

static reaper_plugin_info_t* g_rec = nullptr;
static HWND g_mainHwnd = nullptr;

// Extension state keys
static const char* EXT_SEC = "QuickPunch";
static const char* EXT_KEY_ENABLED = "enabled";
static const char* EXT_KEY_LEN = "seconds";
static const char* EXT_KEY_UNLIMITED = "unlimited_from_play";
static const char* EXT_KEY_KEEP_ORIGINAL = "keep_original";

static bool g_enabled = true;
static bool g_unlimitedFromPlay = true; // true = capture everything from Play start
static double g_preSeconds = 10.0;      // used when g_unlimitedFromPlay == false (0.1 .. 300.0)
static bool g_keepOriginal = true;      // Full Undo is always the default

// Registered command IDs
static int g_cmdToggle = 0;
static int g_cmdUnlimited = 0;
static int g_cmdSetLen = 0;

static void loadSettings() {
  if (!GetExtState) return;
  const char* enStr = GetExtState(EXT_SEC, EXT_KEY_ENABLED);
  if (enStr && enStr[0]) g_enabled = (strcmp(enStr, "0") != 0);
  const char* unlimStr = GetExtState(EXT_SEC, EXT_KEY_UNLIMITED);
  if (unlimStr && unlimStr[0]) g_unlimitedFromPlay = (strcmp(unlimStr, "0") != 0);
  const char* lenStr = GetExtState(EXT_SEC, EXT_KEY_LEN);
  if (lenStr && lenStr[0]) {
    double v = atof(lenStr);
    if (v >= 0.1 && v <= 300.0) g_preSeconds = v;
  }
  const char* keepStr = GetExtState(EXT_SEC, EXT_KEY_KEEP_ORIGINAL);
  if (keepStr && keepStr[0]) g_keepOriginal = (strcmp(keepStr, "0") != 0);
}

// gmem function pointers resolved from REAPER
typedef const char* (*gmem_attach_fn)(const char* name);
typedef double (*gmem_read_fn)(int index);
static gmem_attach_fn g_gmem_attach = nullptr;
static gmem_read_fn g_gmem_read = nullptr;
static const char* GMEM_TAP_NAME = "QuickPunch_Tap";

// Lock-free 10s ring buffer on audio thread (UI thread drains into g_playAccumBuf during Play)
static const int MAX_HW_CH = 32;
static const int MAX_RING_FRAMES = 10 * 48000;
static const double MAX_ACCUM_SECONDS = 600.0; // safety cap: 10 minutes per Play pass
static std::vector<float> g_ringBuf;           // interleaved: frame * g_ringCh + ch
static int g_ringFrames = 0;
static int g_ringCh = 0;
static std::atomic<double> g_ringSrate{48000.0};
static std::atomic<uint64_t> g_writeFrame{0};
static std::atomic<uint64_t> g_audioCalls{0};
static std::atomic<int> g_numAudioInputs{0};

// UI-thread Play accumulation buffer (supports unlimited length from Play start)
static std::vector<float> g_playAccumBuf; // interleaved: frame * g_ringCh + ch
static uint64_t g_playAccumReadFrame = 0;

static audio_hook_register_t g_audioHook = {};
static bool g_hookRegistered = false;

// Recording state tracking
static int g_prevPlayState = 0;
static bool g_pendingFinalize = false;
static double g_stopDetectTime = 0.0;
static double g_playStartTime = 0.0;
static double g_playStartPos = -1.0;
static constexpr double kSeekThresholdSeconds = 0.25;
// Track last known play position during recording to detect mid-recording seeks (ruler clicks)
static double g_lastRecPlayPos = -1.0;

struct TrackSnap {
  MediaTrack* track;
  int recInput;
  bool useTap;
  uint64_t tapWriteFrame;
  int tapNch;
  double tapSrate;
  int tapBufFrames;
  std::vector<MediaItem*> existingItems;
};

struct PunchSnapshot {
  ReaProject* proj = nullptr;
  uint64_t hwWriteFrame = 0;
  double hwSrate = 48000.0;
  double maxPreSeconds = 0.0;
  double playStartPos = -1.0;
  double recordStartPos = -1.0;
  bool seekDuringRecord = false;
  int accumCh = 0;
  std::vector<float> accumCopy;
  std::vector<TrackSnap> tracks;
};

static PunchSnapshot g_snap;

static void ensureRingCapacity(int wantedCh) {
  int ch = std::max(2, std::min(MAX_HW_CH, wantedCh));
  if (g_ringFrames != MAX_RING_FRAMES || g_ringCh != ch) {
    if (g_hookRegistered) return;
    g_ringFrames = MAX_RING_FRAMES;
    g_ringCh = ch;
    g_ringBuf.assign((size_t)MAX_RING_FRAMES * ch, 0.0f);
    g_writeFrame.store(0, std::memory_order_relaxed);
  }
}

static void drainRingIntoAccum(uint64_t upToFrame) {
  if (g_ringFrames <= 0 || g_ringCh <= 0) return;
  if (upToFrame <= g_playAccumReadFrame) return;

  uint64_t avail = upToFrame - g_playAccumReadFrame;
  if (avail > (uint64_t)g_ringFrames) {
    g_playAccumReadFrame = upToFrame - (uint64_t)g_ringFrames;
    avail = (uint64_t)g_ringFrames;
  }

  double sr = g_ringSrate.load(std::memory_order_relaxed);
  size_t maxAccumFrames = (size_t)(MAX_ACCUM_SECONDS * std::max(8000.0, sr));
  size_t curFrames = g_playAccumBuf.size() / (size_t)g_ringCh;

  size_t oldSize = g_playAccumBuf.size();
  g_playAccumBuf.resize(oldSize + (size_t)avail * (size_t)g_ringCh);
  for (uint64_t i = 0; i < avail; ++i) {
    size_t rIdx = (size_t)((g_playAccumReadFrame + i) % (uint64_t)g_ringFrames) * (size_t)g_ringCh;
    size_t dst = oldSize + (size_t)i * (size_t)g_ringCh;
    memcpy(&g_playAccumBuf[dst], &g_ringBuf[rIdx], (size_t)g_ringCh * sizeof(float));
  }
  g_playAccumReadFrame = upToFrame;

  curFrames += (size_t)avail;
  if (curFrames > maxAccumFrames) {
    size_t dropFrames = curFrames - maxAccumFrames;
    size_t dropElems = dropFrames * (size_t)g_ringCh;
    g_playAccumBuf.erase(g_playAccumBuf.begin(), g_playAccumBuf.begin() + dropElems);
  }
}

static void OnAudioBuffer(bool isPost, int len, double srate, audio_hook_register_t* reg) {
  g_audioCalls.fetch_add(1, std::memory_order_relaxed);
  if (isPost || !g_enabled || !reg || !reg->GetBuffer || len <= 0) return;
  if (g_ringFrames <= 0 || g_ringCh <= 0) return;

  // Freeze ring buffer on the exact audio block when recording starts
  if ((GetPlayState() & 4) != 0) return;

  if (srate >= 8000.0) g_ringSrate.store(srate, std::memory_order_relaxed);
  int rawNch = reg->input_nch;
  if (rawNch <= 0) rawNch = g_numAudioInputs.load(std::memory_order_relaxed);
  int nch = std::min(rawNch, g_ringCh);
  if (nch <= 0) return;

  ReaSample* chPtrs[MAX_HW_CH];
  for (int ch = 0; ch < nch; ++ch) {
    chPtrs[ch] = reg->GetBuffer(false, ch);
  }

  uint64_t w = g_writeFrame.load(std::memory_order_relaxed);
  const int stride = g_ringCh;
  for (int i = 0; i < len; ++i) {
    size_t idx = (size_t)((w + (uint64_t)i) % (uint64_t)g_ringFrames) * stride;
    for (int ch = 0; ch < nch; ++ch) {
      g_ringBuf[idx + ch] = chPtrs[ch] ? (float)chPtrs[ch][i] : 0.0f;
    }
  }
  g_writeFrame.store(w + (uint64_t)len, std::memory_order_release);
}

static bool hasEnabledTapJSFX(MediaTrack* tr) {
  if (!tr) return false;
  int recCnt = TrackFX_GetRecCount(tr);
  for (int i = 0; i < recCnt; ++i) {
    int idx = 0x1000000 + i;
    char name[256] = {};
    if (TrackFX_GetFXName(tr, idx, name, sizeof(name))) {
      if (strstr(name, "QuickPunch_InputFX_Tap") != nullptr) {
        if (TrackFX_GetEnabled(tr, idx) && !TrackFX_GetOffline(tr, idx)) {
          return true;
        }
      }
    }
  }
  return false;
}

static std::string makePreFilePath(const std::string& origPath) {
  size_t slash = origPath.find_last_of("/\\");
  size_t dot = origPath.find_last_of('.');
  if (dot == std::string::npos || (slash != std::string::npos && dot < slash)) {
    return origPath + "-pre.wav";
  }
  return origPath.substr(0, dot) + "-pre" + origPath.substr(dot);
}

static bool endsWithCaseInsensitive(const std::string& s, const char* suffix) {
  size_t sl = s.size();
  size_t xl = strlen(suffix);
  if (sl < xl) return false;
#ifdef _WIN32
  return _stricmp(s.c_str() + sl - xl, suffix) == 0;
#else
  return strcasecmp(s.c_str() + sl - xl, suffix) == 0;
#endif
}

static PCM_sink* createSinkForPath(ReaProject* proj, const std::string& outPath, int nch, int srate) {
  if (endsWithCaseInsensitive(outPath, ".flac")) {
    unsigned char flacCfg[12] = {
      'c', 'a', 'l', 'f',
      0x18, 0x00, 0x00, 0x00,
      0x05, 0x00, 0x00, 0x00
    };
    PCM_sink* s = PCM_Sink_CreateEx(proj, outPath.c_str(), (const char*)flacCfg, sizeof(flacCfg), nch, srate, true);
    if (s) return s;
  }
  unsigned char wavCfg[8] = {
    'e', 'v', 'a', 'w',
    0x18, 0x00, 0x00, 0x00
  };
  return PCM_Sink_CreateEx(proj, outPath.c_str(), (const char*)wavCfg, sizeof(wavCfg), nch, srate, true);
}

static bool processNewTake(ReaProject* proj, const TrackSnap& ts, MediaItem* item,
                           MediaItem_Take* take, bool* undoOpen) {
  if (!item || !take) return false;
  PCM_source* origSrc = (PCM_source*)GetSetMediaItemTakeInfo(take, "P_SOURCE", nullptr);
  if (!origSrc) return false;

  char typeBuf[64] = {};
  GetMediaSourceType(origSrc, typeBuf, sizeof(typeBuf));
  bool isWave = (strcmp(typeBuf, "WAVE") == 0);
  bool isFlac = (strcmp(typeBuf, "FLAC") == 0);
  if (!isWave && !isFlac) return false;

  char pathBuf[4096] = {};
  GetMediaSourceFileName(origSrc, pathBuf, sizeof(pathBuf));
  if (!pathBuf[0]) return false;

  std::string origPath(pathBuf);
  if (origPath.find("-pre.") != std::string::npos) return false;

  int nch = origSrc->GetNumChannels();
  double srate = origSrc->GetSampleRate();
  if (nch <= 0 || srate < 8000.0) return false;

  double preSec = g_snap.maxPreSeconds;
  double itemPos = GetMediaItemInfo_Value(item, "D_POSITION");
  // The saved pre-roll belongs only to the initial punch position. Never attach
  // it to a new segment created after a seek: those samples are from elsewhere
  // on the timeline and cannot be re-captured retroactively during recording.
  if (g_snap.seekDuringRecord && g_snap.recordStartPos >= 0.0 &&
      std::abs(itemPos - g_snap.recordStartPos) > kSeekThresholdSeconds) {
    return false;
  }
  if (g_snap.playStartPos >= 0.0 && itemPos >= g_snap.playStartPos) {
    double maxTimelinePre = itemPos - g_snap.playStartPos;
    if (preSec > maxTimelinePre) preSec = maxTimelinePre;
  }
  if (preSec < 0.05) return false;

  int preFrames = (int)std::round(preSec * srate);
  if (preFrames <= 0) return false;

  std::vector<double> preInterleaved((size_t)preFrames * nch, 0.0);

  if (ts.useTap && g_gmem_attach && g_gmem_read && ts.tapBufFrames > 0) {
    const char* prev = g_gmem_attach(GMEM_TAP_NAME);
    int tapFrames = std::min(preFrames, ts.tapBufFrames);
    int tapNch = std::max(1, std::min(2, ts.tapNch));
    uint64_t endIdx = ts.tapWriteFrame;
    uint64_t startIdx = (endIdx >= (uint64_t)tapFrames) ? (endIdx - (uint64_t)tapFrames) : 0;
    int pad = preFrames - (int)(endIdx - startIdx);
    for (int i = 0; i < (int)(endIdx - startIdx); ++i) {
      uint64_t pos = (startIdx + (uint64_t)i) % (uint64_t)ts.tapBufFrames;
      int gOff = 16 + (int)pos * tapNch;
      for (int c = 0; c < nch; ++c) {
        int sc = std::min(c, tapNch - 1);
        preInterleaved[(size_t)(pad + i) * nch + c] = g_gmem_read(gOff + sc);
      }
    }
    if (prev && prev[0]) g_gmem_attach(prev);
  } else if (g_snap.accumCh > 0 && !g_snap.accumCopy.empty()) {
    int hwStartCh = (ts.recInput >= 1024) ? (ts.recInput - 1024) : std::max(0, ts.recInput);
    bool isStereo = (ts.recInput >= 1024);

    size_t availFrames = g_snap.accumCopy.size() / (size_t)g_snap.accumCh;
    int copyFrames = (int)std::min<size_t>((size_t)preFrames, availFrames);
    int pad = preFrames - copyFrames;
    size_t startF = availFrames - (size_t)copyFrames;

    for (int i = 0; i < copyFrames; ++i) {
      size_t rIdx = (startF + (size_t)i) * (size_t)g_snap.accumCh;
      for (int c = 0; c < nch; ++c) {
        int ch = hwStartCh + (isStereo ? c : 0);
        double v = (ch >= 0 && ch < g_snap.accumCh) ? g_snap.accumCopy[rIdx + ch] : 0.0;
        preInterleaved[(size_t)(pad + i) * nch + c] = v;
      }
    }
  } else if (g_ringFrames > 0 && g_ringCh > 0) {
    int hwStartCh = (ts.recInput >= 1024) ? (ts.recInput - 1024) : std::max(0, ts.recInput);
    bool isStereo = (ts.recInput >= 1024);

    int avail = (int)std::min<uint64_t>(g_snap.hwWriteFrame, (uint64_t)g_ringFrames);
    int copyFrames = std::min(preFrames, avail);
    int pad = preFrames - copyFrames;
    uint64_t startF = g_snap.hwWriteFrame - (uint64_t)copyFrames;

    for (int i = 0; i < copyFrames; ++i) {
      size_t rIdx = (size_t)((startF + (uint64_t)i) % (uint64_t)g_ringFrames) * g_ringCh;
      for (int c = 0; c < nch; ++c) {
        int ch = hwStartCh + (isStereo ? c : 0);
        double v = (ch >= 0 && ch < g_ringCh) ? g_ringBuf[rIdx + ch] : 0.0;
        preInterleaved[(size_t)(pad + i) * nch + c] = v;
      }
    }
  }

  // 1. Align seam via mean-subtracted Pearson cross-correlation
  const int CHUNK = 32768;
  double origLenSec = origSrc->GetLength();
  int64_t totalOrigFrames = (int64_t)std::llround(origLenSec * srate);

  int effectivePreFrames = preFrames;
  bool matchedSeam = false;
  const int WIN = 512;
  const int SEARCH = 4096;
  if (preFrames > SEARCH + WIN + 64 && totalOrigFrames >= WIN) {
    std::vector<ReaSample> headBuf((size_t)WIN * nch);
    PCM_source_transfer_t headXfer = {};
    headXfer.time_s = 0.0;
    headXfer.samplerate = srate;
    headXfer.nch = nch;
    headXfer.length = WIN;
    headXfer.samples = headBuf.data();
    origSrc->GetSamples(&headXfer);

    if (headXfer.samples_out == WIN) {
      double meanOrig = 0.0;
      for (int i = 0; i < WIN; ++i) meanOrig += (double)headBuf[(size_t)i * nch];
      meanOrig /= WIN;
      double varOrig = 0.0;
      for (int i = 0; i < WIN; ++i) {
        double d = (double)headBuf[(size_t)i * nch] - meanOrig;
        varOrig += d * d;
      }
      if (varOrig > 1e-5) {
        int bestK = -1;
        double bestCorr = 0.85;
        int maxK = std::min(SEARCH, preFrames - WIN - 64);
        auto evalK = [&](int k) -> double {
          int base = preFrames - k;
          double meanPre = 0.0;
          for (int i = 0; i < WIN; ++i) meanPre += preInterleaved[(size_t)(base + i) * nch];
          meanPre /= WIN;
          double dot = 0.0, varPre = 0.0;
          for (int i = 0; i < WIN; ++i) {
            double p = preInterleaved[(size_t)(base + i) * nch] - meanPre;
            double o = (double)headBuf[(size_t)i * nch] - meanOrig;
            dot += p * o;
            varPre += p * p;
          }
          double denom = std::sqrt(varPre * varOrig);
          return (denom > 1e-9) ? (dot / denom) : 0.0;
        };

        int coarseBestK = -1;
        double coarseBest = 0.5;
        for (int k = WIN; k <= maxK; k += 4) {
          double c = evalK(k);
          if (c > coarseBest) {
            coarseBest = c;
            coarseBestK = k;
          }
        }
        if (coarseBestK >= 0) {
          int lo = std::max(WIN, coarseBestK - 6);
          int hi = std::min(maxK, coarseBestK + 6);
          for (int k = lo; k <= hi; ++k) {
            double c = evalK(k);
            if (c > bestCorr) {
              bestCorr = c;
              bestK = k;
            }
          }
        }
        if (bestK > 0) {
          effectivePreFrames = preFrames - bestK;
          matchedSeam = true;
        }
      }
    }
  }

  const int fadeLen = 64;
  double actualPreSec = (double)effectivePreFrames / srate;

  std::string outPath = makePreFilePath(origPath);
  PCM_sink* sink = createSinkForPath(proj, outPath, nch, (int)std::round(srate));
  if (!sink) return false;

  // 2. Write aligned pre-record buffer
  std::vector<std::vector<ReaSample>> planarBufs(nch, std::vector<ReaSample>(CHUNK));
  std::vector<ReaSample*> planarPtrs(nch);
  for (int c = 0; c < nch; ++c) planarPtrs[c] = planarBufs[c].data();

  for (int off = 0; off < effectivePreFrames; off += CHUNK) {
    int cnt = std::min(CHUNK, effectivePreFrames - off);
    for (int c = 0; c < nch; ++c) {
      for (int i = 0; i < cnt; ++i) {
        double s = preInterleaved[(size_t)(off + i) * nch + c];
        if (!matchedSeam && (off + i) >= effectivePreFrames - fadeLen) {
          int fi = (off + i) - (effectivePreFrames - fadeLen);
          s *= 1.0 - (double)(fi + 1) / (double)(fadeLen + 1);
        }
        planarBufs[c][i] = (ReaSample)s;
      }
    }
    sink->WriteDoubles(planarPtrs.data(), cnt, nch, 0, 1);
  }

  // 3. Copy original recorded audio from origSrc
  std::vector<ReaSample> xferBuf((size_t)CHUNK * nch);
  double tSec = 0.0;
  int64_t copied = 0;
  while (copied < totalOrigFrames) {
    int want = (int)std::min<int64_t>(CHUNK, totalOrigFrames - copied);
    PCM_source_transfer_t xfer = {};
    xfer.time_s = tSec;
    xfer.samplerate = srate;
    xfer.nch = nch;
    xfer.length = want;
    xfer.samples = xferBuf.data();
    origSrc->GetSamples(&xfer);
    if (xfer.samples_out <= 0) break;

    for (int c = 0; c < nch; ++c) {
      for (int i = 0; i < xfer.samples_out; ++i) {
        double s = (double)xferBuf[(size_t)i * nch + c];
        int64_t absIdx = copied + i;
        if (absIdx < fadeLen) {
          double g = (double)(absIdx + 1) / (double)(fadeLen + 1);
          if (matchedSeam && (effectivePreFrames + absIdx) < preFrames) {
            double preCont = preInterleaved[(size_t)(effectivePreFrames + absIdx) * nch + c];
            s = preCont * (1.0 - g) + s * g;
          } else if (!matchedSeam) {
            s *= g;
          }
        }
        planarBufs[c][i] = (ReaSample)s;
      }
    }
    sink->WriteDoubles(planarPtrs.data(), xfer.samples_out, nch, 0, 1);
    copied += xfer.samples_out;
    tSec = (double)copied / srate;
  }

  delete sink;

  PCM_source* newSrc = PCM_Source_CreateFromFile(outPath.c_str());
  if (!newSrc) return false;

  double oldStartOffs = GetMediaItemTakeInfo_Value(take, "D_STARTOFFS");
  double playRate = GetMediaItemTakeInfo_Value(take, "D_PLAYRATE");
  if (playRate <= 0.0) playRate = 1.0;

  // Group every changed take from this punch in one undo step, but do not add
  // an empty step when there was no pre-roll or no compatible new take.
  if (undoOpen && !*undoOpen) {
    Undo_BeginBlock();
    *undoOpen = true;
  }
  GetSetMediaItemTakeInfo(take, "P_SOURCE", newSrc);
  SetMediaItemTakeInfo_Value(take, "D_STARTOFFS", oldStartOffs + actualPreSec * playRate);
  PCM_Source_BuildPeaks(newSrc, 0);

  // Full Undo (default): keep the original so REAPER can restore Recorded media.
  // Save disk space: remove it only after the new source is fully written and
  // attached. This intentionally makes Recorded media unrestorable.
  if (!g_keepOriginal) {
    bool stillUsed = false;
    int nTr = CountTracks(proj);
    for (int ti = 0; ti < nTr && !stillUsed; ++ti) {
      MediaTrack* tr = GetTrack(proj, ti);
      int nIt = tr ? CountTrackMediaItems(tr) : 0;
      for (int ii = 0; ii < nIt && !stillUsed; ++ii) {
        MediaItem* it = GetTrackMediaItem(tr, ii);
        int nTk = it ? CountTakes(it) : 0;
        for (int tk = 0; tk < nTk; ++tk) {
          MediaItem_Take* t2 = GetTake(it, tk);
          PCM_source* s2 = t2 ? (PCM_source*)GetSetMediaItemTakeInfo(t2, "P_SOURCE", nullptr) : nullptr;
          if (s2) {
            char p2[4096] = {};
            GetMediaSourceFileName(s2, p2, sizeof(p2));
            if (origPath == p2) {
              stillUsed = true;
              break;
            }
          }
        }
      }
    }
    if (!stillUsed) {
      std::remove(origPath.c_str());
      std::remove((origPath + ".reapeaks").c_str());
      size_t sl = origPath.find_last_of("/\\");
      if (sl != std::string::npos) {
        std::string dir = origPath.substr(0, sl);
        std::string fn = origPath.substr(sl + 1);
#ifdef _WIN32
        std::remove((dir + "\\peaks\\" + fn + ".reapeaks").c_str());
#else
        std::remove((dir + "/peaks/" + fn + ".reapeaks").c_str());
#endif
      }
    }
  }
  return true;
}

static bool isTrackCompatible(MediaTrack* tr) {
  if (!tr) return false;
  int recArm = (int)GetMediaTrackInfo_Value(tr, "I_RECARM");
  int recMode = (int)GetMediaTrackInfo_Value(tr, "I_RECMODE");
  if (recArm <= 0 || recMode == 2) return false;

  int recInput = (int)GetMediaTrackInfo_Value(tr, "I_RECINPUT");
  if (recInput < 0 || recInput >= 4096) return false;
  int hwStartCh = (recInput >= 1024) ? (recInput - 1024) : recInput;
  if (hwStartCh < 0 || hwStartCh >= MAX_HW_CH) return false;
  return true;
}

static bool hasAnyCompatibleArmedTrack(ReaProject* proj) {
  if (!proj) return false;
  int nTracks = CountTracks(proj);
  for (int ti = 0; ti < nTracks; ++ti) {
    if (isTrackCompatible(GetTrack(proj, ti))) return true;
  }
  return false;
}

static void capturePunchSnapshot() {
  loadSettings();
  g_snap = PunchSnapshot();
  g_snap.proj = EnumProjects(-1, nullptr, 0);
  g_snap.hwWriteFrame = g_writeFrame.load(std::memory_order_acquire);
  g_snap.hwSrate = g_ringSrate.load(std::memory_order_relaxed);
  g_snap.playStartPos = g_playStartPos;
  g_snap.recordStartPos = GetPlayPosition2();

  if ((g_prevPlayState & 1) != 0 && g_playStartTime > 0.0) {
    double played = time_precise() - g_playStartTime;
    if (played < 0.0) played = 0.0;
    if (g_unlimitedFromPlay) {
      g_snap.maxPreSeconds = std::min(MAX_ACCUM_SECONDS, played);
    } else {
      g_snap.maxPreSeconds = std::min(g_preSeconds, played);
    }
  } else {
    g_snap.maxPreSeconds = 0.0;
  }
  if (g_snap.maxPreSeconds < 0.05) return;

  // Drain any remaining audio-thread ring frames up to punch-in into g_playAccumBuf
  drainRingIntoAccum(g_snap.hwWriteFrame);
  g_snap.accumCh = g_ringCh;
  g_snap.accumCopy = g_playAccumBuf;

  bool canGmem = (g_gmem_attach != nullptr && g_gmem_read != nullptr);

  int nTracks = CountTracks(g_snap.proj);
  for (int ti = 0; ti < nTracks; ++ti) {
    MediaTrack* tr = GetTrack(g_snap.proj, ti);
    if (!isTrackCompatible(tr)) continue;
    int recMon = (int)GetMediaTrackInfo_Value(tr, "I_RECMON");

    TrackSnap ts;
    ts.track = tr;
    ts.recInput = (int)GetMediaTrackInfo_Value(tr, "I_RECINPUT");
    ts.useTap = (recMon > 0 && canGmem && hasEnabledTapJSFX(tr));
    if (ts.useTap) {
      const char* prev = g_gmem_attach(GMEM_TAP_NAME);
      double sr = g_gmem_read(0);
      int bf = (int)g_gmem_read(1);
      uint64_t wf = (uint64_t)g_gmem_read(2);
      int nc = (int)g_gmem_read(3);
      if (prev && prev[0]) g_gmem_attach(prev);
      ts.tapSrate = sr > 0 ? sr : g_snap.hwSrate;
      ts.tapBufFrames = (bf > 0 && bf <= 2000000) ? bf : 0;
      ts.tapWriteFrame = wf;
      ts.tapNch = (nc > 0 && nc <= 2) ? nc : 2;
      if (ts.tapBufFrames == 0) ts.useTap = false;
    } else {
      ts.tapSrate = g_snap.hwSrate;
      ts.tapBufFrames = 0;
      ts.tapWriteFrame = 0;
      ts.tapNch = 0;
    }

    int nItems = CountTrackMediaItems(tr);
    ts.existingItems.reserve(nItems);
    for (int ii = 0; ii < nItems; ++ii) {
      ts.existingItems.push_back(GetTrackMediaItem(tr, ii));
    }
    g_snap.tracks.push_back(std::move(ts));
  }
}

static void finalizePunch() {
  loadSettings();
  if (!g_snap.proj || g_snap.tracks.empty()) return;

  bool anyChanged = false;
  bool undoOpen = false;
  for (const auto& ts : g_snap.tracks) {
    int nItems = CountTrackMediaItems(ts.track);
    for (int ii = 0; ii < nItems; ++ii) {
      MediaItem* item = GetTrackMediaItem(ts.track, ii);
      if (!item) continue;
      bool wasExisting = std::find(ts.existingItems.begin(), ts.existingItems.end(), item) != ts.existingItems.end();
      if (!wasExisting) {
        int nTakes = CountTakes(item);
        for (int tk = 0; tk < nTakes; ++tk) {
          MediaItem_Take* take = GetTake(item, tk);
          if (processNewTake(g_snap.proj, ts, item, take, &undoOpen)) {
            anyChanged = true;
          }
        }
      }
    }
  }

  if (undoOpen) Undo_EndBlock("QuickPunch Finalize", -1);
  if (anyChanged) {
    UpdateArrange();
    MarkProjectDirty(g_snap.proj);
  }
  g_snap.tracks.clear();
  g_snap.accumCopy.clear();
}

static void CALLBACK TimerProc(HWND, UINT, UINT_PTR, DWORD) {
  double now = time_precise();
  int curPlayState = GetPlayState();

  static double lastCompatCheck = 0.0;
  static bool cachedShouldRun = false;
  if (curPlayState != 0 || g_pendingFinalize || !g_hookRegistered || (now - lastCompatCheck) >= 0.25) {
    lastCompatCheck = now;
    ReaProject* curProj = EnumProjects(-1, nullptr, 0);
    cachedShouldRun = g_enabled && hasAnyCompatibleArmedTrack(curProj);
  }

  if (!cachedShouldRun) {
    if (g_hookRegistered) {
      Audio_RegHardwareHook(false, &g_audioHook);
      g_hookRegistered = false;
      g_audioCalls.store(0, std::memory_order_relaxed);
      g_writeFrame.store(0, std::memory_order_relaxed);
    }
    g_playAccumBuf.clear();
    g_prevPlayState = curPlayState;
    g_pendingFinalize = false;
    g_lastRecPlayPos = -1.0;
    return;
  }

  int hwIn = GetNumAudioInputs();
  g_numAudioInputs.store(hwIn, std::memory_order_relaxed);
  if (g_ringFrames <= 0) ensureRingCapacity(hwIn);

  static double lastHookCheck = 0.0;
  if (!g_hookRegistered || (g_audioCalls.load(std::memory_order_relaxed) == 0 && (now - lastHookCheck) > 2.0)) {
    lastHookCheck = now;
    if (g_hookRegistered) Audio_RegHardwareHook(false, &g_audioHook);
    memset(&g_audioHook, 0, sizeof(g_audioHook));
    g_audioHook.OnAudioBuffer = OnAudioBuffer;
    g_hookRegistered = (Audio_RegHardwareHook(true, &g_audioHook) != 0);
  }

  bool wasPlaying = (g_prevPlayState & 1) != 0;
  bool isPlaying = (curPlayState & 1) != 0;
  bool wasRec = (g_prevPlayState & 4) != 0;
  bool isRec = (curPlayState & 4) != 0;

  // Detect mid-recording seek (ruler click during recording)
  // When recording and playing, check if play position has jumped significantly
  if (isRec && isPlaying) {
    double curPlayPos = GetPlayPosition2();
    if (curPlayPos >= 0.0 && g_lastRecPlayPos >= 0.0) {
      double jump = std::abs(curPlayPos - g_lastRecPlayPos);
      // The 250ms threshold is well above normal 30ms timer progression.
      if (jump > kSeekThresholdSeconds) {
        // Re-anchor future pre-roll after punch-out. The current snapshot stays
        // tied to recordStartPos; only items at that initial position may use it.
        g_playStartPos = curPlayPos;
        g_playStartTime = now;
        g_snap.seekDuringRecord = true;
        g_playAccumReadFrame = g_writeFrame.load(std::memory_order_acquire);
        g_playAccumBuf.clear();
        // g_lastRecPlayPos will be updated below
      }
    }
    g_lastRecPlayPos = curPlayPos;
  } else {
    // Not recording: reset the tracking
    g_lastRecPlayPos = -1.0;
  }

  if (!wasPlaying && isPlaying && !isRec) {
    g_playStartTime = now;
    double curPos = GetCursorPosition();
    double playPos = GetPlayPosition2();
    g_playStartPos = (curPos >= 0.0 && playPos >= 0.0 && std::abs(playPos - curPos) < 0.25) ? curPos : playPos;
    g_playAccumReadFrame = g_writeFrame.load(std::memory_order_acquire);
    g_playAccumBuf.clear();
    g_lastRecPlayPos = g_playStartPos;
  } else if (wasRec && !isRec && isPlaying) {
    // Punch-out while Play continues: start a fresh pre-roll window for any next punch-in
    g_playStartTime = now;
    g_playStartPos = GetPlayPosition2();
    g_playAccumReadFrame = g_writeFrame.load(std::memory_order_acquire);
    g_playAccumBuf.clear();
    g_lastRecPlayPos = g_playStartPos;
  } else if (isPlaying && !isRec) {
    drainRingIntoAccum(g_writeFrame.load(std::memory_order_acquire));
  } else if (!isPlaying && !isRec && !g_pendingFinalize && !g_playAccumBuf.empty()) {
    g_playAccumBuf.clear();
    g_playStartPos = -1.0;
    g_lastRecPlayPos = -1.0;
  }

  if (!wasRec && isRec) {
    g_pendingFinalize = false;
    capturePunchSnapshot();
  } else if (wasRec && !isRec) {
    g_pendingFinalize = true;
    g_stopDetectTime = now;
  }

  if (g_pendingFinalize && (now - g_stopDetectTime) >= 0.15) {
    g_pendingFinalize = false;
    finalizePunch();
  }

  g_prevPlayState = curPlayState;
}

static void showLegacySettings() {
  char buf[64] = {};
  snprintf(buf, sizeof(buf), "%.2f", g_unlimitedFromPlay ? 0.0 : g_preSeconds);
  if (!GetUserInputs("REAPER QuickPunch Settings", 1,
                     "Max pre-record sec (0 = Unlimited from Play):", buf, sizeof(buf))) return;
  double v = atof(buf);
  if (v <= 0.0) {
    g_unlimitedFromPlay = true;
    SetExtState(EXT_SEC, EXT_KEY_UNLIMITED, "1", true);
  } else {
    if (v < 0.1) v = 0.1;
    if (v > 300.0) v = 300.0;
    g_preSeconds = v;
    g_unlimitedFromPlay = false;
    char out[64] = {};
    snprintf(out, sizeof(out), "%.2f", g_preSeconds);
    SetExtState(EXT_SEC, EXT_KEY_LEN, out, true);
    SetExtState(EXT_SEC, EXT_KEY_UNLIMITED, "0", true);
  }
  RefreshToolbar2(0, g_cmdUnlimited);
}

static void openSettingsWindow() {
  if (GetResourcePath && AddRemoveReaScript && Main_OnCommand) {
    const char* resource = GetResourcePath();
    if (resource && resource[0]) {
      char scriptPath[4096] = {};
#ifdef _WIN32
      snprintf(scriptPath, sizeof(scriptPath),
          "%s\\Scripts\\QuickPunch\\QuickPunch Settings.lua", resource);
#else
      snprintf(scriptPath, sizeof(scriptPath),
          "%s/Scripts/QuickPunch/QuickPunch Settings.lua", resource);
#endif
      int cmd = AddRemoveReaScript(true, 0, scriptPath, true);
      if (cmd > 0) {
        Main_OnCommand(cmd, 0);
        return;
      }
    }
  }
  // Keep length settings usable if the companion script is not installed.
  showLegacySettings();
}

static bool OnCommand(int command, int flag) {
  if (command == g_cmdToggle) {
    g_enabled = !g_enabled;
    SetExtState(EXT_SEC, EXT_KEY_ENABLED, g_enabled ? "1" : "0", true);
    RefreshToolbar2(0, g_cmdToggle);
    return true;
  }
  if (command == g_cmdUnlimited) {
    g_unlimitedFromPlay = !g_unlimitedFromPlay;
    SetExtState(EXT_SEC, EXT_KEY_UNLIMITED, g_unlimitedFromPlay ? "1" : "0", true);
    RefreshToolbar2(0, g_cmdUnlimited);
    return true;
  }
  if (command == g_cmdSetLen) {
    openSettingsWindow();
    return true;
  }
  return false;
}

static bool OnCommand2(KbdSectionInfo* sec, int command, int val, int valhw, int relmode, HWND hwnd) {
  (void)val; (void)valhw; (void)relmode; (void)hwnd;
  if (sec && sec->uniqueID != 0) return false;
  return OnCommand(command, 0);
}

static int ToggleStateCallback(int command) {
  if (command == g_cmdToggle) return g_enabled ? 1 : 0;
  if (command == g_cmdUnlimited) return g_unlimitedFromPlay ? 1 : 0;
  return -1;
}

static void insertMenuItemHelper(HMENU menu, int pos, const char* text, int cmdId) {
  MENUITEMINFO mii = {sizeof(MENUITEMINFO)};
  mii.fMask = MIIM_TYPE | MIIM_ID;
  mii.fType = MFT_STRING;
  mii.wID = (UINT)cmdId;
  mii.dwTypeData = (char*)text;
  InsertMenuItem(menu, pos, TRUE, &mii);
}

static void MenuHook(const char* menustr, HMENU menu, int flag) {
  if (!menu || !menustr) return;
  bool isTarget = (strcmp(menustr, "Main options") == 0 ||
                   strcmp(menustr, "Options") == 0 ||
                   strcmp(menustr, "Main extensions") == 0);
  if (!isTarget) return;

  loadSettings();
  if (flag == 0) {
    int cnt = GetMenuItemCount(menu);
    MENUITEMINFO sep = {sizeof(MENUITEMINFO)};
    sep.fMask = MIIM_TYPE;
    sep.fType = MFT_SEPARATOR;
    InsertMenuItem(menu, cnt++, TRUE, &sep);

    HMENU sub = CreatePopupMenu();
    insertMenuItemHelper(sub, 0, "Enable QuickPunch", g_cmdToggle);
    insertMenuItemHelper(sub, 1, "Unlimited (from Play start)", g_cmdUnlimited);
    insertMenuItemHelper(sub, 2, "Settings...", g_cmdSetLen);

    MENUITEMINFO subMii = {sizeof(MENUITEMINFO)};
    subMii.fMask = MIIM_TYPE | MIIM_SUBMENU;
    subMii.fType = MFT_STRING;
    subMii.hSubMenu = sub;
    subMii.dwTypeData = (char*)"REAPER QuickPunch";
    InsertMenuItem(menu, cnt++, TRUE, &subMii);
  } else if (flag == 1) {
    CheckMenuItem(menu, g_cmdToggle, MF_BYCOMMAND | (g_enabled ? MF_CHECKED : MF_UNCHECKED));
    CheckMenuItem(menu, g_cmdUnlimited, MF_BYCOMMAND | (g_unlimitedFromPlay ? MF_CHECKED : MF_UNCHECKED));
  }
}

extern "C" REAPER_PLUGIN_DLL_EXPORT int ReaperPluginEntry(
    REAPER_PLUGIN_HINSTANCE hInstance, reaper_plugin_info_t* rec) {
  if (!rec) {
    if (g_mainHwnd) KillTimer(g_mainHwnd, 9042);
    if (g_hookRegistered && Audio_RegHardwareHook) {
      Audio_RegHardwareHook(false, &g_audioHook);
      g_hookRegistered = false;
    }
    return 0;
  }

  if (rec->caller_version != REAPER_PLUGIN_VERSION || !rec->GetFunc) return 0;
  g_rec = rec;
  if (REAPERAPI_LoadAPI(rec->GetFunc) > 0) return 0;

  g_mainHwnd = rec->hwnd_main;
  g_gmem_attach = (gmem_attach_fn)rec->GetFunc("gmem_attach");
  g_gmem_read = (gmem_read_fn)rec->GetFunc("gmem_read");

  loadSettings();
  ensureRingCapacity(std::max(2, GetNumAudioInputs()));

  static custom_action_register_t actToggle = {0, "QUICKPUNCH_TOGGLE", "REAPER QuickPunch: Toggle", nullptr};
  static custom_action_register_t actUnlimited = {0, "QUICKPUNCH_UNLIMITED", "REAPER QuickPunch: Unlimited (from Play start)", nullptr};
  static custom_action_register_t actSetLen = {0, "QUICKPUNCH_SETLEN", "REAPER QuickPunch: Settings...", nullptr};
  g_cmdToggle = rec->Register("custom_action", &actToggle);
  g_cmdUnlimited = rec->Register("custom_action", &actUnlimited);
  g_cmdSetLen = rec->Register("custom_action", &actSetLen);

  rec->Register("hookcommand2", (void*)OnCommand2);
  rec->Register("hookcommand", (void*)OnCommand);
  rec->Register("toggleaction", (void*)ToggleStateCallback);
  rec->Register("hookcustommenu", (void*)MenuHook);
  AddExtensionsMainMenu();

  SetTimer(g_mainHwnd, 9042, 30, TimerProc);
  return 1;
}