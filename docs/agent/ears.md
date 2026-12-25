# Ears (dictation), full detail

Moved verbatim from `AGENTS.md`; the rules it summarises stay in `AGENTS.md`.

Push-to-talk dictation lives entirely in the app, off the ANE via
[FluidAudio](https://github.com/FluidInference/FluidAudio) — `server.py` is not
involved. `Dictation.swift` owns the mic + models; `DictationController.swift`
owns the hotkey, the floating HUD, and paste-at-cursor.

Two-model design (mirrors FluidVoice), an agent must keep these straight:

- **Streaming model** (Parakeet EOU Flash English / Nemotron multilingual) drives
  the *instant* live transcript — low latency, but lossy (cuts/misses words).
- **Accurate batch model** (Parakeet TDT v2 English / v3 multilingual) produces
  the inserted text, and also powers a **rolling preview**: `refineLoop`
  re-transcribes what was said since the settled head (`headAfter`) ~1/sec while you talk (and at once when you
  pause), published as `Dictation.refined`. Sequential passes self-throttle (no pile-up); past the
  20-minute recorder cap it falls back to the live partial. The concat runs off the
  main actor (`Task.detached`, result wrapped in `SendableBufferBox`); only a
  cheap `frameCount` is read on main.
- **HUD display** = `TranscriptStitch.merge(refined:partial:)`: accurate head +
  live streaming tail, anchored on refined's last two words so the two models'
  differing tokenization doesn't dup/drop at the seam. Pure + unit-tested in
  `--selftest`.
- **Stop always decodes the ending.** Quiet final words can resemble noise;
  never use loudness to declare the transcript complete. The overlapping final
  segment and fallbacks are in `docs/ARCHITECTURE.md`; `--dictstop` checks them.
- **Two passes never share `finalASR`** (`AsrManager`, not thread-safe). The
  final pass cancels and awaits `refineTask` before using the batch manager.
- **The HUD owns its own drag, size and place.** Don't go back to
  `isMovableByWindowBackground`, don't re-enable the hosting view's
  `sizingOptions`, and send every placement through `HUDPlacement.onScreen`: a
  remembered spot must never rest off screen. Why, with the measurements:
  `docs/ARCHITECTURE.md`, *The HUD window*. `--hudtest` checks it.

Gotchas: `@Published` writes from the streaming callback / refine loop must hop
to the main actor. When Dictation is enabled, the selected model pair downloads
at launch if missing. The menu's Dictate button and the engine picker, Download
model, or Retry in Settings ▸ Models can also request downloads while Dictation
is off. Deleted models download again at the next launch if Dictation is on.
Models are cached in `~/Library/Application Support/FluidAudio/Models`.
Dictation needs Microphone permission.

## Measure before and after any change here

`bash scripts/dictation_measure.sh` plays recorded speech with known text through
the real session and reports word errors, words lost at the start, middle and end,
and stop-to-text delay (`--delay`, in real time; `--busy 4` for a loaded Mac). It
opens no microphone, so mic start-up is not in it: `--cut-start <ms>` shows what a
late mic costs, and the real figure is in `yap.log` (`dictation capture:`). Most of
the errors left on clean speech are spelling variants (gage/gauge, colour/color).

**The model skips whole phrases**, silently, in about one decode in 70, depending only
on where the decode starts: `--sweep` cuts the same speech at ~1,900 places to show it,
since a single run rarely does. `DictationHoles` finds speech with no words against it
and decodes that piece again: 27 skipped phrases became 2, and 2 of 51 repairs made the
text worse (2026-12-24). `yap.log` counts them as `phrases repaired` on each stop.

**Tried and left:** FluidAudio 0.18.8 (from 0.15.4), whose notes promise repaired
gaps, scored no better on words (1.7% against 1.6%), still skipped 14 phrases in the sweep, and took
the binary from 12 to 29 MB (2026-12-24). Measure again before bumping it.
