#pragma once

#include <cmath>
#include <cstddef>
#include <vector>

inline double WaveOverlay_ResolveRecordStart(double playPos, double editPos) {
  // A normal record-from-stop starts at the edit cursor (allow for one timer
  // tick of transport movement). If the transport is already further away, the
  // take starts where the transport is: pre-roll, punch-in or record-while-
  // playing. Using the edit cursor there would offset the whole take.
  if (editPos >= 0.0 && playPos >= 0.0 && std::abs(playPos - editPos) <= 0.04) {
    return editPos;
  }
  if (playPos >= 0.0) return playPos;
  return (editPos >= 0.0) ? editPos : 0.0;
}

inline bool WaveOverlay_IsTransportSeek(double previousPos, double currentPos,
    double threshold = 0.25) {
  return std::isfinite(previousPos) && std::isfinite(currentPos) &&
      previousPos >= 0.0 && currentPos >= 0.0 && threshold >= 0.0 &&
      std::abs(currentPos - previousPos) > threshold;
}

template<typename Bin, typename MergeFn>
void WaveOverlay_CompactOldBins(std::vector<Bin>& bins, size_t& coarseCount,
    size_t fullDetailBins, size_t compactChunk, size_t factor, MergeFn merge) {
  if (factor < 2 || bins.size() < coarseCount + fullDetailBins + compactChunk) return;

  const size_t begin = coarseCount;
  const size_t end = bins.size() - fullDetailBins;
  const size_t groups = (end - begin) / factor;
  if (!groups) return;

  size_t read = begin;
  size_t write = begin;
  for (size_t group = 0; group < groups; ++group) {
    Bin merged = bins[read];
    for (size_t k = 1; k < factor; ++k) merge(merged, bins[read + k]);
    read += factor;
    bins[write++] = merged;
  }

  // Move only the unprocessed bins and recent tail; the coarse prefix is stable.
  while (read < end) bins[write++] = bins[read++];
  for (read = end; read < bins.size(); ++read) bins[write++] = bins[read];
  bins.resize(write);
  coarseCount += groups;
}

#if defined(__APPLE__) || defined(_WIN32)
void WaveOverlay_OnAudioBlockDouble(const double* const* chPtrs, int nch, int len, double srate, int playState);
void WaveOverlay_Tick(int playState, double playPos, bool enabled);
bool WaveOverlay_IsPostRecordPending();
void WaveOverlay_Shutdown();
#else
inline void WaveOverlay_OnAudioBlockDouble(const double* const*, int, int, double, int) {}
inline void WaveOverlay_Tick(int, double, bool) {}
inline bool WaveOverlay_IsPostRecordPending() { return false; }
inline void WaveOverlay_Shutdown() {}
#endif
