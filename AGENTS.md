# Agent guide: Yap

For any agent (build, fix, review, extend) working on this repo. Yap gives a
Mac (and the AI agents you work with) **voice and ears**, fully local. Voice:
highlight text anywhere, press a hotkey, hear it in a local Kokoro or Pocket TTS
voice. Ears: press a shortcut, speak, and local Parakeet STT types the text
at your cursor in any app. No cloud, no account, no telemetry.

## What it is, and where the source lives

Two processes. Neither works without the other.

- **`app/`** — native SwiftUI menu-bar app (SwiftPM executable, not an Xcode
  project). Owns hotkey, text capture, cleanup, audio (voice), **dictation
  (ears)**, settings, UI. Entry point `Sources/Yap/YapApp.swift`; central
  state + read pipeline in `AppState.swift`; dictation in `Dictation.swift` +
  `DictationController.swift`. Module map: `docs/ARCHITECTURE.md`; add a row
  there when adding a module.
- **`backend/server.py`** — local FastAPI sidecar wrapping `kokoro-onnx`.
  Endpoints `/health`, `/voices`, `/synthesize`. Loads Kokoro once, keeps it
  warm. **Voice only** — the ears (STT) run fully in-app on the Apple Neural
  Engine via FluidAudio, with no STT sidecar. Transcription is local; missing
  models download at launch when Dictation is enabled or when requested, as
  described below. This sidecar is the only thing that touches the TTS model.

**The contract between them is not a schema — it lives in the code.** Two
pieces an agent must keep in sync if touching either side:

- **Audio is raw int16 mono PCM at 24 kHz**, streamed as
  `application/octet-stream` from `/synthesize` (default, no `?format`).
  `BackendClient.streamPCM` feeds bytes to `AudioPlayer.feed`, which reinterprets
  little-endian int16 → Float32 buffers and schedules them on an
  `AVAudioPlayerNode`. Change the sample rate, channel count, or sample format on
  one side and you must change the other. `?format=wav` returns a full WAV for
  export only.
- **A completed PCM stream ends with `STREAM_FOOTER` (`b"YEND"`) — the read's
  verdict, not audio.** The client strips it and throws when it is missing, but
  only when the response carries `X-Stream-Footer` (an older sidecar doesn't, and
  must still work). Withhold it on any failure; never let a truncated read finish
  clean. Why a footer and not an abort: `docs/ARCHITECTURE.md`.
- **Backend lifecycle is reuse-first, but a responding backend is not always
  left alone.** `BackendManager` reuses one that answers `/health` *and* proves
  itself via `/verify`; an unverified Yap orphan or a verified-but-not-ready one
  gets stopped and relaunched, and an unverified foreign listener is refused
  outright. `ownsProcess` means "we may end this process", not "we started it".
  The full decision table: `docs/ARCHITECTURE.md`.

## Two engines (Kokoro + Pocket TTS)

`/synthesize` takes an `engine` param: `kokoro` (default) or `pocket`. Both emit
the same int16 PCM @ 24 kHz stream, so the app/audio path is engine-agnostic.
Full detail, mechanisms and measurements: `docs/agent/engines.md`. Rules:

