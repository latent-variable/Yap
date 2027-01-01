# Capture, full detail

Moved verbatim from `AGENTS.md`; the rules it summarises stay in `AGENTS.md`.

Default capture mode is **clipboard**, not Accessibility — AX selected-text is
inconsistent across apps. The clipboard path saves the pasteboard, sends ⌘C
(retried up to 3× with modifiers re-cleared, ~8ms key-hold — a single synthetic
Copy is unreliable), and **only accepts text if `changeCount` actually
advanced**, then restores the original clipboard. One deliberate exception: in an
app where ⌘C seems never to work (three misses, or five in a row since it did; Auto
and the menu's play button only), a copy that lands during the ⌘C is kept, because
it is most likely the app's own late copy of the highlight. Why, and what it costs:
`docs/ARCHITECTURE.md`, *Read pipeline*. It must never return the
pre-existing clipboard on a failed copy — that's what made Yap "read text I
didn't select." `--selftest` covers the clipboard restore.

**From macOS 27.3 the grant can cover some apps and not others.** `AXIsProcessTrusted`
then still says yes, so anything about to touch an app asks `Permissions.allowed(in:)`.
In a refused app a capture sends no ⌘C (it would also count as "⌘C never works here")
and a dictation stays on the clipboard. `--capturetest` covers both.

**`readSource` has three modes** (`Prefs.ReadSource`): `selection` (AX + ⌘C
only, strict — keeps the no-stale-clipboard invariant), `clipboard` (reads the
current clipboard directly, the no-Accessibility path), and **`auto`** (try the
live selection, and if it comes back empty fall back to reading the clipboard).
Auto exists for apps that expose **no** AX selection **and** block the synthetic
⌘C — **iTerm and other terminals**. Retries can't help there (the Copy never
lands), but iTerm's copy-on-select means the selection is already on the
clipboard, so the fallback reads it. Tradeoff, documented in the UI + PRIVACY:
in Auto, a read with nothing selected can speak a stale clipboard. `auto` and
`selection` both need Accessibility; only `clipboard` needs none. These modes
govern the **hotkey**. The menu's play button is a deliberate press, so it reads
the selection (when Accessibility allows), else the clipboard, in every mode, and never refuses a repeat
(`triggerRead(forced:)`; Lino, 2026-10-23).

**In Auto, a ⌘C that never works in an app is skipped only for a fresh copy
(waiting, or landing within a moment)** (Claude Code fullscreen), and **a refused read press shows a
`Notice` that must never take focus.** Rules and why: `docs/ARCHITECTURE.md`,
*Read pipeline*. Test: `--capturetest`.
