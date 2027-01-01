# Build, run, validate, full detail

Moved verbatim from `AGENTS.md`; the rules it summarises stay in `AGENTS.md`.

```bash
# backend alone (auto-builds venv first run, then serves on :8766)
bash scripts/run_backend.sh

# build the app bundle and launch it
bash scripts/build_app.sh && open dist/Yap.app

# Swift headless tests: preprocessing + clipboard-restore
cd app && swift build --disable-keychain && "$(swift build --show-bin-path)/Yap" --selftest
# Swift full-pipeline probe (clean -> stream) on any file, all profiles:
"$(swift build --show-bin-path)/Yap" --pipetest ../README.md
# Streaming backpressure probe (real player + gate vs the live backend, 25s):
"$(swift build --show-bin-path)/Yap" --backpressure ../README.md
# Does a read survive to its LAST word? (runs in realtime — 1500 chars ≈ 2 min)
"$(swift build --show-bin-path)/Yap" --tailtest ../README.md 1500 [port]
# Does a restart relaunch with the new provider, show no error AND leave the engine up?
# Runs on port 8767 so it never evicts a running Yap's backend. --legacy runs the
# pre-fix stop()+start() sequence, i.e. the control that must fail.
"$(swift build --show-bin-path)/Yap" --providertest [port] [--legacy]
# Dictation (needs the English models downloaded; any speech file, e.g. `say -o`):
# cost of one batch pass by utterance length, then stop latency + path + words
# vs a full pass, real time. --legacy forces the full final pass (the control).
"$(swift build --show-bin-path)/Yap" --dictbench speech.aiff
"$(swift build --show-bin-path)/Yap" --dictstop speech.aiff [seconds] [--legacy]
"$(swift build --show-bin-path)/Yap" --dictlive spanish.aiff [english|multilingual]   # do the live words match the inserted text?
"$(swift build --show-bin-path)/Yap" --computecheck   # which chip runs each dictation model on disk (about a minute)
# Words and delay over recorded speech with known text (fetches 126 MB once):
(cd .. && bash scripts/dictation_measure.sh [--delay] [--busy N] [--cut-start ms] [--verbose])
# A fresh install, end to end: launch fetches Kokoro (~340 MB, real download),
# the backend reloads it, the voice list fills. Needs an EMPTY fake home; it
# refuses otherwise and runs its own sidecar on 18772.
CFFIXED_USER_HOME=$(mktemp -d) "$(swift build --show-bin-path)/Yap" --firstrun
# Render the menu (both halves) and every Settings pane, light + dark, to PNGs.
# Uses sample history, never yours; titled windows need Screen Recording for the
# terminal, else they fall back to an offscreen draw without window chrome.
# It opens every Settings pane ON SCREEN and takes focus from whatever Lino is
# doing: run it only when the change touches the menu or a Settings pane, never
# to look at one small view (Lino, 2026-10-23).
"$(swift build --show-bin-path)/Yap" --uishot /tmp/yap-ui
# For the README screenshot (docs/yap-ui.png): the Settings panes at double size,
# then `python3 scripts/make_readme_art.py /tmp/yap-ui` from the repository root.
"$(swift build --show-bin-path)/Yap" --uishot /tmp/yap-ui --2x --only settings-voice-pocket,menu-ears,hud
# The rest runs from the repository root.
cd ..
# Can the dictation HUD be dragged, including while the transcript grows, and
# does it come back where it was left without ever resting off screen? Posts
# real mouse events, so it runs from the SIGNED bundle through `open` (that is
# where the Accessibility grant lives) and takes the pointer for ~8s. --legacy
# is the pre-fix drag behaviour, the control that must fail.
bash scripts/build_app.sh && open -n -W dist/Yap.app --stdout /tmp/hudtest.txt --args --hudtest [--legacy]; cat /tmp/hudtest.txt
# Does the menu's Read button, in Clipboard capture, read the app behind Yap?
# Opens a scratch file in TextEdit, clicks a Yap window to bring Yap forward, then
# runs the clipboard capture. Signed bundle through `open`, needs an unlocked
# screen, takes the keyboard for a few seconds. --legacy is the control.
bash scripts/build_app.sh && open -n -W dist/Yap.app --stdout /tmp/readbutton.txt --args --readbuttontest [--legacy]; cat /tmp/readbutton.txt
# In an app where ⌘C copies nothing (Claude Code fullscreen; TextEdit stands in),
# is a fresh clipboard read without the doomed ⌘C, does one working ⌘C clear the
# app's record, and does the refusal notice show without taking focus? Same
# launch rules as above. --legacy is the control.
bash scripts/build_app.sh && open -n -W dist/Yap.app --stdout /tmp/capturetest.txt --args --capturetest [--legacy]; cat /tmp/capturetest.txt

# security gate (CI runs it on every PR: .github/workflows/security.yml)
bash scripts/audit-deps.sh && bash scripts/audit-code.sh

# install the hash-locked backend test tools into the development venv
(cd backend && "$HOME/Library/Application Support/Yap/venv/bin/python" -m pip install --require-hashes -r requirements-test.txt)
# backend robustness suite — fast set (every code path, one cheap case each)
(cd backend && "$HOME/Library/Application Support/Yap/venv/bin/python" -m pytest tests/ -q)
# ...and the full net, incl. scale synthesis + Pocket/torch + CoreML (minutes, pegs the CPU)
(cd backend && "$HOME/Library/Application Support/Yap/venv/bin/python" -m pytest tests/ -q --runslow)

# package a release DMG
bash scripts/make_dmg.sh        # -> dist/Yap-<version>.dmg
```

