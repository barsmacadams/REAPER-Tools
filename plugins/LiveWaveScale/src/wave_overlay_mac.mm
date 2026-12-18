#import <Cocoa/Cocoa.h>
#include <algorithm>
#include <atomic>
#include <cmath>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <vector>

#include "reaper_plugin_functions.h"
#include "swell/swell.h"
#undef min
#undef max
#include "wave_overlay.h"

namespace {

static constexpr int kMaxCh = 32;
static constexpr int kRingCap = 16384;

struct AudioPeakBlock {
  double dt;
  double stamp;  // transport time when this audio reached the hook
  float minV[kMaxCh];
  float maxV[kMaxCh];
};

static AudioPeakBlock g_peakRing[kRingCap];
static std::atomic<uint64_t> g_ringWrite{0};
static uint64_t g_ringRead = 0;

struct TimelineBin {
  double t0;
  double t1;
  float minV[kMaxCh];
  float maxV[kMaxCh];
};

struct TrackDrawInfo {
  int ch0;
  int chCount;
  double y;
  double h;
  double vol;
};

static std::vector<TimelineBin> g_bins;
static double g_binsBias = 0.0;  // correction the live bins were anchored with
static bool g_wasRec = false;
static double g_recStartPos = 0.0;
static double g_curTimelinePos = 0.0;

// The item REAPER writes for this take is the ground truth for where the audio
// belongs. Items that already existed when the take began are excluded so only
// the new item can be used. Once its start is known the overlay is shifted so
// that start lines up exactly, which also drops pre-roll/monitoring lead.
static std::vector<MediaItem*> g_itemsBeforeRec;
static double g_lastRecPlayPos = NAN;
// The first captured block is stamped by its own duration, so the origin is not
// quantized to the 15 ms timer tick.
static bool g_pendingBackdate = false;
// Measured once per take, after it has stopped and REAPER has settled it. The
// correction is reused for the next take so a recording starts out in place.
static double g_alignBias = 0.0;
static bool g_finalActive = false;
static double g_finalTime = 0.0;
static double g_finalStop = NAN;
static double g_finalRecStart = NAN;
static double g_finalTail = NAN;
static double g_finalBinsBias = 0.0;  // correction the finished bins were built with
static double g_finalShift = 0.0;     // best successful residual for those bins
static bool g_finalShiftOk = false;
static double g_finalBestCorr = -2.0;
static int g_finalTries = 0;
static MediaItem* g_finalItem = nullptr;
static std::vector<TimelineBin> g_finalBins;
static char g_postRecordToken[64] = {};
static bool g_logSessionStarted = false;

// Temporary diagnostics: one small log per take, read after a test recording.
static const char* kLogName = "lws_debug.log";
static void lwsLogV(bool truncate, const char* fmt, va_list ap) {
  const char* home = getenv("HOME");
  if (!home) return;
  char path[512];
  snprintf(path, sizeof(path), "%s/Library/Application Support/REAPER/%s", home, kLogName);
  FILE* f = fopen(path, truncate ? "w" : "a");
  if (!f) return;
  vfprintf(f, fmt, ap);
  fputc('\n', f);
  fclose(f);
}
static void lwsLog(bool truncate, const char* fmt, ...) {
  va_list ap;
  va_start(ap, fmt);
  lwsLogV(truncate, fmt, ap);
  va_end(ap);
}

// Reused UI-side buffers avoid allocations on every redraw.
static std::vector<TrackDrawInfo> g_drawTracks;
static std::vector<CGPoint> g_drawTopPts;
static std::vector<CGPoint> g_drawBotPts;

static double g_lastOverlayDraw = 0.0;
static double g_lastViewStart = NAN;
static double g_lastViewEnd = NAN;
static bool g_audioDirty = false;
static bool g_viewDirty = false;
static bool g_forceOverlayDraw = true;

// Keep the recent recording at full resolution. Much older data is compacted
// once by 8x (never repeatedly), preserving min/max while bounding long-take cost.
static constexpr size_t kFullDetailBins = 16384;
static constexpr size_t kCompactChunk = 8192;
static constexpr size_t kCompactFactor = 8;
static size_t g_coarseBinCount = 0;

static void mergeBinInto(TimelineBin& dst, const TimelineBin& src) {
  dst.t1 = src.t1;
  for (int c = 0; c < kMaxCh; ++c) {
    if (src.minV[c] < dst.minV[c]) dst.minV[c] = src.minV[c];
    if (src.maxV[c] > dst.maxV[c]) dst.maxV[c] = src.maxV[c];
  }
}

static void compactOldBins() {
  WaveOverlay_CompactOldBins(g_bins, g_coarseBinCount,
      kFullDetailBins, kCompactChunk, kCompactFactor, mergeBinInto);
}

// REAPER stores recorded audio shifted by the monitoring round trip: the item
// lines up with what the musician heard through the interface, which is one
// input plus one output buffer later than the samples reaching the hook. The
// plugin therefore has to stamp the captured samples that much further right,
// or the item will sit to the right of the live envelope (the tail-margin is
// trimmed in the draw code, so nothing is painted past the native cursor).
// Input latency is not exposed by this SDK version; the device is symmetric
// around 11 ms, so the output latency is used for both halves.
static double recordLead() {
  if (!GetOutputLatency) return 0.0;
  double v = GetOutputLatency();
  if (!std::isfinite(v) || v <= 0.0) return 0.0;
  return std::min(2.0 * v, 0.06);
}

// Compare the recorded item's own audio with the live envelope and slide the
// recording so the two coincide. The item audio is read through an audio
// accessor, which works while the file is still being written, and the search
// allows for either time base REAPER may use for the accessor (take-relative or
// source-absolute), picking whichever actually correlates.
static void saveAlignState() {
  if (!SetExtState || !GetOutputLatency) return;
  char b[64];
  char l[64];
  snprintf(b, sizeof(b), "%.6f", g_alignBias);
  snprintf(l, sizeof(l), "%.6f", GetOutputLatency());
  SetExtState("LiveWaveScale", "alignBias", b, true);
  SetExtState("LiveWaveScale", "alignLat", l, true);
}

static void loadAlignState() {
  static bool loaded = false;
  if (loaded) return;
  loaded = true;
  if (!GetExtState || !GetOutputLatency) return;
  const char* b = GetExtState("LiveWaveScale", "alignBias");
  const char* l = GetExtState("LiveWaveScale", "alignLat");
  if (!b || !l || !b[0] || !l[0]) return;
  double bias = atof(b);
  double lat = atof(l);
  double out = GetOutputLatency();
  if (!std::isfinite(bias) || !std::isfinite(lat) || !std::isfinite(out)) return;
  // The correction depends on the buffer size, so only trust it for the same
  // device latency it was measured with.
  if (std::abs(lat - out) > 0.002) return;
  if (std::abs(bias) > 0.10) return;
  g_alignBias = bias;
}

// Compare the captured envelope with the item's own audio and report how far
// the capture has to slide on the timeline. A take accessor is read in
// take-relative time, so the item position is the only time base involved and
// playrate/source offsets never enter the math.
static bool measureItemAlignment(MediaItem* item, const std::vector<TimelineBin>& bins,
                                 double playPos, double* outShift,
                                 double* outCorr = nullptr) {
  double pos = 0.0, len = 0.0, rate = 1.0, offs = 0.0, accStart = -1.0, mx = 0.0;
  int sr = 0, nEnv = 0, bestLag = 0;
  double bestCorr = -2.0, meanCorr = 0.0, shift = 0.0;
  const char* why = "ok";
  auto log = [&](bool result) {
    lwsLog(false,
        "align %s pos=%.6f len=%.6f rate=%.3f offs=%.6f acc=%.6f sr=%d mx=%.4f "
        "env=%d corr=%.3f mean=%.3f lag=%d shift=%.6f bias=%.6f",
        why, pos, len, rate, offs, accStart, sr, mx, nEnv, bestCorr, meanCorr,
        bestLag, shift, g_alignBias);
    return result;
  };

  if (!GetActiveTake || !GetMediaItemInfo_Value || !GetMediaItemTakeInfo_Value ||
      !CreateTakeAudioAccessor || !GetAudioAccessorSamples || !DestroyAudioAccessor ||
      bins.size() < 2) {
    why = "noapi";
    return log(false);
  }
  MediaItem_Take* take = GetActiveTake(item);
  if (!take) {
    why = "notake";
    return log(false);
  }
  pos = GetMediaItemInfo_Value(item, "D_POSITION");
  len = GetMediaItemInfo_Value(item, "D_LENGTH");
  rate = GetMediaItemTakeInfo_Value(take, "D_PLAYRATE");
  offs = GetMediaItemTakeInfo_Value(take, "D_STARTOFFS");
  if (!std::isfinite(pos) || !std::isfinite(len) || len < 0.30) {
    why = "short";
    return log(false);
  }
  if (!std::isfinite(rate) || std::abs(rate - 1.0) > 1e-3) {
    why = "rate";
    return log(false);
  }
  (void)offs;

  sr = 48000;
  if (GetMediaItemTake_Source && GetMediaSourceSampleRate) {
    if (PCM_source* src = GetMediaItemTake_Source(take)) {
      int r = GetMediaSourceSampleRate(src);
      if (r >= 8000 && r <= 384000) sr = r;
    }
  }

  int total = (int)std::floor((len + 0.02) * (double)sr);
  if (total < sr / 4) {
    why = "span";
    return log(false);
  }
  std::vector<double> buf((size_t)total, 0.0);
  AudioAccessor* acc = CreateTakeAudioAccessor(take);
  if (!acc) {
    why = "noacc";
    return log(false);
  }
  if (GetAudioAccessorStartTime) accStart = GetAudioAccessorStartTime(acc);
  int got = GetAudioAccessorSamples(acc, sr, 1, 0.0, total, buf.data());
  DestroyAudioAccessor(acc);
  if (got < 0) {
    why = "nosamples";
    return log(false);
  }
  for (size_t i = 0; i < buf.size(); ++i) mx = std::max(mx, std::abs(buf[i]));
  if (mx <= 1e-7) {
    why = "silent";
    return log(false);
  }

  const double envRate = 500.0;  // 2 ms, the same grid REAPER's peaks use
  int per = std::max(1, (int)((double)sr / envRate + 0.5));
  int nPk = total / per;
  std::vector<double> env((size_t)nPk, 0.0);
  for (int k = 0; k < nPk; ++k) {
    double pk = 0.0;
    int s0 = k * per;
    int s1 = std::min(total, (k + 1) * per);
    for (int sp = s0; sp < s1; ++sp) pk = std::max(pk, std::abs(buf[(size_t)sp]));
    env[(size_t)k] = pk;
  }

  std::vector<double> ei;
  std::vector<double> el;
  ei.reserve((size_t)nPk);
  el.reserve((size_t)nPk);
  const double dt = 1.0 / envRate;
  for (int k = 0; k < nPk; ++k) {
    double t = pos + (double)k * dt;
    if (t < bins.front().t0 || t >= bins.back().t1) continue;
    auto itb = std::lower_bound(bins.begin(), bins.end(), t,
        [](const TimelineBin& bin, double v) { return bin.t1 <= v; });
    if (itb == bins.end()) continue;
    double live = 0.0;
    for (int c = 0; c < kMaxCh; ++c) {
      live = std::max(live,
          (double)std::max(std::abs(itb->minV[c]), std::abs(itb->maxV[c])));
    }
    ei.push_back(env[(size_t)k]);
    el.push_back(live);
  }
  while (!ei.empty() && ei.back() <= 1e-7) {
    ei.pop_back();
    el.pop_back();
  }

  const int maxLag = 50;  // 100 ms either way at 500 peaks per second
  size_t n = ei.size();
  nEnv = (int)n;
  if (n < (size_t)(4 * maxLag + 100)) {
    why = "littleaudio";
    return log(false);
  }
  double sI = 0.0, sI2 = 0.0, sL = 0.0, sL2 = 0.0;
  for (size_t i = 0; i < n; ++i) {
    sI += ei[i]; sI2 += ei[i] * ei[i];
    sL += el[i]; sL2 += el[i] * el[i];
  }
  if (sI2 - sI * sI / (double)n <= 1e-12) { why = "silent"; return log(false); }
  if (sL2 - sL * sL / (double)n <= 1e-12) { why = "flat"; return log(false); }

  size_t lo = (size_t)maxLag;
  size_t hi = n - (size_t)maxLag;
  size_t cnt = hi - lo;
  if (cnt < 200) { why = "few"; return log(false); }

  auto corrAt = [&](int lag, size_t a, size_t b) {
    double sa = 0.0, sb = 0.0, saa = 0.0, sbb = 0.0, sab = 0.0;
    for (size_t i = a; i < b; ++i) {
      double x = ei[i];
      double y = el[(size_t)((long long)i + lag)];
      sa += x; sb += y; saa += x * x; sbb += y * y; sab += x * y;
    }
    double c = (double)(b - a);
    double va = saa - sa * sa / c;
    double vb = sbb - sb * sb / c;
    if (va <= 1e-12 || vb <= 1e-12) return 0.0;
    return (sab - sa * sb / c) / std::sqrt(va * vb);
  };

  std::vector<double> corrs((size_t)(2 * maxLag + 1), 0.0);
  bestCorr = -2.0;
  meanCorr = 0.0;
  for (int lag = -maxLag; lag <= maxLag; ++lag) {
    double corr = corrAt(lag, lo, hi);
    corrs[(size_t)(lag + maxLag)] = corr;
    meanCorr += corr;
    if (corr > bestCorr) {
      bestCorr = corr;
      bestLag = lag;
    }
  }
  meanCorr /= (double)(2 * maxLag + 1);
  // A real match is strong and clearly better than the average lag; anything
  // less is a coincidence of speech rhythm and must not move the take.
  if (bestCorr < 0.70 || bestCorr - meanCorr < 0.10) {
    why = "weak";
    return log(false);
  }

  // The take is one constant offset, so measuring the same offset in several
  // independent slices and taking the middle one is far steadier than a single
  // correlation over the whole take, whose peak can be pulled by the ends.
  int medLag = bestLag;
  if (n >= (size_t)(3 * (2 * maxLag + 120))) {
    int lags[3] = {0, 0, 0};
    double cs[3] = {0.0, 0.0, 0.0};
    for (int seg = 0; seg < 3; ++seg) {
      size_t a = (size_t)((long long)seg * (long long)n / 3);
      size_t b = (size_t)((long long)(seg + 1) * (long long)n / 3);
      if (a < (size_t)maxLag) a = (size_t)maxLag;
      if (b > n - (size_t)maxLag) b = n - (size_t)maxLag;
      if (b <= a + 150) continue;
      double bestC = -2.0;
      int bestL = 0;
      for (int lag = -maxLag; lag <= maxLag; ++lag) {
        double c = corrAt(lag, a, b);
        if (c > bestC) { bestC = c; bestL = lag; }
      }
      lags[seg] = bestL;
      cs[seg] = bestC;
    }
    int s0 = lags[0], s1 = lags[1], s2 = lags[2];
    double mn = std::min(s0, std::min(s1, s2));
    double mx = std::max(s0, std::max(s1, s2));
    if (mx - mn <= 8) {  // slices agree within 16 ms
      medLag = s0 + s1 + s2 - std::min(s0, std::min(s1, s2)) -
               std::max(s0, std::max(s1, s2));
    }
    (void)cs;
  }

  // Sub-peak refinement: the parabola through the three best lags gives the
  // offset well below the 2 ms grid, which is where the eye notices a shift.
  double frac = 0.0;
  if (medLag > -maxLag && medLag < maxLag) {
    double cm = corrs[(size_t)(medLag - 1 + maxLag)];
    double c0 = corrs[(size_t)(medLag + maxLag)];
    double cp = corrs[(size_t)(medLag + 1 + maxLag)];
    double den = cm - 2.0 * c0 + cp;
    if (std::abs(den) > 1e-9) {
      double d = 0.5 * (cm - cp) / den;
      if (std::isfinite(d)) frac = std::max(-1.0, std::min(1.0, d));
    }
  }
  bestLag = medLag;
  // A negative lag means the live envelope sits left of the item audio, so the
  // capture has to move right by the same amount.
  shift = -((double)medLag + frac) / envRate;
  if (!std::isfinite(shift) || std::abs(shift) > 0.08) {
    why = "bigshift";
    return log(false);
  }
  if (outShift) *outShift = shift;
  if (outCorr) *outCorr = bestCorr;
  why = "ok";
  return log(true);
}

static void snapshotArmedItems() {
  g_itemsBeforeRec.clear();
  if (!CountTracks || !GetTrack || !CountTrackMediaItems || !GetTrackMediaItem) return;
  int nt = CountTracks(nullptr);
  for (int i = 0; i < nt; ++i) {
    MediaTrack* tr = GetTrack(nullptr, i);
    if (!tr || GetMediaTrackInfo_Value(tr, "I_RECARM") < 0.5) continue;
    int ni = CountTrackMediaItems(tr);
    for (int j = 0; j < ni; ++j) {
      if (MediaItem* it = GetTrackMediaItem(tr, j)) g_itemsBeforeRec.push_back(it);
    }
  }
}

// Locate the item of the take that just ended. While recording its position can
// still be provisional, so it is re-found on every attempt by the one property
// that is stable afterwards: its end sits where the transport stopped.
static MediaItem* findFinishedItem(double recStart, double stopPos, double* outPos,
                                   double* outLen) {
  if (!CountTracks || !GetTrack || !CountTrackMediaItems || !GetTrackMediaItem ||
      !GetMediaItemInfo_Value || !std::isfinite(stopPos)) return nullptr;

  MediaItem* best = nullptr;
  double bestScore = 1e18, bestPos = 0.0, bestLen = 0.0;
  int nt = CountTracks(nullptr);
  for (int pass = 0; pass < 2; ++pass) {
    for (int i = 0; i < nt; ++i) {
      MediaTrack* tr = GetTrack(nullptr, i);
      if (!tr) continue;
      if (pass == 0 && GetMediaTrackInfo_Value &&
          GetMediaTrackInfo_Value(tr, "I_RECARM") < 0.5) continue;
      int ni = CountTrackMediaItems(tr);
      for (int j = 0; j < ni; ++j) {
        MediaItem* it = GetTrackMediaItem(tr, j);
        if (!it) continue;
        double pos = GetMediaItemInfo_Value(it, "D_POSITION");
        double len = GetMediaItemInfo_Value(it, "D_LENGTH");
        if (!std::isfinite(pos) || !std::isfinite(len) || len < 0.10) continue;
        double end = pos + len;
        // The take has to cover the transport stop and overlap the pass.
        if (end < stopPos - 0.60 || pos > stopPos + 0.05) continue;
        if (std::isfinite(recStart) && end < recStart + 0.10) continue;
        double overlap = std::min(end, stopPos) - std::max(pos, recStart);
        if (overlap < 0.10 && std::abs(end - stopPos) > 0.60) continue;
        double score = std::abs(end - stopPos) * 3.0 - std::min(overlap, 2.0);
        if (score < bestScore) {
          bestScore = score;
          best = it;
          bestPos = pos;
          bestLen = len;
        }
      }
    }
    if (best) break;  // an armed track wins; otherwise consider every track
  }
  if (best) {
    if (outPos) *outPos = bestPos;
    if (outLen) *outLen = bestLen;
  }
  return best;
}

// A pointer is only used while the item is still part of the project; that
// keeps a take that was undone between attempts from being touched.
static bool itemInProject(MediaItem* item) {
  if (!item || !CountTracks || !GetTrack || !CountTrackMediaItems || !GetTrackMediaItem)
    return false;
  int nt = CountTracks(nullptr);
  for (int i = 0; i < nt; ++i) {
    MediaTrack* tr = GetTrack(nullptr, i);
    if (!tr) continue;
    int ni = CountTrackMediaItems(tr);
    for (int j = 0; j < ni; ++j) {
      if (GetTrackMediaItem(tr, j) == item) return true;
    }
  }
  return false;
}

// The correction may only be learned from the take as REAPER recorded it. If
// another tool has already trimmed the item (auto strip silence, manual edit)
// the take no longer starts where the pass started, and its audio cannot be
// compared with the captured envelope.
static bool itemMatchesPass(MediaItem* item, double recStart, double liveTail,
                            double* outPos = nullptr, double* outLen = nullptr) {
  if (!item || !GetMediaItemInfo_Value || !std::isfinite(recStart)) return false;
  double pos = GetMediaItemInfo_Value(item, "D_POSITION");
  double len = GetMediaItemInfo_Value(item, "D_LENGTH");
  if (!std::isfinite(pos) || !std::isfinite(len) || len < 0.30) return false;
  if (pos < recStart - 0.03 || pos > recStart + 0.05) return false;
  if (std::isfinite(liveTail)) {
    double end = pos + len;
    if (end < liveTail - 0.30 || end > liveTail + 0.10) return false;
  }
  if (outPos) *outPos = pos;
  if (outLen) *outLen = len;
  return true;
}

static HWND findTrackViewHwnd(HWND parent, int depth = 0) {
  if (!parent || depth > 4) return nullptr;
  for (HWND child = GetWindow(parent, GW_CHILD); child; child = GetWindow(child, GW_HWNDNEXT)) {
    char title[128] = {};
    GetWindowText(child, title, sizeof(title));
    if (strcasecmp(title, "trackview") == 0 || GetWindowLong(child, GWL_ID) == 1000) {
      NSView* v = (__bridge NSView*)child;
      if (v && [v frame].size.width > 100 && [v frame].size.height > 100) {
        return child;
      }
    }
  }
  HWND best = nullptr;
  double bestArea = 0.0;
  for (HWND child = GetWindow(parent, GW_CHILD); child; child = GetWindow(child, GW_HWNDNEXT)) {
    char title[128] = {};
    GetWindowText(child, title, sizeof(title));
    if (title[0] == '\0') {
      NSView* v = (__bridge NSView*)child;
      if (v) {
        NSRect r = [v frame];
        if (r.origin.x > 50 && r.origin.y > 50 && r.size.width > 200 && r.size.height > 200) {
          double area = r.size.width * r.size.height;
          if (area > bestArea) {
            bestArea = area;
            best = child;
          }
        }
      }
    }
  }
  return best;
}

static double getProjectPeakGain() {
  int sz = 0;
  const char* keys[] = {"projpeaksgain", "projpeakgain", "peakgain", "projpeakviewgain", "peakviewgain"};
  if (projectconfig_var_getoffs && projectconfig_var_addr) {
    for (const char* k : keys) {
      int offs = projectconfig_var_getoffs(k, &sz);
      if (offs >= 0) {
        if (void* p = projectconfig_var_addr(nullptr, offs)) {
          if (sz == (int)sizeof(double)) {
            double g = *(double*)p;
            if (g > 0.01 && g < 10000.0) return g;
          } else if (sz == (int)sizeof(float)) {
            double g = (double)*(float*)p;
            if (g > 0.01 && g < 10000.0) return g;
          }
        }
      }
    }
  }
  if (get_config_var) {
    for (const char* k : keys) {
      if (void* p = get_config_var(k, &sz)) {
        if (sz == (int)sizeof(double)) {
          double g = *(double*)p;
          if (g > 0.01 && g < 10000.0) return g;
        } else if (sz == (int)sizeof(float)) {
          double g = (double)*(float*)p;
          if (g > 0.01 && g < 10000.0) return g;
        }
      }
    }
  }
  return 1.0;
}

} // namespace