- **Kokoro** is `Engine` in `server.py` (ONNX/CPU, bundled); **Pocket TTS** is `pocket_engine.py` (PyTorch/CPU, lazy, torch imported on first use). Catalog voices need no account; cloning is opt-in via a SHA256-pinned mirror (`CLONING_WEIGHTS_URL`), with no HF account, token or Keychain.
- **A cloned-voice request with cloning off returns 403.** **Never source or ship celebrity / non-consented voices.**
- **Don't remove `_restore_language_origin()`** (test `test_catalog_voices_survive_a_custom_config`).
- Pocket deps are **not** in `requirements.txt`; they install on demand into `hd-packages/` from the hash lock `requirements-pocket.txt`. Both Python environments install only from hash locks: edit the `.in`, never the `.txt` (`backend/DEPENDENCIES.md`). Restart the backend after installing the engine or the cloning weights.
- **A selected cloned voice must survive restart:** `refreshHD` demotes it only on the loaded `cloning` verdict, never `cloning_installed`, and never during lazy warm-up.
- **Pocket output is trimmed in the engine** (`trim_padding`); it only removes and never empties a clip it can't read.
- Speed is applied at **playback**, not in the backend; a WAV export asks the backend for 1.0x and applies it offline through the same time-stretch (`OfflineSpeed`).
- **Only the active engine stays resident** (`POST /engines/{name}/unload`; the app offloads the inactive engine on switch, never mid-read, and skips Pocket when "Pre-load Pocket at launch" is on).
- **The audio engine is parked when idle:** `AudioPlayer.stop()` calls `engine.stop()`, and `start()` throws on failure (test `--selftest` "engine parks when idle").
- **The read stream is backpressured; keep it that way** (`AppState.streamGate` -> `AudioPlayer.gate`, test `--backpressure`), and **the server must hold the connection open for the whole read**: keep `KEEP_ALIVE` in `server.py` (tests `--tailtest`, `TestKeepAlive`).
- @Published writes from the audio-stream callback **must** hop to the main actor (`Task { @MainActor in … }`).
- **CLI probes that park the run loop run from `YapMain`, not the app delegate** (`--pipetest`, `--backpressure`, `--tailtest`, `--providertest`, `--firstrun`; `--hudtest` ends in `NSApplication.run()` instead).
- Internal Swift identifiers keep the `hd*` prefix (`hdVoice`, `hdInstalled`, `installHD`); they denote the Pocket engine.

## Ears (dictation — STT, in-app, no backend)

Push-to-talk dictation lives entirely in the app (FluidAudio, ANE); `server.py`
is not involved. `Dictation.swift` owns mic + models, `DictationController.swift`
the hotkey, HUD and paste-at-cursor. Full detail: `docs/agent/ears.md`. Rules:

- Two models: a lossy **streaming** model for the live transcript and an **accurate batch** model that produces the inserted text and the rolling `refineLoop` preview; the HUD shows `TranscriptStitch.merge(refined:partial:)`.
- **Stop always decodes the ending**; never use loudness to declare the transcript complete (`--dictstop`).
- **Two passes never share `finalASR`**: the final pass cancels and awaits `refineTask` first.
- **The HUD owns its own drag, size and place.** Don't use `isMovableByWindowBackground`, don't re-enable the hosting view's `sizingOptions`, and send every placement through `HUDPlacement.onScreen` (`--hudtest`).
- `@Published` writes from the streaming callback / refine loop must hop to the main actor. Models cache in `~/Library/Application Support/FluidAudio/Models`; dictation needs Microphone permission.

## Agent API (voice and ears for other programs)

A Unix socket (`yap.sock`, 0600, `docs/AGENT-API.md`) lets other programs speak
through the app and open dictation. Contract for anyone touching it:

- **Its voice/engine/speed/pitch/effect travel as `ReadParams` and are never written to
  `Prefs`.** A request must not change the user's own choice. Every start or stop
  of a read goes through `AppState.bumpGeneration`, which also settles the
  request's outcome and its waiting line.
- **`/listen` is off by default (`agentListenEnabled`) and its HUD cannot be
  turned off.** Through the socket any same-user process can use Yap's Microphone
  grant, so that gate and the visible mic are the security model. Do not add a
  request option that hides the HUD, and do not change the stop path
  (`stopAndTranscribe`); only the stop *trigger* (`SpeechGate.endedBySilence`) is
  the API's.
- **Run the final pass in its own `Task`, never the caller's.** A client that hangs
  up cancels the request's task, and a final pass under a cancelled task throws.
- `AgentServer.start()` ignores SIGPIPE process-wide on purpose. Keep it.
- Validate with `--selftest` (parser, validation, socket hygiene) and
  `YAP_REPO=$PWD/.. Yap --apitest` (end to end on a spare port, private socket,
  volume 0; never touches a running Yap). Not `install_local.sh`.

