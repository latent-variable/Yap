<div align="center">

<img src="docs/yap-hero.svg" width="100%" alt="A person tells a robot: Fix the login bug and test it. The words are typed as they speak. The robot answers aloud: Done. All the tests pass. Between them, the sound wave settles into Yap's Y.">

<h1><img src="docs/yap-icon.png" width="44" align="absmiddle" alt=""> Yap</h1>

**Talk to your Mac. It talks back.**

Press a shortcut and talk: your words type themselves wherever the cursor is. Highlight anything and hear it read aloud in a natural voice. Give your AI agents the same voice and ears. All of it runs on your Mac, free and open source.

[Install](#install) · [How you use it](#how-you-use-it) · [Agents](#give-your-agents-a-voice) · [Privacy](#privacy)

https://github.com/user-attachments/assets/88ef1dcb-6712-4936-8fbe-baef4f6c93d6

</div>

## Install

```bash
brew install --cask latent-variable/tap/yap
```

Or grab `Yap-*.dmg` from [Releases](https://github.com/latent-variable/Yap/releases), drag it to Applications, and run `xattr -cr /Applications/Yap.app` once (it's open source, not notarized). Or build it: `git clone https://github.com/latent-variable/Yap.git && cd Yap && bash scripts/build_app.sh && open dist/Yap.app`.

First launch: Yap downloads the Kokoro voice (~340 MB) on its own; grant Microphone and Accessibility when asked. macOS 27.3 calls the second one **System & App Protection Override** and shows a strong warning: [here is why](#why-macos-warns-you-about-yap). The app bundles its own Python, so there is nothing else to install.

## How you use it

<p align="center"><img src="docs/yap-how.svg" width="640" alt="Ears: talk and Yap types it. Voice: highlight text and Yap reads it aloud."></p>

| | Press | What happens |
|---|---|---|
| **Ears** | **⌘⇧D**, talk, **⌘⇧D** | A live preview floats while you talk. The accurate transcript is pasted at your cursor, in any app. |
| **Voice** | Select text, **⌘⇧R** | It reads aloud as it synthesizes. Pause, stop and change speed from the menu bar. |
| **Services** | Right-click ▸ **Read with Yap** | Same as Voice, from any app's context menu. |

<p align="center"><img src="docs/yap-ui.png" width="100%" alt="Yap's Settings window on the Voices page, its menu-bar popover, and the small window that shows your words as you talk"></p>

Both shortcuts can be any chord, including a modifier-only one like ⌥⌘ held and released.

- **Dictation** runs NVIDIA Parakeet on the Apple Neural Engine: a fast streaming model for the live preview, an accurate one for the text it inserts. English, or 25 languages, detected as you speak. Your last 500 dictations are kept in Settings ▸ History, so a missed paste can be copied again.
- **Two voice engines.** Kokoro: 54 voices in 8 languages, instant, on CPU. Pocket TTS (optional): 26 more natural voices, and **voice cloning** from a 20-second clip.
- **Cleanup before it speaks.** Markdown, code blocks, citations and URLs are stripped so you hear the words, not the punctuation.

Yap is a free alternative to the dictation features of [Wispr Flow Pro](https://wisprflow.ai/pricing), [Superwhisper Pro](https://ai.superwhisper.com/) and [MacWhisper Pro](https://goodsnooze.gumroad.com/l/macwhisper), and it reads aloud too.

## Give your agents a voice

Coding with an agent is mostly typing prompts and reading long replies. Yap removes both:

1. **Talk your prompt** into Claude Code, Codex or Cursor with ⌘⇧D.
2. **Listen to the answer.** Paste the block below into your agent's `AGENTS.md` or `CLAUDE.md`. Every reply then ends with a short spoken summary; select it and press ⌘⇧R.

```md
## 🔊 Speak to me
End every reply longer than a line with a spoken block I will listen to through text-to-speech. Its header says whether I have to act:

- `## 🔊 Speak to me · no input needed`: where the work stands and when it will be done.
- `## 🔊 Speak to me · decision needed`: what you need from me, what I need to understand to decide, the options counted out in words with what each costs, and which you would pick. One ask per reply.

Inside the block: plain spoken sentences only. No markdown, code, tables, links or symbols, because a voice reads them out literally. Spell out numbers and flags in words. Skip the block when the task asks for an exact machine format, like JSON, a diff or a commit message.
```

The same block, plus a simpler version, is in **Settings ▸ Agents** with a Copy button and a spoken example.

<p align="center"><img src="docs/speak-to-me.png" width="820" alt="The end of an agent's reply: a Speak to me section that asks for one decision, highlighted as Yap reads it aloud"></p>

### Let agents speak and listen on their own

Yap also answers a small local API, so an agent, a script or a desktop companion can use the same voice and ears without you pressing anything:

```bash
ln -s /Applications/Yap.app/Contents/Resources/bin/yap /usr/local/bin/yap   # once
yap say "The build finished and all tests pass."
yap listen          # opens dictation, prints what you said
```

It is HTTP over a private socket in `~/Library/Application Support/Yap`, so no web page and no other user can reach it. Listening is off until you turn it on in **Settings ▸ Agents**, because it lets a program you run use Yap's microphone; the dictation window always shows while it listens. Every endpoint, with curl and Python examples: [docs/AGENT-API.md](docs/AGENT-API.md).

## Privacy

Everything runs on your Mac: no account, no telemetry, and your audio and text never leave it. **Microphone** feeds dictation, and only while you dictate.

Yap goes online only to download models (the Kokoro voice on first launch, the dictation pair at launch while Dictation is on, Pocket's files when it loads, and anything you start in Settings) and for automatic update checks at launch, throttled to at most once per 24 hours, that you can turn off. The full list is in [docs/PRIVACY.md](docs/PRIVACY.md).

### Why macOS warns you about Yap

From 27.3, macOS says Yap can "control your entire Mac and all apps" and keeps an icon in the menu bar. That describes the most any app with this permission could do. macOS has one permission for all of it, and Yap needs it for three things:

- **Copy the text you selected**, in any app, when you press the shortcut.
- **Paste what you dictated** at your cursor.
- **Notice a shortcut with no letter in it**, like ⌥⌘.

It does not record what you type or look at your screen. To give it less, pick **Choose Apps** when you allow it. To give it nothing, set **Read source** to Clipboard: copy before you press the shortcut, and paste your dictation yourself. That needs a shortcut with a letter in it, like ⌘⇧R. Turning off **Live Activity** (the ⓘ beside Yap in that list) shrinks the blue menu bar icon to a small plain one; Apple has no switch to remove it.

**Don't take my word for it.** Paste this into your coding agent:

```text
Read the source at https://github.com/latent-variable/Yap and tell me what the app does with the macOS Accessibility permission (System & App Protection Override): what it reads and when, which keys it presses, what it saves on my Mac, and what it sends over the network. Show me the lines. Don't take the README's word for it.
```

If it holds up, a ⭐ helps.

> In terminals like iTerm, which don't expose their selection, **Auto** read source falls back to your clipboard. Highlighting there replaces what you'd copied, and pressing Read with nothing selected speaks the clipboard. Want strict selection only? Set **Read source** to Selected text.

## How it's built

```
SwiftUI menu-bar app ──HTTP──> local FastAPI sidecar ──┬─ Kokoro (ONNX, CPU)
  hotkeys · capture · cleanup · player                 └─ Pocket TTS (PyTorch, CPU)
  mic ──> FluidAudio · Parakeet (CoreML, Apple Neural Engine)   ← dictation, in-app
```

The voice runs in a local Python sidecar on `127.0.0.1`; dictation runs inside the app. Module map: [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md).

```bash
bash scripts/build_app.sh && open dist/Yap.app                               # build + run
(cd app && swift build --disable-keychain && "$(swift build --show-bin-path)/Yap" --selftest)   # Swift tests
(cd backend && "$HOME/Library/Application Support/Yap/venv/bin/python" -m pip install --require-hashes -r requirements-test.txt)
(cd backend && "$HOME/Library/Application Support/Yap/venv/bin/python" -m pytest tests/ -q)
```

## License

MIT. Kokoro weights Apache-2.0 (hexgrad/Kokoro-82M). Pocket TTS by [Kyutai](https://github.com/kyutai-labs/pocket-tts), CC-BY-4.0; Yap serves a byte-identical mirror of the cloning weights so no account is needed. Starter voices from CMU ARCTIC. Dictation uses [FluidAudio](https://github.com/FluidInference/FluidAudio) (Apache-2.0) running NVIDIA Parakeet. Clone only voices you have rights to.