// Auto Strip Silence waits for this token instead of using a fixed delay.
// ExtState is only a handoff between main-thread timers; no audio-thread I/O.
static void beginPostRecordHandshake(double now) {
  snprintf(g_postRecordToken, sizeof(g_postRecordToken), "%.6f", now);
  if (!SetExtState) return;
  SetExtState("LiveWaveScale", "recordToken", g_postRecordToken, false);
  SetExtState("LiveWaveScale", "recordDone", "", false);
}

static void finishPostRecordHandshake() {
  if (!SetExtState || !g_postRecordToken[0]) return;
  SetExtState("LiveWaveScale", "recordDone", g_postRecordToken, false);
  lwsLog(false, "post-record ready token=%s tries=%d",
      g_postRecordToken, g_finalTries);
}

bool WaveOverlay_IsPostRecordPending() {
  return g_finalActive;
}

@interface LWSWaveOverlayView : NSView
@end

@implementation LWSWaveOverlayView

- (BOOL)isFlipped {
  return YES;
}

- (NSView*)hitTest:(NSPoint)point {
  (void)point;
  return nil;
}

- (void)drawRect:(NSRect)dirtyRect {
  (void)dirtyRect;
  if (g_bins.empty() || !GetSet_ArrangeView2 || !CountTracks || !GetTrack || !GetMediaTrackInfo_Value) {
    return;
  }

  NSRect bounds = [self bounds];
  if (bounds.size.width <= 1.0 || bounds.size.height <= 1.0) return;

  double viewStart = 0.0;
  double viewEnd = 0.0;
  GetSet_ArrangeView2(nullptr, false, 0, 0, &viewStart, &viewEnd);
  double viewSpan = viewEnd - viewStart;
  if (viewSpan <= 1e-6) return;

  double pxPerSec = bounds.size.width / viewSpan;
  double peakGain = getProjectPeakGain();

  auto& tracks = g_drawTracks;
  tracks.clear();
  int nt = CountTracks(nullptr);
  for (int i = 0; i < nt; ++i) {
    MediaTrack* tr = GetTrack(nullptr, i);
    if (!tr) continue;
    if (GetMediaTrackInfo_Value(tr, "I_RECARM") < 0.5) continue;
    double ty = GetMediaTrackInfo_Value(tr, "I_TCPY");
    double th = GetMediaTrackInfo_Value(tr, "I_TCPH");
    if (th <= 6.0 || ty + th < 0.0 || ty > bounds.size.height) continue;

    int recIn = (int)GetMediaTrackInfo_Value(tr, "I_RECINPUT");
    int ch0 = 0;
    int chCount = 1;
    if (recIn >= 0 && recIn < 1024) {
      ch0 = recIn;
      chCount = 1;
    } else if (recIn >= 1024 && recIn < 2048) {
      ch0 = recIn - 1024;
      chCount = 2;
    } else if (recIn >= 4096) {
      continue;
    }
    if (ch0 < 0 || ch0 >= kMaxCh) continue;
    if (ch0 + chCount > kMaxCh) chCount = kMaxCh - ch0;

    double vol = GetMediaTrackInfo_Value(tr, "D_VOL");
    if (vol <= 0.0) vol = 1.0;

    tracks.push_back(TrackDrawInfo{ch0, chCount, ty, th, vol});
  }

  if (tracks.empty()) return;

  double recT0 = g_recStartPos;
  double nativeCursorTime = g_bins.back().t1;
  if (GetPlayPosition) {
    nativeCursorTime = GetPlayPosition();
  }
  if (!std::isfinite(nativeCursorTime)) nativeCursorTime = g_bins.back().t1;

  // Do not paint over REAPER's own cursor. The wave tail is anchored to the
  // record item, so it normally stays behind the cursor on its own.
  double cursorMargin = 2.0 / pxPerSec;
  double recT1 = std::min(g_bins.back().t1, nativeCursorTime - cursorMargin);
  recT1 = std::max(recT0, recT1);
  int xStart = (int)std::floor((recT0 - viewStart) * pxPerSec);
  int xEnd = (int)std::ceil((recT1 - viewStart) * pxPerSec);
  xStart = std::max(0, xStart);
  xEnd = std::min((int)bounds.size.width - 1, xEnd);
  if (xEnd < xStart) return;

  CGFloat scale = std::max<CGFloat>(1.0, [[self window] backingScaleFactor]);
  CGFloat pixelW = 1.0 / scale;
  int firstPixel = (int)std::floor((CGFloat)xStart * scale);
  int endPixel = (int)std::ceil(((CGFloat)xEnd + 1.0) * scale);
  size_t pointCap = (size_t)std::max(0, endPixel - firstPixel);

  // Bins are chronological. Skip the invisible prefix logarithmically instead
  // of scanning the whole recording for every armed track on every redraw.
  double visibleT0 = viewStart + (double)xStart / pxPerSec;
  size_t firstBinIdx = (size_t)(std::lower_bound(g_bins.begin(), g_bins.end(), visibleT0,
      [](const TimelineBin& bin, double t) { return bin.t1 <= t; }) - g_bins.begin());

  CGContextRef ctx = [[NSGraphicsContext currentContext] CGContext];
  CGContextSaveGState(ctx);

  for (const auto& tr : tracks) {
    CGFloat topY = (CGFloat)tr.y + 2.0;
    CGFloat laneH = (CGFloat)tr.h - 4.0;
    if (laneH < 4.0) continue;

    CGContextSaveGState(ctx);
    CGContextClipToRect(ctx, CGRectMake(xStart, topY, (CGFloat)(xEnd - xStart + 1), laneH));

    CGContextSetRGBFillColor(ctx, 0.25, 0.10, 0.22, 0.92);
    CGContextFillRect(ctx, CGRectMake(xStart, topY, (CGFloat)(xEnd - xStart + 1), laneH));

    // Aggregate peaks per physical pixel, then smooth only the loud envelope.
    // The near-zero line is drawn separately without antialiasing below.
    CGContextSetShouldAntialias(ctx, true);
    CGContextSetAllowsAntialiasing(ctx, true);

    CGFloat midY = topY + laneH * 0.5;
    CGFloat halfH = laneH * 0.48;

    double effGain = peakGain * tr.vol;
    auto& topPts = g_drawTopPts;
    auto& botPts = g_drawBotPts;
    topPts.clear();
    botPts.clear();
    if (topPts.capacity() < pointCap) topPts.reserve(pointCap);
    if (botPts.capacity() < pointCap) botPts.reserve(pointCap);

    CGContextSetRGBFillColor(ctx, 0.94, 0.94, 0.94, 0.94);
    auto flushEnvelope = [&]() {
      if (topPts.size() == 1) {
        CGFloat y0 = std::min(topPts[0].y, botPts[0].y);
        CGFloat y1 = std::max(topPts[0].y, botPts[0].y);
        if (y1 > y0) {
          CGContextFillRect(ctx, CGRectMake(topPts[0].x, y0, pixelW, y1 - y0));
        }
      } else if (topPts.size() > 1) {
        CGContextBeginPath(ctx);
        CGContextMoveToPoint(ctx, topPts[0].x, topPts[0].y);
        for (size_t k = 1; k < topPts.size(); ++k) {
          CGContextAddLineToPoint(ctx, topPts[k].x, topPts[k].y);
        }
        for (size_t k = botPts.size(); k-- > 0;) {
          CGContextAddLineToPoint(ctx, botPts[k].x, botPts[k].y);
        }
        CGContextClosePath(ctx);
        CGContextFillPath(ctx);
      }
      topPts.clear();
      botPts.clear();
    };

    size_t binIdx = firstBinIdx;
    for (int xPixel = firstPixel; xPixel < endPixel; ++xPixel) {
      double px = xPixel / scale;
      double tPx0 = viewStart + px / pxPerSec;
      double tPx1 = viewStart + (px + pixelW) / pxPerSec;

      // Only use bins with real overlap; touching a pixel boundary is not enough.
      while (binIdx < g_bins.size() && g_bins[binIdx].t1 <= tPx0) {
        ++binIdx;
      }

      float pkMin = 0.0f;
      float pkMax = 0.0f;
      bool hasSample = false;
      size_t j = binIdx;
      while (j < g_bins.size() && g_bins[j].t0 < tPx1) {
        for (int c = 0; c < tr.chCount; ++c) {
          float mn = g_bins[j].minV[tr.ch0 + c];
          float mx = g_bins[j].maxV[tr.ch0 + c];
          if (!hasSample) {
            pkMin = mn;
            pkMax = mx;
            hasSample = true;
          } else {
            if (mn < pkMin) pkMin = mn;
            if (mx > pkMax) pkMax = mx;
          }
        }
        ++j;
      }

      // Never bridge missing audio with a diagonal line.
      if (!hasSample) {
        flushEnvelope();
        continue;
      }

      double lo = std::max(-1.0, std::min(1.0, (double)pkMin * effGain));
      double hi = std::max(-1.0, std::min(1.0, (double)pkMax * effGain));
      CGFloat yTop = midY - (CGFloat)hi * halfH;
      CGFloat yBot = midY - (CGFloat)lo * halfH;
      if (yBot - yTop < pixelW) {
        yTop = midY;
        yBot = midY;
      }

      CGFloat cx = (CGFloat)xPixel * pixelW;
      topPts.push_back(CGPointMake(cx, yTop));
      botPts.push_back(CGPointMake(cx, yBot));
    }
    flushEnvelope();

    // A solid one-pixel baseline is stable on both Retina and non-Retina displays.
    CGContextSetShouldAntialias(ctx, false);
    CGContextSetAllowsAntialiasing(ctx, false);
    CGFloat baselineY = std::lround(midY * scale) * pixelW;
    CGContextFillRect(ctx, CGRectMake(xStart, baselineY,
        (CGFloat)(xEnd - xStart + 1), pixelW));

    CGContextRestoreGState(ctx);
  }

  CGContextRestoreGState(ctx);
}

