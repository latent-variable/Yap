# Model management, full detail

Moved verbatim from `AGENTS.md`; the rules it summarises stay in `AGENTS.md`.

Users can delete/re-download each engine from Settings ▸ Models. Two invariants
an agent must keep:

- **Ownership.** Delete is only safe when the app spawned the backend
  (`BackendManager.ownsProcess`). It can't replace a *reused* server, so deletion
  is hidden/guarded otherwise. Deletes `stopAndWait()` the process (release file
  handles) → remove files → `start()`.
- **Readiness ≠ Kokoro.** `ready` = Kokoro loaded **or** HD on disk, so deleting
  one model doesn't make the backend look dead and `waitForHealth()` doesn't spin
  60s. Kokoro presence is `kokoroFilesPresent` (from `/health`), tracked
  separately from `ready`. After re-downloading Kokoro the running (model-less)
  sidecar must be **restarted**, not just `start()`ed, to load the new files.
  `AppState` does that on the downloader's `done`, whoever started it (launch,
  a read, Settings), so it works with the Settings window closed.
- **No voice at all means fetch Kokoro.** With neither Kokoro files nor Pocket
  on disk, launch (and a read pressed then) starts the download
  (`downloadVoiceIfMissing`). Decide from disk (`kokoroFilesOnDisk`,
  `hdInstalledOnDisk`), never `modelsPresent`/`hdInstalled`: those read false
  until the backend answers. Pocket installed = leave Kokoro alone, the user may
  have deleted it on purpose. `--firstrun` checks the whole path.
- **Model deletes are REAL deletes, not the Trash**, and the paths are validated
  first (`AppState.isDeletableAppSupportDir`). Guarding stops the mistake;
  recoverability was deliberately traded away because the button exists to free
  disk. Don't "fix" this back to `trashItem`.
- Deleting HD removes `hd-packages` **and `pocket-weights/`** (the cloning weights
  are engine data, and leaving 209 MB behind is the disk the user was reclaiming).
  **Cloned voices (`hd-voices`) are kept** — those are the user's own recordings,
  and nothing can re-download them. Falls back to the Kokoro engine.