## Packaging / deployment

The app ships a **self-contained Python runtime** so end users need nothing
installed. `scripts/bundle_python.sh` downloads a relocatable
python-build-standalone CPython (pinned by SHA-256 in `scripts/python_pin.sh`),
installs the hash lock `backend/requirements.txt` into it,
and writes `dist/python-runtime/`. `build_app.sh` embeds that at
`Yap.app/Contents/Resources/python`. `BackendManager.bundledPython` prefers it
and spawns `server.py` directly; only a dev checkout with no embedded runtime
falls back to `run_backend.sh` (venv from system Python).

Gatekeeper reality: ad-hoc signed + downloaded-from-browser = quarantine →
"damaged and can't be opened." The app self-strips its own quarantine on launch
(`BackendManager.stripQuarantine`) so the nested Python can spawn, but the main
app still needs `xattr -cr` or notarization. True double-click distribution
requires `scripts/notarize.sh` + a paid Apple Developer ID. Don't claim
"download and run" works frictionless until it's notarized.

## Where state lives (not in the repo)

- venv: `~/Library/Application Support/Yap/venv`
- Kokoro models: `~/Library/Application Support/Yap/models` (~340 MB, downloaded
  at runtime)
- Dictation models: `~/Library/Application Support/FluidAudio/Models`

These paths are gitignored and machine-local. `scripts/run_backend.sh` builds the
venv on first run (uses `uv` if present, else `python3 -m venv`). Never commit
models, the venv, `.build/`, or `dist/`.

## Build, run, validate

The command list (every probe, `--legacy` controls, pytest fast and `--runslow`
sets, DMG) and the validation ladder are in `docs/agent/build-validate.md`.
Essentials:

```bash
bash scripts/run_backend.sh                        # backend alone, :8766
bash scripts/build_app.sh && open dist/Yap.app     # build and launch
cd app && swift build --disable-keychain && "$(swift build --show-bin-path)/Yap" --selftest
bash scripts/audit-deps.sh && bash scripts/audit-code.sh   # security gate
cd backend && "$HOME/Library/Application Support/Yap/venv/bin/python" -m pip install --require-hashes -r requirements-test.txt
cd backend && "$HOME/Library/Application Support/Yap/venv/bin/python" -m pytest tests/ -q
```

- **The heaviest pytest cases are `slow` and OFF by default**, so a green default run says nothing about the Pocket engine, CoreML provider or non-English voices; run `--runslow` before a release and whenever you touch synthesis, chunking, Pocket or the provider path.
- **`--uishot` opens every Settings pane on screen and takes focus**: run it only when the change touches the menu or a Settings pane.
- **Every `swift build`, `package`, `run` and `test` takes `--disable-keychain`.** Without it a package download raises a macOS password box on the owner's screen; every package here is public.
- "Validated" means, in order: `swift build` clean, `--selftest` `ALL PASS`, backend endpoints answer, the bundled app cold-starts.
- **Audio output and GUI interactions (hotkey, capture, Settings window) can't be verified headlessly.** State that plainly in any summary and never claim a read-aloud works end to end when only the byte path was checked.

## Contributing / PRs

Review/merge follows the user-scope **`review-cycle`** skill. Project-specific only:

- If you change the backend payload shape, update `BackendClient` and `AudioPlayer` together and re-run the validation list above.
- Keep the README ~100 lines; long design prose goes in `docs/`. Don't hand-maintain lists `/voices` can print live.

**Don't flag (reviewers): `Task {}` inside `AppState` is already on the main actor.** `AppState` is a `@MainActor` class, so every method is main-actor-isolated and a plain `Task { … }` created inside one **inherits main-actor isolation** — its body, including `@Published` reads/writes (`prefs.*`, `hdWarm`, `cloningReady`, `warming`), runs on the main actor. This is **not** the off-main audio-stream callback the "hop to `@MainActor`" note in the Pocket section warns about (that's a real-time AVFoundation thread). Shipped precedent: `refreshHD`. So "off-main `@Published` access / data race" on such a `Task {}` is a false positive — don't raise it.

