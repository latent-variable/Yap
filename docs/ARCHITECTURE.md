# Architecture

Voice runs across two local processes: a native SwiftUI menu-bar app talks to a
Python TTS sidecar over loopback HTTP. Ears stay in the app: AVAudioEngine
captures the microphone and FluidAudio runs local streaming and batch ASR. The
sidecar hosts two interchangeable engines (Kokoro default, Pocket TTS opt-in)
behind one int16-PCM contract.

## Modules

| Concern | File |
|---|---|
| App shell / scenes | `app/Sources/Yap/YapApp.swift` |
| macOS Services provider ("Read with Yap") | `YapApp.swift` (`ServiceProvider`) + `Resources/Info.plist` (`NSServices`) |
| Central state + read pipeline | `AppState.swift` |
| Preferences (UserDefaults) | `Prefs.swift` |
| History log (spoken + dictated, JSON-backed) | `History.swift` + `Views/SettingsView.swift` (History tab) |
| Global hotkey (Carbon) | `HotKey.swift` |
| Text capture (AX + clipboard) | `TextCapture.swift` |
| Refused-read notice next to the pointer (shows with sounds muted, never takes focus) | `Notice.swift` |
| Permission to read and paste in other apps: its name per macOS version, and whether this app is allowed (27.3 can limit it to some) | `Permissions.swift` |
| Preprocessing / cleanup | `Preprocess.swift` |
| Backend HTTP client | `BackendClient.swift` |
| Backend process supervisor | `BackendManager.swift` |
| Streaming audio engine (live speed); when what has arrived may be played | `AudioPlayer.swift`, `SpeechCushion.swift` |
| Reference-clip import (→ mono 24k WAV) | `AudioImport.swift` |
| Unified voice picker (both engines) | `Views/VoiceSelector.swift` |
| Cloned Pocket voice ID rules | `VoiceID.swift` |
| Cloning reference-clip recorder | `VoiceRecorder.swift` |
| Model download | `ModelDownloader.swift` (owned by `AppState` so a download survives closing Settings) |
| Model management (size on disk, delete, re-download) | `AppState.swift` + `Views/SettingsView.swift` (Models tab) |
| Launch at login | `LoginItem.swift` |
| Views | `Views/MenuContent.swift`, `Views/SettingsView.swift`, `Views/VoiceSelector.swift`, `Views/StableToggleStyle.swift` |
| Brand look (colours, titles, round buttons) shared by the menu, Settings and the HUD. Ink, paper and one marker yellow, which means "acts" or "live"; no gradients | `Views/Theme.swift` |
| The mark: bars that spell a Y at rest and move as sound while Yap hears or speaks; the menu-bar icon; the pictures of what each half does | `Views/YapMark.swift` |
| Settings ▸ Voices: engine cards, the voice list per engine, the Clone a voice sheet, playback | `Views/VoicesPane.swift` |
| Settings ▸ Diagnostics: each model and the chip that runs it | `Views/DiagnosticsTab.swift`, `ComputeCheck.swift` |
| Settings ▸ Agents: the copy-ready "Speak to me" instructions for coding agents | `Views/AgentsTab.swift` |
| UI screenshots of the menu and every Settings pane, light and dark (`--uishot <dir>`, sample history, never the user's; `--2x` for the README and videos, composed by `scripts/make_readme_art.py`) | `UIShotProbe.swift` |
| Logic self-test / pipe probe | `Selftest.swift`, `CLITest.swift` |
| **Dictation (ears)** | |
| Microphone capture, streaming ASR, accurate batch transcription + rolling preview | `Dictation.swift` |
| Dictation hotkey, floating HUD, transcript stitching + orchestration | `DictationController.swift` |
| The accurate model behind the inserted text, one type for every family; word times corrected to one scale | `BatchEar.swift` |
| Putting back a phrase the batch model skipped (speech with no words against it) | `DictationHoles.swift` |
| Accurate stop-tail planning and overlap stitching (token timings, unique three-word seam) | `DictationTail.swift` |
| Headless dictation probes (`--dictbench`, `--dictstop`, `--dictending`) | `DictationProbe.swift` |
| Dictation measure: recorded speech with known text, scored (`--dictmeasure`) | `DictationMeasure.swift` |
| HUD drag probe (`--hudtest`, real mouse events against the real panel) | `HUDProbe.swift` |
| Read-button capture probe (`--readbuttontest`, Clipboard capture while Yap is frontmost, against TextEdit) | `ReadButtonProbe.swift` |
| Copy-skip probe (`--capturetest`, Auto capture in an app where ⌘C copies nothing, against TextEdit; plus the notice) | `CaptureProbe.swift` |
| Fresh-install probe (`--firstrun`, empty fake home, real Kokoro download and reload) | `FirstRunProbe.swift` |
| Paste transcript at cursor | `TextInsert.swift` |
| Optional speech-filler cleanup | `Fillers.swift` |
| **Agent API** (docs/AGENT-API.md) | |
| Wire format: strict HTTP parsing, route table, request validation (pure) | `AgentAPI.swift` |
| Unix-socket HTTP server (0600 socket, stale-socket handling, hang-up cancels) | `AgentServer.swift` |
| Routes onto `AppState.speak` and `DictationController.listenForAgent`; follows `agentAPIEnabled` live | `AgentAPIController.swift` |
| `yap` command-line client (bash + curl; ships in the bundle at `Resources/bin/yap`) | `scripts/yap` |
| `--selftest` cases for the above; `--apitest` end-to-end probe; `--apiserve` silent dev server | `AgentSelftest.swift`, `AgentProbe.swift` |
| **App support** | |
| Shared-secret authentication with the backend | `BackendAuth.swift` |
| Release version check | `UpdateChecker.swift` |
| One-time Parley → Yap state migration | `AppMigration.swift` |
| Time stretch, pitch and one request's effect (live and offline) | `VoiceChain.swift` |
| Offline render: speed for a WAV export, a whole voice character for `--voicerender` | `OfflineSpeed.swift` |
| File and stderr logging | `Logger.swift` |
| Inference server (both engines) | `backend/server.py` |
| Pocket TTS engine (catalog + cloning, lazy) | `backend/pocket_engine.py` |
| One loudness for every built-in voice: a fixed gain each and a peak limiter, clones untouched | `backend/voice_levels.py` |
| Speech made before it is asked for (`POST /prepare`): the sentences, held in memory; when it may run | `backend/prepared.py`, `SpeechAhead.swift` |
| Speech sent back instead of played (`POST /synthesize`): sentences as AAC, with their words' times | `SpeechSound.swift` |
| Which word is being heard: Kokoro's own times; Pocket's, heard back; the word's place in the text; the measure (`--wordtest`) | `backend/word_times.py`, `WordEar.swift`, `WordPlace.swift`, `WordProbe.swift` |

## Read pipeline

```
hotkey ⌘⇧R
  → capture (AX selected-text → ⌘C, clipboard restored; Auto then reads the clipboard)
  → preprocess (profile options + custom regex rules)
  → ensure backend warm
  → POST /synthesize (stream)
  → backend: chunk (paragraph → sentence, abbrev-aware) → Kokoro / Pocket → int16 PCM
  → AudioPlayer: int16 → float buffers → AVAudioPlayerNode → VoiceChain (TimePitch, an effect if asked) → mixer
```

**Why a ⌘C is sometimes skipped.** The read log (Oct 2026) showed every press
from Claude Code's fullscreen view failing the ⌘C: it draws its own highlight,
so neither AX nor iTerm sees a selection, and three ⌘C attempts cost ~650 ms
before Auto fell back to the clipboard, where Claude Code had already copied the
highlight. `TextCapture` now keeps a per-app record for the run and, in Auto
only, skips the ⌘C when an app has never once copied (3+ misses, or 5 in a row since it did) and the
clipboard changed since the last press. Requiring a fresh clipboard means a
wrongly learned app still gets its ⌘C whenever there is nothing new to read,
and a success clears its misses. Each capture logs the target app,
whether the clipboard changed, and its duration in ms.

**A press can beat the app's copy, so such an app waits a moment first.** In an
app on that list, a press right after the highlight can land before the app's
own copy does. Two things went wrong then (log, Nov 2026). On a clipboard that
only looked fresh, the old text was read in 3 ms. On an unchanged one, the copy
landed during the ⌘C attempt, the ⌘C was credited with it, and the app left
the list for the run, so every later read paid the ~650 ms again. So before
deciding, `TextCapture.settleClipboard` waits a moment and stops as soon as
the clipboard changes; a copy that lands there is read with no ⌘C. Yap's own
clipboard writes (dictation's paste and its restore, `TextInsert`) call
`noteOwnClipboardWrite`, so they never look like a fresh copy. A copy that was
already waiting stays fresh, since the restore puts that same copy back.
`--capturetest` checks both.

**A copy lands in two steps, and may land late** (log, Nov to Dec 2026: 17 presses
found the clipboard empty, 29 were refused as a repeat). An app clears the
clipboard, then writes the text, so both the wait and the ⌘C path go on until
there is text (`copyLands`, up to 1 s once a copy has begun). How long a copy gets
to begin: 160 ms when a new text is on the clipboard already, 250 ms when nothing
is new, 600 ms when it still holds the text just read, except while playing, where
the same text means stop. Waiting starts after one miss.

Some copies are later still: after switching tabs the new text came 1 to 6 s after
the press. So in Auto a press refused as a repeat keeps watching for 3 s
(`lateCopy`) and reads a new text when it lands. A newer press, a read from
elsewhere, or dictation writing the clipboard ends that.

**An app gets back on the list after five misses in a row.** A copy the app made
during a ⌘C is credited to it, and one such credit used to cost every later press
of the run three vain tries (540 of 1,683 presses, 0.86 s each). An app on the
list gets one ⌘C, not three, and a copy that lands during it is kept, since the
older clipboard restored over it is what the next paste would get.

The price is known and accepted: whether the copy is the app's own or came from
Yap's ⌘C cannot be told, both land within the same moment. So in an app where ⌘C
works, enough presses with nothing selected put it on the list, and the next read
keeps the selection on the clipboard in place of what was there. It costs one read,
since that copy clears the misses. `PRIVACY.md` tells the user.

A refused press (same text as last read, nothing captured, a press that stopped
instead of switching) used to show only in the menu-bar status and the fail
chime; with sounds muted it looked like nothing happened, and the log showed
the user re-highlighting and pressing again. `Notice` puts the reason next to
the pointer in a panel that never takes focus.

The "same text as last read" refusal exists for the hotkey, which can fire at a
window that never received focus and recapture the previous selection. The
menu's play button skips it: Yap is in front and the press is deliberate, so it
reads the selection, else the clipboard, in every read source, and reads
the same text again on every press. That makes it the one-click way to replay
whatever was last copied from anywhere.

A generation counter in `AppState` cancels a stale stream when a new read starts (configurable via "stop on new trigger").

The **Services menu** ("Read with Yap") is a second entry point: macOS hands the selected text straight to `ServiceProvider`, which calls `AppState.readAloud(_:)` — skipping capture, joining the pipeline at preprocess.

## Ears pipeline

```
dictation hotkey
  → ensure the selected streaming model is ready (warmed at launch when enabled; downloads if needed)
  → AVAudioEngine mic tap → BufferQueue
  → streaming ASR supplies the live partial; the batch model refines captured audio when loaded
  → TranscriptStitch merges the accurate preview + live tail → floating HUD
stop hotkey
  → show Finishing and keep capturing briefly, then close audio admission and the mic tap
  → stop the pump and wait for any active accurate preview to finish
  → use a settled preview as the accurate head when its token timings support a safe seam; batch-decode and join the overlapping ending
  → otherwise batch-decode the full recording when the batch model is usable and the recorder did not overflow
  → if accurate batch text is unavailable or empty, drain queued audio and finish streaming ASR as the fallback
  → optional Fillers.clean
  → if Yap is allowed in the app in front, TextInsert pastes at the cursor; otherwise the transcript stays on the clipboard for ⌘V
```

The stop press allows up to 0.6 seconds for the final word and the last mic buffers
to arrive. The wait ends early, from 0.15 seconds of sound past the press, when the
last 0.35 seconds are quiet: the speaker had already finished. If loudness cannot
tell speech from the room, the whole window is kept, and all captured sound is
decoded either way (`trailoff` in the measure: a quiet last word cut short by the
press). The HUD stays red and says “Finishing…” during that window, then switches
to “Transcribing…”. A per-session, thread-safe gate enforces the capture deadline
inside the audio callback, even if the main actor is busy. Closing the gate waits
for admitted writes; callbacks from an old session cannot enter the next one.
The start chime plays once the mic is recording, so a word said after it is never
lost. The stop chime plays after capture is closed so it does not contaminate the tail.
`--dictending <audio>` presses stop at the final word's onset while buffers keep
arriving; `--immediate-stop` reproduces the old cutoff as the failing control.

When the recording has not overflowed and the batch model is usable, stop decodes
through the last captured frame. `DictationTail` retains a settled accurate head
and decodes at least six seconds of overlap plus newer audio. Token times locate
the audio slice; a unique three-word match joins it to the head. Short recordings,
missing timings and uncertain joins use the full batch pass.

A long dictation is finished with as it goes. Once a preview pass covers 30 seconds,
everything but its last 12 or so becomes a fixed head (`DictationTail.advance`), and
later passes and the stop start after it, joined by the same three-word seam. If a
new head's seam is not heard again on the next pass, the head before it comes back.
So a pass costs the same in the tenth minute as in the first, and the recording is
kept for 20 minutes (memory, for a mic left open). It used to be 3 minutes, past
which the whole dictation fell back to the live text: 7.8% word errors, not 1.9%.
 If batch decoding
is unavailable, fails, or the recorder overflowed, stop drains the queued audio
and finishes the streaming model; this is the only stop path that calls
`finish()`. When accurate batch text is available, the queued live partial is
discarded. Loudness only schedules previews, because quiet final words can
resemble noise.

Each stop logs `dictation stop: <path> in <ms> ms (<duration> of audio)`; paths
include `final segment`, `final pass` and `live stream`. `--dictstop` reports the
selected path and compares its words with a full-pass reference.
A second line, `dictation capture:`, says how long after the press the mic opened,
how loud the recording was, how much of it was speech, the word count, the mic, and
why the live text was used when it was. A press that arrives mid-stop is logged as
ignored. No dictated words are ever logged.

Streaming ASR provides the low-latency transcript. The batch model loads in the background and supplies the rolling accurate preview and final transcript when ready; the HUD combines the preview with any newer streaming words.

### The HUD window

The HUD is a borderless, non-activating `HUDPanel` holding a SwiftUI view. Three
things about it are deliberate.

**It starts its own drag.** `isMovableByWindowBackground` stopped moving this
panel on macOS 27.0.1: the press goes to the SwiftUI content and the window
stays put. `HUDPanel.sendEvent` calls `performDrag` on any press instead. The
HUD has no controls, so every press is a drag. While a drag is in flight the
window server moves the window and AppKit hears late, so `frame` trails the
pointer (30pt measured). A resize in that window used the stale origin and
pulled the panel back, so `resizeHUD` takes the origin from the pointer
(`dragOrigin`) until the button comes up.

**It remembers where it was dropped, and never rests off screen.** A drag that
moved the panel saves its bottom-left corner as `dictationHUDOrigin`; a plain
click saves nothing, and until the first drag it opens at bottom center of the
focused screen. That corner is the anchor. Every placement goes through
`HUDPlacement.onScreen`, on show, on drop and on resize, which moves the frame
the least distance that puts all of it on one screen: the one it overlaps most,
or the nearest when it overlaps none. So a drop past an edge slides back, a spot
on an unplugged display lands on the nearest edge of what is left (the saved
value is kept, so it returns when the display does), and a panel that grows near
the top shifts down and goes back to its anchor when it shrinks.

**Only `resizeHUD` sizes the window.** `NSHostingView` would also resize it to
its content, from the top edge. The two fought, and the panel ended each session
3pt above where it was put, which a remembered spot turns into drift. The
hosting view's `sizingOptions` are off.

`--hudtest` drags the real panel with mouse events and checks all of this. It
writes to its own defaults suite (`yap.hudtest`), so it never moves the user's
HUD. `--legacy` is the old drag path, the control that fails.

## Audio

Raw int16 mono PCM at 24 kHz streams from the backend as `application/octet-stream`. The Swift side converts to `Float32` `AVAudioPCMBuffer`s and schedules them on an `AVAudioPlayerNode` as they arrive — playback begins after the configured prebuffer cushion is queued, or on flush when a shorter stream ends. Pitch/volume/speed all run through `AVAudioUnitTimePitch` at playback (live-adjustable), so speed is real-time and identical across both engines.

### Speech that is made too slowly

Both engines are normally many times faster than realtime. On an 18-core Mac at a load of
41 to 49, Kokoro fell to 0.5 to 1.5 times realtime and Pocket to about 3 (2026-12-28), and
a listener at 1.5x needs 1.5. The backend sends one whole sentence at a time, so the voice
then stops after each one. `SpeechCushion` decides what may be played:

- It starts with 0.35 s in hand, however slowly speech is being made.
- It hands over whole phrases, up to 0.12 s of quiet or the backend's own pause, so it runs
  dry between phrases and not inside a word. There it goes on as soon as the next phrase
  is there: a short pause after a sentence sounds like a breath, a gathered one like a fault.
- The first phrase is the exception: it is played as it comes, because waiting for its end
  would delay every start. If it breaks off, it goes on with 3 s in hand or when the stream
  ends, so it does not come in crumbs.
- The total silence is what the engine is behind; this only decides where it falls.

Each gap is a line in `yap.log`: `speech gap: 1.80 s`, nothing else. `SpeechGapTests` runs
the real player, muted, and counts them.

Raising the priority does not help: with Kokoro's worker threads or Pocket's thread at
user-initiated QoS, neither was reliably faster under the same load, and a negative `nice`
needs root.

### Voice character

`VoiceChain` is what sits between the player node and the mixer, live and offline
alike. A read that asks for no `effect` goes through the time stretch only; one that
does also goes through Apple's distortion (ring modulation, bit crushing, drive),
delay (a comb: echoes a few milliseconds apart, heard as a ringing body), EQ and peak
limiter. The graph is rewired only while the engine is stopped, and the next read
without an effect takes it off.

- The comb is `AVAudioUnitDelay`. The distortion unit's own delay is a single echo and
  cannot ring.
- Each effect's `makeup` is the gain that brings speech back to the loudness it had,
  measured with `ebur128` over 14 of Yap's voices: right on average, within 3 dB for
  any one of them. Change a recipe and measure it again.
- The user's volume is applied after the chain, so it never changes an effect's character.
- `Yap --voicerender in.wav out.wav --pitch -3 --effect heavy-machine` writes what a
  request would sound like to a file. Listen to it there: nothing in the tests can.

### Voice loudness

The built-in voices come out of their models far apart, so the sidecar scales each
one by a fixed gain (`backend/voice_levels.py`) before the PCM leaves it, for
playback and WAV export alike. The numbers are ISO 532-1 loudness with the lows a
small speaker drops taken off, not LUFS: voices matched in LUFS still differed by
several phon. The app sends the pitch it will play at, because the time-pitch unit
plays a shifted voice quieter and the sidecar gives that back. A look-ahead
limiter holds peaks at -4 dBFS, leaving room for the time stretch to raise them. A
cloned voice has no entry and is passed through: its level follows the recording
it was made from.

### Which word is being heard

Only a request with `words` pays for any of this (`/speak`, docs/AGENT-API.md).

- **Kokoro** times its own words: its ONNX graph works out a length for every phoneme,
  and `backend/word_times.py` asks for that tensor beside the audio, which stays the same
  bit for bit. **Pocket** gives no times, so `WordEar.swift` has the dictation model listen
  to each stretch. It is used only to place words already known, and never downloads a model.
- A word whose time is not sure is not reported, and until `WordEar` has listened none of
  Pocket's is: no light is better than a light on the wrong word.
- `WordPlace.swift` maps each spoken word to its range in the text the caller sent,
  because the cleanup changes words on the way.
- `AudioPlayer.heardSeconds` is how much has been heard. It is anchored to each finished
  buffer, because the player node's own clock runs about 0.1 s ahead of the sound.
- `EARLY` (`word_times.py`) and `early` (`WordEar.swift`) are measured against a forced
  aligner. `Yap --wordtest` records what is needed to measure them again; it is muted.

### Pocket pads every utterance, and we trim it

Pocket returns each utterance wrapped in its own silence, and it is per-utterance
overhead rather than anything to do with the line. Measured through both engines on
identical text:

| line | Kokoro lead / trail | Pocket lead / trail |
|---|---|---|
| "Meet Yap." | 0.04s / 0.19s | 0.74s / 0.20s |
| "Stop typing." | 0.04s / 0.17s | 0.86s / 0.21s |
| "No cloud. No account." | 0.05s / 0.09s | 0.77s / 0.30s |
| "See something worth hearing?" | 0.04s / 0.15s | 0.56s / 0.27s |
| a 15-word sentence | 0.05s / 0.17s | 0.96s / 0.34s |

Streamed verbatim that put roughly a second of dead air in front of every sentence,
*on top of* the `GAP_*` pause `server.py` already inserts between segments — so a
Pocket read of the demo script ran 63.8s against 42.6s of speech, and `GAP_SENTENCE`
meant one thing on Kokoro and another on Pocket even though the gap constants are
supposed to be engine-agnostic. `PocketEngine.trim_padding` cuts it back to Kokoro's
range at the engine, so the streaming read and the WAV export both get it.

**The detector uses two thresholds, and that is the whole trick.** A single "is this
speech" level high enough to ignore the model's noise floor also sits above a quiet
onset — the `/s/` in "See" — and trimming to it lops the front off the word. So one
threshold finds a frame that is confidently speech, then it walks outward while
frames stay above a second, much lower floor; the word's quiet edges live inside
that walk. It only ever removes: an already-tight clip comes back untouched, and one
with no detectable speech comes back whole rather than emptied, because dropping
audio is a far worse failure than leaving silence on it.

Covered by `TestPocketPadding`, including a synthetic quiet-fricative-then-vowel case
that asserts the consonant's *energy* survives in front of the vowel — a length
assertion passes even when the onset was cut, because the trailing pad makes up the
difference.

### Telling a finished read from a truncated one

A synthesis failure partway through a read has no honest way to reach the client. The 200 went out with the first chunk and can't be retracted, and **aborting isn't detectable either**: uvicorn terminates the chunked body with a clean `0\r\n\r\n` even when the generator raises — verified on a raw socket — so a truncated body is byte-identical to a complete one. Skipping the segment (the original behaviour) was worse still: the read finished as a clean 200 having spoken a document with holes in it, and if every segment failed the app played nothing and announced success.

Two mechanisms cover the two halves:

- **Segment 0 is synthesized before the response starts.** Failures there are systemic — model unloaded, unknown voice, cloning unavailable — and are still a real HTTP 500 the app reports normally.
- **A complete stream ends with `STREAM_FOOTER` (`b"YEND"`).** A later segment failure aborts the generator, withholding it. `BackendClient.streamPCM` holds back the trailing bytes so the footer never reaches the player, and throws `"Synthesis stopped partway"` when the stream ends without it.

The `X-Stream-Footer` response header advertises the marker. `BackendManager` reuses a backend it finds already running, so a newer app can end up talking to an older sidecar; no header means no check, i.e. the old behaviour, rather than every read failing.

Covered by `TestStreamIntegrity` (live uvicorn and raw socket): complete streams carry the footer, first-segment failures return 500, and mid-stream failures withhold the footer. `--tailtest` covers only the healthy path end to end: against the live backend, it checks that the streamed audio matches a whole-WAV render of the same text and plays to the last word. It injects no failures.

## Backend lifecycle

`BackendManager` first probes `/health`. Nothing answering means it spawns one — the bundled self-contained Python runtime directly in a shipped app, or `scripts/run_backend.sh` (venv) in a dev checkout — loads Kokoro, warms it, and serves.

Something already answering is not automatically reused. `start()` decides:

- **Unverified** (`verifyAuthentic()` fails — it can't prove it knows the shared secret). An identifiable Yap orphan (a `server.py` reparented to launchd, ppid 1) is almost always a stale pre-auth backend left over from an upgrade, so it's killed and a fresh authenticated one launched. Anything else is a foreign listener squatting the port: refused with an error, never handed captured text.
- **Verified and ready** — reused.
- **Verified but not ready** (responding, no model it can serve). If it's an adopted orphan, it's stopped and relaunched; if it's external, it's left alone and `start()` bails rather than racing a second process onto the same port.

A verified reuse also splits on **who started it**:

- **Orphaned Yap backend** — **adopted**: `ownsProcess = true`. The app can stop and relaunch it, so model management keeps working across an app restart.
- **Hand-started external server** (a dev backend in a terminal, ppid != 1) — left external: `ownsProcess = false`. It isn't ours to kill.

So `ownsProcess` means "we may end this process", not "we spawned it".

`ready` means the backend can serve *some* engine: Kokoro loaded **or** the Pocket engine present on disk. So deleting one model doesn't make the backend look dead, and `waitForHealth()` fails fast (instead of polling 60s) when a model will never load. Kokoro presence is tracked separately as `kokoroFilesPresent`.

Model management (Models tab) leans on both: delete is only offered when `ownsProcess` is true (an external backend can't be stopped to release the model files), and a delete does `stopAndWait()` → remove files → `start()` so disk is freed and the relaunched process reflects the change.


## Pocket cloning weights (no account)

Kyutai ships the English cloning weights in a **gated** HF repo, which cost every
user an account, a terms click, a read token and a Keychain item to fetch one
file. It was also fragile: on 2026-08-29 a macOS update evicted `~/.cache/hugging
face` and the Keychain entry together, and every cloned voice silently reverted to
a catalog default.

The weights are **CC-BY-4.0**, which permits redistribution with attribution, so
Yap serves its own mirror and fetches it like any other model file. Verified
byte-identical to the gated original: same 219,029,196 bytes, same SHA256
`473f47d9…a936a6e9` (HF's own dedup collapsed the upload to zero new bytes).
Kyutai's acceptable-use terms travel with it and are carried in the mirror's model
card and Yap's cloning UI.

| step | where | note |
|---|---|---|
| fetch + verify | `ensure_cloning_weights()` | `.part` → pinned SHA256 → rename. A bad fetch can never half-enable cloning. Clears a stale `.part` first: urllib cannot resume, so a leftover would be hashed, rejected and reported as failure with nothing retried. |
| reuse | `_legacy_hf_copy()` | Anyone set up under the old token flow already has the identical file; reused (still hash-gated) rather than re-downloading 209 MB. |
| readiness | `cloning_weights_ready()` | Size-only, on purpose: it runs on every `/health` and `/engines`, and hashing 209 MB per poll would cost ~0.5s. The digest is checked once, at install. |
| load | `_cloning_config()` | Copies pocket_tts's **own** `english.yaml`, swapping only `weights_path`. Derived, not vendored, so an upstream architecture or tokenizer change is inherited. Returns `None` if the key is renamed, rather than guessing. |
| the trap | `_restore_language_origin()` | `pocket_tts` derives the voice language from the config's *stem* and refuses any config outside its own `CONFIGS_DIR`, so loading through ours kept cloning working and broke **all 26 catalog voices** with "Cannot use predefined voices". Ours is that same `english.yaml` with one line changed, so restoring `origin` states which language config it is. Found end-to-end, not in review. |

Storage is `~/Library/Application Support/Yap/pocket-weights/`, removed with the
Pocket engine (it is engine data). Cloned **voices** in `hd-voices/` are the user's
own recordings and always survive.