@end

static LWSWaveOverlayView* g_overlayView = nil;
static HWND g_attachedTrackView = nullptr;

static void ensureOverlayAttached() {
  if (!GetMainHwnd) return;
  HWND tv = findTrackViewHwnd(GetMainHwnd());
  if (!tv) return;

  NSView* tvView = (__bridge NSView*)tv;
  if (!tvView) return;

  if (g_overlayView && g_attachedTrackView == tv && [g_overlayView superview] == tvView) {
    return;
  }

  if (g_overlayView) {
    [g_overlayView removeFromSuperview];
    g_overlayView = nil;
  }

  NSRect bounds = [tvView bounds];
  g_overlayView = [[LWSWaveOverlayView alloc] initWithFrame:bounds];
  [g_overlayView setAutoresizingMask:(NSViewWidthSizable | NSViewHeightSizable)];
  [g_overlayView setHidden:YES];
  [tvView addSubview:g_overlayView positioned:NSWindowAbove relativeTo:nil];
  g_attachedTrackView = tv;
  g_forceOverlayDraw = true;
  g_audioDirty = true;
}

void WaveOverlay_OnAudioBlockDouble(const double* const* chPtrs, int nch, int len, double srate, int playState) {
  if ((playState & 4) == 0 || !chPtrs || nch <= 0 || len <= 0 || srate < 8000.0) return;

  int useCh = std::min(nch, kMaxCh);
  constexpr int kSubBlock = 128;
  double stampBase = (GetPlayPosition && (playState & 4)) ? GetPlayPosition() : -1.0;
  for (int start = 0; start < len; start += kSubBlock) {
    int n = std::min(kSubBlock, len - start);
    AudioPeakBlock blk{};
    blk.dt = (double)n / srate;
    // Stamp every block with the transport position at which it was captured.
    // Anchoring the first block this way is exact to one audio block, instead
    // of rounding to the 15 ms UI timer and the blocks that happened to be in
    // the ring at that tick (which moved the wave by up to a buffer per pass).
    blk.stamp = (stampBase >= 0.0 && std::isfinite(stampBase))
                    ? stampBase + (double)start / srate
                    : NAN;
    for (int c = 0; c < useCh; ++c) {
      const double* p = chPtrs[c];
      if (!p) continue;
      float mn = (float)p[start];
      float mx = mn;
      for (int i = 1; i < n; ++i) {
        float v = (float)p[start + i];
        if (v < mn) mn = v;
        if (v > mx) mx = v;
      }
      blk.minV[c] = mn;
      blk.maxV[c] = mx;
    }
    uint64_t w = g_ringWrite.load(std::memory_order_relaxed);
    g_peakRing[w % kRingCap] = blk;
    g_ringWrite.store(w + 1, std::memory_order_release);
  }
}