The pytest suite (`backend/tests/test_tts.py`) is the robustness net: short /
long (the README twice) / huge-single-paragraph / unicode+emoji / code /
URLs / punctuation-only / multi-voice / WAV export / provider load. Synthesis
tests skip automatically if model files are absent.

**The heaviest cases are marked `slow` and are OFF by default.** The default set
covers the pure logic, single- and multi-chunk Kokoro synthesis, WAV export and
the stream contract. It does **not** touch the Pocket engine, the CoreML
provider, or the non-English voice families — `--runslow` is the only thing that
runs those, so treat a green default run as silence about them, not a pass. Run
it before cutting a release, and whenever you touch synthesis, chunking, the
Pocket engine or the provider path. Which cases, and why each:
`backend/conftest.py`.

**The slow set shares this Mac with Lino's other work** (Lino, 2026-12-29: a release's
runs held it for most of an hour). Check `uptime` first and wait if the load is well
past the core count: a busy Mac also fails the timing checks. Run it once, alone, with
`nice -n 19`, never beside another suite, and keep the log so a failure never needs a
second run to name it.

What "validated" means here, in order of confidence:

1. `swift build` (and `-c release`) compiles clean — no warnings.
2. `--selftest` prints `ALL PASS` (covers the cleanup pipeline + profiles).
3. Backend endpoints answer: `curl localhost:8766/health` reports
   `model_loaded: true`; `/synthesize` streams non-empty PCM; `?format=wav`
   produces a playable file (`ffprobe` the duration).
4. The bundled app cold-starts: wipe the venv, launch `/Applications/Yap.app`,
   confirm it spawns its backend and `/health` goes green.

**Audio output and GUI interactions (hotkey, capture, the Settings window) can't
be verified headlessly.** State that plainly in any summary — don't claim a
read-aloud works end to end when only the byte path was checked. Capture needs
Accessibility permission and a real focused app; audio needs an output device.

**`--disable-keychain`, always.** SwiftPM looks for a github.com login in the
keychain before it downloads a binary package, which raises a macOS box asking for
the login password and hangs the build until someone answers. No package here needs
a login. If the box appears, the answer is Deny.

**Never run a probe from `/Applications/Yap.app` or `dist/Yap.app`** unless its entry
above says to (`--hudtest`, `--readbuttontest`, `--capturetest`). A bundled app
writes the owner's real settings. The ones that change settings now refuse; an older
installed build does not, so it is no control for them either.