## Local test builds (after every merge — standing)

**After merging any code change, cut a fresh local build and install it** so Lino
can test the real behavior; this is the default, not a thing to ask about. A
public release stays a separate, gated step. Why the naive recipe installs stale
code: `docs/agent/local-builds.md`.

- **Use `scripts/install_local.sh`, never hand-run build + ditto + open** (`--no-build` reinstalls the existing `dist/Yap.app`). It quits old instances, frees the backend port, replaces the bundle, unregisters stray bundles and verifies the running process is the new build.
- **Do NOT bump the version for interim test builds**; only a public release bumps `CFBundleShortVersionString` + `CFBundleVersion`.
- Yap reads no Keychain items, so a re-signed build prompts for nothing.

## Releases

Versioned in `app/Resources/Info.plist`; ad-hoc signed, not notarized. Steps and
details: `docs/agent/releases.md`.

- **`scripts/release.sh` never writes to `main` of either repo.** `prepare X.Y.Z` branches Yap and the tap and opens a PR in each (merge the Yap PR with `pr merge --keep-worktree`); `publish X.Y.Z` is the separate, owner-gated step and without `--yes` only prints the plan. If main moved after prepare, rerun prepare.
- Refresh a release binary in place with `gh release upload vX.Y.Z dist/Yap-X.Y.Z.dmg --clobber`; skipping the tap PR leaves brew users on the old version.

## Acceleration (measured, not assumed)

Provider is selectable: `auto` | `cpu` | `coreml` (Settings ▸ Diagnostics ▸
Run Kokoro on, or `YAP_PROVIDER` (`PARLEY_PROVIDER` is the legacy alias) →
`server.py --provider`). `/health`
reports `active_providers` / `available_providers`.

`auto` resolves to **CPU on purpose.** Kokoro is 82M params; benchmarked on
Apple Silicon the CoreML EP (GPU/ANE) is ~even-to-slightly-slower than the
vectorized CPU EP because most ops fall back to CPU and CoreML adds conversion
overhead (CPU ~1.92s vs CoreML ~1.96s for a one-chunk synth). CPU is the right
"accelerator" here. CoreML stays available as a toggle; CPU is always appended
as the implicit fallback so a CoreML session failure never hard-fails. If you
"enable the GPU," benchmark first — don't assume it's faster.

## Capture (the reliability gotcha)

Default capture mode is **clipboard**, not Accessibility. Full detail and the
three `readSource` modes: `docs/agent/capture.md`. Rules:

- **Accept clipboard text only if `changeCount` actually advanced**, then restore the original clipboard, except over a copy that lands in an app where ⌘C seems never to work (deliberate, don't "fix" it: `docs/ARCHITECTURE.md`, *Read pipeline*); never return the pre-existing clipboard on a failed copy (`--selftest` covers it).
- `Prefs.ReadSource` modes `selection` (strict), `clipboard` (no Accessibility) and `auto` (selection, then clipboard fallback) govern the **hotkey**; the menu's play button reads the selection else the clipboard in every mode and never refuses a repeat (`triggerRead(forced:)`).
- **In Auto, a ⌘C that never works in an app is skipped only for a fresh copy, and a refused read press shows a `Notice` that must never take focus.** Rules and why: `docs/ARCHITECTURE.md`, *Read pipeline*. Test: `--capturetest`.

## Services menu ("Read with Yap")

A second entry point besides the hotkey: `NSServices` in `Info.plist` +
`NSApp.servicesProvider = ServiceProvider()` in `YapApp.swift`. macOS hands
the pasteboard text to `ServiceProvider.readWithYap(...)`, which calls
`AppState.readAloud(_:)` — joins the read pipeline at preprocess, no capture.
Gotchas: the provider and `AppDelegate` are `@MainActor` (Services dispatch on
main), the error pointer is optional (never force-deref), and after install you
must refresh the Services DB (`lsregister -f` + `pbs -update`) or the menu item
won't appear.

## Model management (Models tab)

Users can delete/re-download each engine from Settings ▸ Models. Detail:
`docs/agent/model-management.md`. Rules:

- **Delete only when the app spawned the backend** (`BackendManager.ownsProcess`): `stopAndWait()` → remove files → `start()`.
- **Readiness ≠ Kokoro** (`ready` = Kokoro loaded or HD on disk; Kokoro presence is `kokoroFilesPresent`); after re-downloading Kokoro the sidecar must be **restarted**, not just `start()`ed.
- **No voice at all means fetch Kokoro** (`downloadVoiceIfMissing`); decide from disk (`kokoroFilesOnDisk`, `hdInstalledOnDisk`), never `modelsPresent`/`hdInstalled`. Pocket installed = leave Kokoro alone (`--firstrun`).
<!-- canon-override: destructive filesystem commands (use trash, not rm) — a user
     pressing Delete in Settings to reclaim ~1.2 GB gets nothing back if it goes to
     the Trash, and every byte is re-downloadable. Applies ONLY to the model/engine
     deletes below, never to how an agent deletes files. (Lino, 2026-08-30) -->
- **Model deletes are REAL deletes, not the Trash**, and the paths are validated first (`AppState.isDeletableAppSupportDir`). Don't "fix" this back to `trashItem`.
- Deleting HD removes `hd-packages` **and `pocket-weights/`** but **keeps cloned voices (`hd-voices`)**, the user's own recordings; falls back to the Kokoro engine.

## Menu-bar UI (the layout-loop gotcha)

The menu is a `MenuBarExtra` `.window` view tree (`MenuContent`) that auto-sizes;
a subview whose size never settles pins the main thread. Diagnosis and the tell:
`docs/agent/menu-bar-ui.md`. Rules:

- **No `ScrollView` and no `.textSelection(.enabled)` in the menu content**; `LastResultCard` stays a fixed-height truncated `Text`. Don't "restore" scroll/selection.
- Keep subview sizes deterministic (a fixed `.frame(height:)` beats a content-dependent `maxHeight`).
- Don't fire `@Published` writes on a timer unconditionally; guard on an actual change (as the `axTrusted` poll does).

## Standing constraints

- **Fully local. No cloud TTS, no accounts, no analytics, ever.** That's the
  product. **Any network call not on this list is a regression:** model and
  engine downloads (Kokoro, at launch when no voice is installed, the dictation pair at launch, Pocket packages and
  its catalog files at load, cloning weights, starter voices) and the optional
  daily update check. No user audio or text is ever sent. Adding a call means
  adding it to this list and to `docs/PRIVACY.md` in the same change.
- Default model IDs for any AI work: Opus `claude-opus-5`, Sonnet
  `claude-sonnet-5`, Haiku `claude-haiku-4-5-20251001`.
- macOS 14+, Apple Silicon. Prefer native APIs (AVFoundation, Carbon hotkey,
  AXUIElement) over adding dependencies.

## Review

**Reviewing a PR here? Read `docs/agent/review-guidance.md` before filing
anything** — it lists the verified-correct patterns reviewers have already
flagged once, with the mechanism that settles each.

## Agent context (scope + memory)
<!-- BEGIN agent-context (managed by ~/.agents/bin/project-sync.sh) -->
- You are in **PROJECT scope** (this repo). Everything that is true across projects lives in user-scope canon (`~/.agents/AGENTS.md` + skills) and is NOT repeated here; this file holds only what is true of THIS repo.
- Project memory + shared skills: `.agents/` (gitignored). Read `.agents/memory/MEMORY.md` first.
- `.claude`/`.agents` here may be symlinks; verify with `readlink` before claiming a write landed.
- This file holds project facts only. Check with `~/.agents/bin/canon-echo.sh .`; a real exception is marked `<!-- canon-override: <rule> — <why> (date) -->`.
- Refresh infra: `~/.agents/bin/project-sync.sh .`
<!-- END agent-context -->