void WaveOverlay_Tick(int playState, double playPos, bool enabled) {
  if (!enabled) {
    if (g_finalActive) {
      g_finalActive = false;
      g_finalItem = nullptr;
      g_finalBins.clear();
      g_finalBins.shrink_to_fit();
      finishPostRecordHandshake();
    }
    g_wasRec = false;
    g_bins.clear();
    g_coarseBinCount = 0;
    g_audioDirty = false;
    g_viewDirty = false;
    g_forceOverlayDraw = true;
    g_lastOverlayDraw = 0.0;
    g_lastViewStart = NAN;
    g_lastViewEnd = NAN;
    if (g_overlayView && ![g_overlayView isHidden]) {
      [g_overlayView setHidden:YES];
      [g_overlayView setNeedsDisplay:YES];
    }
    return;
  }

  bool isRec = (playState & 4) != 0;
  double now = (double)CFAbsoluteTimeGetCurrent();

  if (!g_wasRec && isRec) {
    ensureOverlayAttached();
    g_bins.clear();
    g_coarseBinCount = 0;
    g_ringRead = g_ringWrite.load(std::memory_order_acquire);
    double editPos = GetCursorPosition ? GetCursorPosition() : -1.0;
    g_recStartPos = WaveOverlay_ResolveRecordStart(playPos, editPos);
    beginPostRecordHandshake(now);
    snapshotArmedItems();
    g_lastRecPlayPos = playPos;
    loadAlignState();
    g_binsBias = g_alignBias;
    g_curTimelinePos = g_recStartPos + recordLead() + g_binsBias;
    g_pendingBackdate = true;
    g_audioDirty = true;
    g_viewDirty = true;
    g_forceOverlayDraw = true;
    g_lastOverlayDraw = 0.0;
    g_lastViewStart = NAN;
    g_lastViewEnd = NAN;
    lwsLog(!g_logSessionStarted,
        "start play=%.6f edit=%.6f rec=%.6f outlat=%.6f lead=%.6f bias=%.6f items=%zu",
        playPos, editPos, g_recStartPos,
        GetOutputLatency ? GetOutputLatency() : -1.0, recordLead(), g_alignBias,
        g_itemsBeforeRec.size());
    g_logSessionStarted = true;
    if (g_overlayView) {
      [g_overlayView setHidden:NO];
    }
  } else if (g_wasRec && !isRec) {
    double tail = g_bins.empty() ? NAN : g_bins.back().t1;
    lwsLog(false, "stop play=%.6f rec=%.6f tail=%.6f bins=%zu",
        playPos, g_recStartPos, tail, g_bins.size());
    // Snapshot the capture now: with loop recording the next pass starts and
    // resets the live bins well before REAPER has settled the finished item,
    // and measuring the new pass against the old item is meaningless.
    g_finalBins = g_bins;
    g_finalStop = playPos;
    g_finalRecStart = g_recStartPos;
    g_finalTail = tail;
    g_finalTries = 0;
    g_finalShift = 0.0;
    g_finalShiftOk = false;
    g_finalBestCorr = -2.0;
    g_finalBinsBias = g_binsBias;
    g_finalItem = findFinishedItem(g_finalRecStart, g_finalStop, nullptr, nullptr);
    // QuickPunch settles at +0.15 s. Three short passes keep the correlation
    // check while allowing Auto Strip Silence to run at about +0.30 s.
    g_finalTime = now + 0.20;
    g_finalActive = !g_finalBins.empty();
    if (!g_finalActive) finishPostRecordHandshake();
    g_bins.clear();
    g_coarseBinCount = 0;
    g_audioDirty = false;
    g_viewDirty = false;
    g_forceOverlayDraw = true;
    g_lastOverlayDraw = 0.0;
    g_lastViewStart = NAN;
    g_lastViewEnd = NAN;
    if (g_overlayView) {
      [g_overlayView setHidden:YES];
      [g_overlayView setNeedsDisplay:YES];
    }
  }

  // Measure the take that just ended. Its audio is the ground truth: sliding the
  // capture by the measured offset makes the live envelope land exactly where
  // REAPER later draws the item. The correction is stored and reused, so every
  // following take is already in place from its first blocked frame.
  if (g_finalActive && now >= g_finalTime) {
    ++g_finalTries;
    g_finalTime = now + 0.05;
    double pos = 0.0, len = 0.0;
    bool valid = g_finalItem && itemInProject(g_finalItem) &&
                 itemMatchesPass(g_finalItem, g_finalRecStart, g_finalTail, &pos, &len);
    if (!valid) {
      // The provisional item found at stop may belong to an earlier pass, or a
      // script may have edited it. Search again using the pass boundaries.
      g_finalItem = findFinishedItem(g_finalRecStart, g_finalStop, nullptr, nullptr);
      valid = g_finalItem &&
              itemMatchesPass(g_finalItem, g_finalRecStart, g_finalTail, &pos, &len);
    }
    if (valid) {
      lwsLog(false,
          "final try=%d pos=%.6f len=%.6f end=%.6f liveTail=%.6f delta=%.6f",
          g_finalTries, pos, len, pos + len, g_finalTail, (pos + len) - g_finalTail);
      double shift = 0.0, corr = -2.0;
      if (measureItemAlignment(g_finalItem, g_finalBins, g_finalStop, &shift, &corr)) {
        if (std::abs(shift) <= 0.08 && corr > g_finalBestCorr) {
          g_finalBestCorr = corr;
          g_finalShift = shift;
          g_finalShiftOk = true;
        }
      }
    } else {
      // Never learn a correction from an item that no longer looks like this
      // pass: a trimmed or foreign take would teach the next recording a wrong
      // offset, which is worse than keeping the previous one.
      lwsLog(false, "final skip try=%d stop=%.6f rec=%.6f item=%p",
          g_finalTries, g_finalStop, g_finalRecStart, (void*)g_finalItem);
    }
    if (g_finalTries >= 3) {
      if (g_finalShiftOk) {
        // The bins were anchored with g_finalBinsBias, so the new correction is
        // that value plus the residual, not an accumulation of attempts.
        g_alignBias = std::min(0.10, std::max(-0.10, g_finalBinsBias + g_finalShift));
        saveAlignState();
        lwsLog(false, "bias applied shift=%.6f corr=%.3f bias=%.6f",
            g_finalShift, g_finalBestCorr, g_alignBias);
      }
      g_finalActive = false;
      g_finalItem = nullptr;
      g_finalBins.clear();
      g_finalBins.shrink_to_fit();
      finishPostRecordHandshake();
    }
  }

  if (isRec) {
    // A ruler seek in either direction starts a new visual segment.
    if (WaveOverlay_IsTransportSeek(g_lastRecPlayPos, playPos)) {
      g_bins.clear();
      g_coarseBinCount = 0;
      g_recStartPos = playPos;
      g_binsBias = g_alignBias;
      g_curTimelinePos = playPos + recordLead() + g_binsBias;
      g_pendingBackdate = true;
      g_ringRead = g_ringWrite.load(std::memory_order_acquire);
      g_audioDirty = true;
    }
    g_lastRecPlayPos = playPos;

    uint64_t readBefore = g_ringRead;
    uint64_t w = g_ringWrite.load(std::memory_order_acquire);
    if (w > g_ringRead && (w - g_ringRead) > (uint64_t)kRingCap) {
      g_ringRead = w - kRingCap;
    }
    if (g_pendingBackdate && w > g_ringRead) {
      // Prefer the transport stamp that the audio hook recorded with the first
      // block of this pass. It is exact to one block, while the old fallback
      // (newest block stamped at the tick position) rounded the whole pass to
      // the 15 ms timer and could move it by a buffer. The bias still absorbs
      // the constant difference between hook time and item audio.
      bool anchored = false;
      while (g_ringRead < w) {
        const AudioPeakBlock& fb = g_peakRing[g_ringRead % kRingCap];
        if (!std::isfinite(fb.stamp)) {
          // No stamps (unusual): keep the old ring-based backdating.
          double batch = 0.0;
          for (uint64_t k = g_ringRead; k < w; ++k) batch += g_peakRing[k % kRingCap].dt;
          g_curTimelinePos -= batch;
          anchored = true;
          lwsLog(false, "anchor fallback rec=%.6f batch=%.6f", g_recStartPos, batch);
          break;
        }
        double t = fb.stamp + recordLead() + g_binsBias;
        if (std::abs(t - g_recStartPos) >= 0.75) {
          // Stamped for some other transport position (pre-roll or the pass
          // before a loop jump): never let it into this pass.
          ++g_ringRead;
          continue;
        }
        g_curTimelinePos = t;
        anchored = true;
        lwsLog(false, "anchor stamp=%.6f rec=%.6f lead=%.6f bias=%.6f dt=%.6f",
            fb.stamp, g_recStartPos, recordLead(), g_binsBias, fb.dt);
        break;
      }
      if (anchored) g_pendingBackdate = false;
    }
    while (g_ringRead < w) {
      const AudioPeakBlock& blk = g_peakRing[g_ringRead % kRingCap];
      TimelineBin bin{};
      bin.t0 = g_curTimelinePos;
      bin.t1 = g_curTimelinePos + blk.dt;
      std::memcpy(bin.minV, blk.minV, sizeof(bin.minV));
      std::memcpy(bin.maxV, blk.maxV, sizeof(bin.maxV));
      g_bins.push_back(bin);
      g_curTimelinePos = bin.t1;
      ++g_ringRead;
    }
    if (g_ringRead > readBefore) {
      g_audioDirty = true;
      compactOldBins();
    }

    if (g_overlayView) {
      double viewStart = 0.0;
      double viewEnd = 0.0;
      if (GetSet_ArrangeView2) {
        GetSet_ArrangeView2(nullptr, false, 0, 0, &viewStart, &viewEnd);
        if (!std::isfinite(g_lastViewStart) ||
            std::abs(viewStart - g_lastViewStart) > 1e-9 ||
            std::abs(viewEnd - g_lastViewEnd) > 1e-9) {
          g_viewDirty = true;
        }
        g_lastViewStart = viewStart;
        g_lastViewEnd = viewEnd;
      } else {
        g_viewDirty = true;
      }

      double now = (double)CFAbsoluteTimeGetCurrent();
      bool due = (now - g_lastOverlayDraw) >= (1.0 / 30.0);
      if (g_forceOverlayDraw || ((g_audioDirty || g_viewDirty) && due)) {
        [g_overlayView setNeedsDisplay:YES];
        g_lastOverlayDraw = now;
        g_audioDirty = false;
        g_viewDirty = false;
        g_forceOverlayDraw = false;
      }
    }
  }

  g_wasRec = isRec;
}

void WaveOverlay_Shutdown() {
  g_bins.clear();
  g_drawTracks.clear();
  g_drawTopPts.clear();
  g_drawBotPts.clear();
  g_coarseBinCount = 0;
  g_audioDirty = false;
  g_viewDirty = false;
  g_forceOverlayDraw = true;
  g_lastOverlayDraw = 0.0;
  g_lastViewStart = NAN;
  g_lastViewEnd = NAN;
  if (g_overlayView) {
    [g_overlayView removeFromSuperview];
    g_overlayView = nil;
  }
  g_attachedTrackView = nullptr;
}
