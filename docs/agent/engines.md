# Two engines (Kokoro + Pocket TTS), full detail

Moved verbatim from `AGENTS.md`; the rules it summarises stay in `AGENTS.md`.

`/synthesize` takes an `engine` param: `kokoro` (default) or `pocket`. Both emit
the same int16 PCM @ 24 kHz stream, so the app/audio path is engine-agnostic.

- **Kokoro** — `Engine` in `server.py`, ONNX/CPU, bundled, instant. Voices = the
  54 model voices.
- **Pocket TTS** (Kyutai) — `pocket_engine.py`, PyTorch/**CPU**, ~10x realtime.
  Replaced Chatterbox. One model family, two modes:
  - **Catalog voices** (built-in, no account): 26 predefined speakers from the
    *ungated* `kyutai/pocket-tts-without-voice-cloning` weights. They download
    from Hugging Face when Pocket first loads, which `refreshHD` does at launch
    whenever Pocket is installed and either the selected engine or pre-loaded
    (`autoLoadHD`, default on). A catalog name (e.g. `michael`) is passed straight to
    `get_state_for_audio_prompt`.
  - **Cloning** (opt-in, no account): clone any ~20s reference WAV in `hd-voices/`.
    Kyutai's cloning weights are CC-BY-4.0, so Yap fetches a byte-identical mirror
    (`CLONING_WEIGHTS_URL`) and checks the pinned SHA256 before use. **No HF
    account, no token, no Keychain** — that path is gone, `Keychain.swift` with it.
    A cloned-voice request with cloning off still returns **403**.
  - **Don't remove `_restore_language_origin()`.** Loading through our own config
    silently breaks all 26 catalog voices while cloning keeps working. Mechanism
    and the rest of the weights pipeline: `docs/ARCHITECTURE.md`. Test:
    `test_catalog_voices_survive_a_custom_config`.
  Lazy — no torch import until first Pocket use; per-voice conditioning cached;
  inference serialized by a lock.

Key facts an agent must keep straight:
- Pocket deps are **not** in `requirements.txt` (too heavy, pulls torch ~1 GB).
  They install on demand into `hd-packages/` via `/engines/pocket/install`, from
  the hash lock `requirements-pocket.txt`, which **also** carries kokoro-onnx +
  onnxruntime so ONE process serves both engines. Both Python environments
  install only from hash locks; edit the `.in`, never the `.txt`
  (`backend/DEPENDENCIES.md`). The install also fetches the cloning weights
  (+209 MB) into `pocket-weights/`.
  `/engines/pocket/cloning/install` does the weights alone, for a retry or for
  someone who installed Pocket before they existed. Pocket pulls numpy ≥2; kokoro-onnx imports fine on it (verified).
- `BackendManager` adds `hd-packages` to the backend's `PYTHONPATH` when present
  (FIRST, so its torch/numpy win). It injects no credentials of any kind. Restart
  the backend after installing the engine or the cloning weights: Pocket resolves
  its config once at load.
- Cloning. **Never source or ship celebrity / non-consented voices.** The UI says
  clone only what you have rights to (Pocket has no built-in watermark, unlike the
  old Chatterbox). Starter voices are CMU ARCTIC (free); **Get free starter voices** in Settings ▸
  Voices ▸ Clone a voice calls `/voices/hd/starters` to fetch them. (Internal Swift identifiers still use the `hd*` prefix — `hdVoice`,
  `hdInstalled`, `installHD` — they now denote the Pocket engine.)
- **A selected cloned voice must survive restart.** `refreshHD` demotes a cloned
  `hdVoice` to a catalog default ONLY when cloning is *genuinely* unavailable —
  the model **loaded** and `cloning` still came back off (weights absent + no
  weights not installed). It keys on the loaded `cloning` verdict, **NOT**
  `cloning_installed`: the engine is lazy, so the weights are on disk before they
  are loaded (`cloning_installed=true` yet `cloning=false`), and a disk check would
  wrongly demote a working clone. It must NOT demote during the lazy warm-up
  window (Pocket loads on first use, so `cloning` reads false before `warmHD`
  loads it) — that silently reset the user's clone on every launch.
- **Pocket output is trimmed before it leaves the engine** (`trim_padding`): the
  model pads every utterance with its own silence, and playing that is what makes
  the `GAP_*` constants mean different things on the two engines. It only ever
  removes, and never empties a clip it can't read. Measurements and the detector:
  `docs/ARCHITECTURE.md`.
- Speed is applied at **playback** (AVAudioUnitTimePitch rate, live-adjustable),
  not the backend — parity across engines. A WAV export is rendered at 1.0x and
  stretched offline by the same unit (`OfflineSpeed.swift`). The player pre-buffers a 0.35s cushion
  (both engines). What happens when speech is made too slowly: `SpeechCushion.swift`,
  `docs/ARCHITECTURE.md`, *Speech that is made too slowly*.
- Pocket is fast enough for the plain per-segment pipeline — the Chatterbox
  buffer-aware HD chunking (`merge_for_hd` + cost model) and its tools/tests were
  removed.
- **Memory: only the active engine stays resident.** Both engines used to sit
  loaded at once (~1 GB with Pocket/torch). `POST /engines/{name}/unload` frees
  one; the app offloads the *inactive* engine when you switch (but never mid-read —
  it guards on `status`). Both synth paths lazily reload on the next read, so
  offload is safe. The "Pre-load Pocket at launch" pref keeps Pocket hot even on
  Kokoro (memory-for-latency opt-in), so offload skips it then.
- **The audio engine is parked when idle.** `AudioPlayer.stop()` (and read
  completion + the error path) call `engine.stop()`, not just `player.stop()` —
  otherwise the `AVAudioEngine` render thread + its `AUScheduledParameterRefresher`
  spin **continuously at ~7-8% CPU** after the first read, forever. `start()`/
  `resume()` restart it (the 0.35s cushion hides the latency); `start()` **throws**
  on engine-start failure so a dead engine can't schedule buffers that never play
  and hang the drain loop in "Reading". `active` stops a route change from waking a
  parked engine. Regression test: `--selftest` "engine parks when idle".
- **The read stream is backpressured; keep it that way.** Both engines generate
  far faster than realtime (measured on the README: Kokoro 9.1x, Pocket 14.4x), so
  an ungated read queues the *whole document* onto the player node ahead of the
  listener — 2,950 buffers / 57 MB for 11 minutes of audio, ~19,850 / 381 MB at
  46k chars. `AppState.streamGate` → `AudioPlayer.gate` stalls the reader above
  `AudioPlayer.maxQueuedSeconds` (10s), which also makes the gate the **only**
  place a superseded read is torn down: returning `false` abandons the
  `AsyncBytes` sequence, cancelling the URLSession task so the backend stops
  synthesizing (verified: 767% → 0% CPU within 3s). `generation` alone only
  *ignores* arriving bytes. Regression test: `--backpressure`.
- **Backpressure makes the connection outlive the response, so the server must
  hold it open for the whole read.** Reading at playback rate means a body the
  backend finished writing is still draining out of the socket for as long as it
  takes to *hear* it; uvicorn's 5s `timeout_keep_alive` closes it mid-drain and
  the app silently loses the tail. `server.py` sets `KEEP_ALIVE`, and the comment
  there carries the measurement — don't restore the default. Tests: `--tailtest`
  end-to-end, `TestKeepAlive` for the setting.
- @Published writes from the audio-stream callback **must** hop to the main actor
  (`Task { @MainActor in … }`) — doing it off-main updates the menu bar off-main
  and SIGABRTs. This bit us once.
- **CLI probes that park the run loop run from `YapMain`, not the app delegate.**
  `--pipetest` / `--backpressure` / `--tailtest` / `--providertest` / `--firstrun` end in `dispatchMain()` (`--hudtest` in `NSApplication.run()`); started from
  `applicationDidFinishLaunching` they SIGTRAP on
  `NSViewIsCurrentlyBuildingLayerTreeForDisplay` because the MenuBarExtra's layer
  tree is mid-build. Flags that just print and `exit(0)` are fine where they are.

## Which chip

**Kokoro.** Core ML takes only 1,038 of its 2,256 operations and hands the rest back to the
CPU. On an M5 Max (2026-12-31, medians of 8) it was 4 to 27% slower on three texts and
loaded in 4.2 s against 0.9 s. To measure again: `YAP_PROVIDER=coreml` (or
`PARLEY_PROVIDER`) → `server.py --provider`; `/health` reports `active_providers`. CPU is
always the fallback.

**Pocket on the Neural Engine.** Looked at 2026-12-31, from FluidAudio's docs, not measured here. FluidAudio has a Core ML
port of the Pocket model we use, but only one of its four parts fits the Neural Engine; two
run on the GPU and one on the CPU. Newer small Pocket models (2m to 31m) do run mostly
there, at 18 to 47 times real time on an M5 Pro. They are English only, need macOS 15, and
have no voice cloning, so they cannot replace the current one.
