# Ears (dictation), full detail

Moved verbatim from `AGENTS.md`; the rules it summarises stay in `AGENTS.md`.

Push-to-talk dictation lives entirely in the app, off the ANE via
[FluidAudio](https://github.com/FluidInference/FluidAudio) — `server.py` is not
involved. `Dictation.swift` owns the mic + models; `DictationController.swift`
owns the hotkey, the floating HUD, and paste-at-cursor.

Two-model design (mirrors FluidVoice), an agent must keep these straight:

- **Streaming model** (Parakeet EOU Flash English / Nemotron Unified multilingual) drives
  the *instant* live transcript — low latency, but lossy (cuts/misses words).
- **Accurate batch model** (Parakeet Unified English / TDT v3 multilingual, both behind `BatchEar`) produces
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
- **Two passes never share `finalASR`** (a `BatchEar`, not thread-safe). The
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

**The TDT models skip whole phrases**, silently, in about one decode in 70, depending only
on where the decode starts: `--sweep` cuts the same speech at ~1,900 places to show it,
since a single run rarely does. `DictationHoles` finds speech with no words against it
and decodes that piece again: 27 skipped phrases became 2, and 2 of 51 repairs made the
text worse (2026-12-24). `yap.log` counts them as `phrases repaired` on each stop.
Unified skips 1 in 1,925, so the repair is off for it (`BatchEar.Model.skipsPhrases`):
left on, 199 of its 212 repairs made the text worse.

**Which model** (2026-12-31). Word errors in percent on 500 clips each of FLEURS (read
sentences), LibriSpeech test-other (audiobooks) and AMI (people talking in meetings), and
the median decode on a shared M-series Mac:

| Model | FLEURS | LibriSpeech | AMI | Mean | ms |
|---|---|---|---|---|---|
| Cohere Transcribe 2 Nano | 5.27 | 2.96 | 10.24 | 6.16 | 321 |
| **Parakeet Unified** (English now) | 5.18 | 2.77 | 10.83 | 6.26 | 121 |
| Parakeet Ultra | 5.69 | 3.14 | 11.20 | 6.68 | 90 |
| Parakeet TDT v2 (English before) | 5.56 | 2.93 | 11.87 | 6.79 | 111 |
| Parakeet TDT v3 (multilingual) | 6.18 | 3.35 | 12.73 | 7.42 | 145 |
| Phonon 2.5 | 6.57 | 3.56 | 12.65 | 7.59 | 75 |
| TinyASR, the better of two English models | 8.79 | 9.70 | 23.61 | 14.03 | 130 |

Unified against v2 is -0.53 points (95% -0.89 to -0.16). Nano against Unified is -0.10
(-0.41 to +0.20), so no real difference, at nearly three times the time and 590 MB of memory.
In Yap's own session measure Unified and v2 tie (1.6% on clean speech) and so does the
delay after stop. Unified names words about 0.32 s later than v2, which `BatchEar`
corrects.

**The other languages** (2026-12-31). Word errors in percent on 60 FLEURS clips each of
Spanish, French, German, Italian, Portuguese, Polish, Dutch and Russian, pooled:

| Job | Model | Told nothing | Told the language |
|---|---|---|---|
| Live words | Nemotron Streaming 560 ms (before; English only) | 95.2 | |
| Live words | **Nemotron Unified, 560 ms** (now) | 9.3 | 8.0 |
| Inserted text | **Parakeet TDT v3** (kept) | 5.9 | |
| Inserted text | Nemotron Unified, int8 | 6.2 | 5.7 |
| Inserted text | Nemotron Unified, fp16 | 6.2 | 5.6 |

For the inserted text no row differs from v3 beyond chance, so a list to pick one language
from would not improve it, and the choice stays English or automatic.
`YAP_BATCH_MODEL=v2` runs a probe on the old model.

## Which chip runs it

Share of each encoder's work that macOS plans for the Neural Engine, M5 Max, macOS 27.2
(2026-12-31): Parakeet Unified 99%, TDT v3 99%, Flash 98%. The decoders and joints are small
and run on the CPU. Some older Neural Engines refuse a model and macOS moves it to the CPU
without a word, so Settings ▸ Diagnostics ▸ Check this Mac (`ComputeCheck`) asks for the plan.
