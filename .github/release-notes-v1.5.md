REAPER Tools v1.5 — mid-recording seek (ruler click) compatibility for QuickPunch and LiveWaveScale.

What's fixed:
- QuickPunch: a transport seek during recording no longer attaches stale pre-roll captured at the old timeline position to the moved segment. The original punch segment keeps its own pre-roll.
- QuickPunch: after a seek larger than 0.25 s, the anchor is updated so the next punch-in after punch-out collects fresh pre-roll at the new position.
- LiveWaveScale: a ruler seek starts a new live waveform segment in either direction (forward or backward), instead of only reacting to backward jumps.
- macOS Universal (arm64 + x86_64, ad-hoc signed) and Windows x64 (statically linked MinGW runtime) builds updated.

Notes:
- Mid-recording ruler seeking now starts a new segment instead of reusing old-position buffer audio; drag the left edge of each recorded item to recover its own pre-roll.
- Restart REAPER (or disable and re-enable QuickPunch) after updating so the new extension loads.

ReaPack index: https://github.com/barsmacadams/REAPER-Tools/raw/main/index.xml
