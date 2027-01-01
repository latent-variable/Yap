import Foundation
import FluidAudio
import AVFoundation
import AppKit
import Carbon.HIToolbox

/// Headless validation of the pure logic (preprocessing). Run with `--selftest`.
enum Selftest {
    static func run() -> Never {
        var failures = 0
        func check(_ name: String, _ got: String, contains needles: [String], absent: [String] = []) {
            var ok = true
            for n in needles where !got.contains(n) { ok = false; print("  ✗ \(name): missing «\(n)»") }
            for a in absent where got.contains(a) { ok = false; print("  ✗ \(name): should not contain «\(a)»") }
            if ok { print("  ✓ \(name)") } else { failures += 1; print("    got: \(got.replacingOccurrences(of: "\n", with: "⏎"))") }
        }

        print("Settings sidebar reaches every pane")
        // A pane whose case is in no sidebar group compiles, has a title and an
        // icon, and can never be opened. Every case must sit in exactly one group.
        let grouped = SettingsTab.groups.flatMap(\.tabs)
        let missing = SettingsTab.allCases.filter { t in !grouped.contains(t) }
        let doubled = SettingsTab.allCases.filter { t in grouped.filter { $0 == t }.count > 1 }
        if missing.isEmpty && doubled.isEmpty {
            print("  ✓ \(SettingsTab.allCases.count) panes, each in one group")
        } else {
            failures += 1
            print("  ✗ not in the sidebar: \(missing.map(\.title)); listed twice: \(doubled.map(\.title))")
        }

        print("The app icon and the app draw the same mark")
        // The icon script runs alone, so it carries its own copy of the bars. Only a
        // source checkout has the script; the installed app skips this.
        let iconScript = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appending(path: "../../../scripts/make_icon.swift")
        if let script = try? String(contentsOf: iconScript, encoding: .utf8) {
            let bars = MarkBars.y.map { String(format: "(%.2f, %.2f)", $0.top, $0.bottom) }.joined(separator: ", ")
            if script.contains("[\(bars)]"), script.contains("barWidth: CGFloat = \(MarkBars.width)") {
                print("  ✓ same bars")
            } else {
                failures += 1
                print("  ✗ scripts/make_icon.swift no longer matches MarkBars")
            }
        }

        print("Preprocess — Markdown profile")
        let md = "## Title\n\nSee **bold** and [link](https://x.com) plus `code`.\n- one\n- two"
        let mdOut = Preprocess.clean(md, options: Preprocess.options(for: .markdown), custom: [])
        check("strip heading", mdOut, contains: ["Title"], absent: ["##"])
        check("strip bold", mdOut, contains: ["bold"], absent: ["**"])
        check("link to text", mdOut, contains: ["link"], absent: ["https://x.com", "]("])
        check("strip backticks", mdOut, contains: ["code"], absent: ["`"])
        check("bullets removed", mdOut, contains: ["one", "two"], absent: ["- one"])

        print("Preprocess — LLM profile (citations + code)")
        let llm = "Answer [1] with detail [2, 3] and more [9, 10, 11].\n\n```\nrm -rf /\n```\n\nDone."
        let llmOut = Preprocess.clean(llm, options: Preprocess.options(for: .llm), custom: [])
        check("drop list citations", llmOut, contains: ["Answer", "Done"],
              absent: ["[1]", "[2, 3]", "[9, 10, 11]", "[", "]"])
        check("skip code block", llmOut, contains: ["Answer"], absent: ["rm -rf"])

        print("Preprocess — citations dropped in general profile too")
        let paper = "We show [1, 2] that the method [9, 10, 11] works [14]. Range [1-3] holds; see [5; 6]."
        let paperOut = Preprocess.clean(paper, options: Preprocess.options(for: .general), custom: [])
        // Also asserts no stranded gap before punctuation (leading space eaten).
        check("general drops numeric citations", paperOut,
              contains: ["We show that the method works.", "Range holds; see."],
              absent: ["[1, 2]", "[9, 10, 11]", "[14]", "[1-3]", "[5; 6]", "works .", "see ."])
        check("general keeps non-numeric brackets",
              Preprocess.clean("Add a [TODO] note here.", options: Preprocess.options(for: .general), custom: []),
              contains: ["[TODO]"])
        // Identifier subscripts must survive — the rule only fires after whitespace
        // or line start, never glued to a word like array[1].
        check("general keeps identifier subscripts",
              Preprocess.clean("total = array[1] + x[0] here", options: Preprocess.options(for: .general), custom: []),
              contains: ["array[1]", "x[0]"])
        // A run of separate citations collapses without stranding stacked commas.
        check("general collapses consecutive citations cleanly",
              Preprocess.clean("See [1], [2], and [3]. Also [4], [5] here.", options: Preprocess.options(for: .general), custom: []),
              contains: ["See, and.", "Also here."], absent: [",,", ", ,", "[1]", "[5]"])
        // Double space before a citation (a PDF-to-text artifact) must not leave a
        // stranded gap before the period — the anchor eats the whole space run.
        check("general handles double-space before citation",
              Preprocess.clean("works  [14]. next  [1, 2]!", options: Preprocess.options(for: .general), custom: []),
              contains: ["works. next!"], absent: ["works .", "works  ", "next !"])

        print("Preprocess — underscores inside identifiers survive emphasis cleanup")
        // #161: the italic rule paired the underscores of one identifier and glued
        // its words ("user_name_field" was read as "usernamefield").
        let idents = "call get_user_name() then set_max_len() on user_name_field"
        check("general keeps multi-underscore identifiers",
              Preprocess.clean(idents, options: Preprocess.options(for: .general), custom: []),
              contains: ["get_user_name()", "set_max_len()", "user_name_field"])
        check("code spaces multi-underscore identifiers",
              Preprocess.clean(idents, options: Preprocess.options(for: .code), custom: []),
              contains: ["get user name()", "set max len()", "user name field"],
              absent: ["getusername", "usernamefield"])
        check("emphasis still stripped at word edges",
              Preprocess.clean("this is _really_ key, __bold__ too, *star* and **both**.",
                               options: Preprocess.options(for: .general), custom: []),
              contains: ["this is really key, bold too, star and both."], absent: ["_", "*"])

        print("Preprocess — Code profile (prompts + identifiers)")
        let code = "$ runTask\nthe user_name field"
        let codeOut = Preprocess.clean(code, options: Preprocess.options(for: .code), custom: [])
        check("strip prompt", codeOut, contains: ["run"], absent: ["$ "])
        check("space identifiers", codeOut, contains: ["run Task", "user name"])

        print("Preprocess — custom rule")
        let rule = CleanRule(name: "t", pattern: "foo", replacement: "bar", enabled: true)
        let custom = Preprocess.clean("a foo b", options: Preprocess.options(for: .general), custom: [rule])
        check("custom regex", custom, contains: ["a bar b"], absent: ["foo"])

        print("Preprocess — general normalizes quotes/whitespace")
        let gen = Preprocess.clean("“hi”   there\n\n\n\nbye", options: Preprocess.options(for: .general), custom: [])
        check("normalize quotes", gen, contains: ["\"hi\""], absent: ["“"])
        check("collapse spaces", gen, contains: ["hi\" there"])

        print("Preprocess — strip emoji + decorative symbols (all profiles)")
        let sym = Preprocess.clean("Speak to me 🔊 now ✅", options: Preprocess.options(for: .general), custom: [])
        check("drop emoji", sym, contains: ["Speak to me", "now"], absent: ["🔊", "✅"])
        let box = Preprocess.clean("Header\n────────────────\nBody █ ▶ ⭐ ⌘ item", options: Preprocess.options(for: .general), custom: [])
        check("drop box-drawing + shapes", box, contains: ["Header", "Body", "item"],
              absent: ["─", "█", "▶", "⭐", "⌘"])
        // A separator-only line must vanish, NOT become a blank-line paragraph break
        // (server.py would pause on it). Header and Body end up adjacent.
        check("separator line leaves no blank paragraph", box, contains: ["Header\nBody"], absent: ["Header\n\n"])
        // But a genuinely blank line in the input is preserved as a paragraph break.
        check("keep intentional blank line", Preprocess.clean("Para one ✅\n\nPara two", options: Preprocess.options(for: .general), custom: []),
              contains: ["Para one\n\nPara two"])
        // ZWJ/skin-tone compound emoji removed whole, no orphaned glue left behind.
        check("drop compound emoji", Preprocess.clean("team 👨‍👩‍👧 done", options: Preprocess.options(for: .general), custom: []),
              contains: ["team", "done"], absent: ["👨", "👧", "\u{200D}"])
        // Subdivision flags carry trailing Unicode tag scalars — the whole run must go.
        check("drop subdivision flag", Preprocess.clean("flag 🏴󠁧󠁢󠁳󠁣󠁴󠁿 done", options: Preprocess.options(for: .general), custom: []),
              contains: ["flag", "done"], absent: ["🏴", "\u{E0067}", "\u{E007F}"])
        // Each stripped glyph becomes a space, so words on either side never fuse.
        check("no word-gluing", Preprocess.clean("word🔊word", options: Preprocess.options(for: .general), custom: []),
              contains: ["word word"], absent: ["wordword"])
        // Keycap emoji: the ASCII base (1 # *) is PRESERVED so numbered lists/choices are
        // still spoken; only the emoji combining marks (VS16, U+20E3) are stripped.
        check("keep keycap base, drop combiners", Preprocess.clean("press 1️⃣ or #️⃣ now", options: Preprocess.options(for: .general), custom: []),
              contains: ["press 1 or # now"], absent: ["1️⃣", "#️⃣"])
        // Prose arrows (U+2190–21FF) and ordinary punctuation survive — they carry meaning.
        check("keep prose arrows + text", Preprocess.clean("A → B, 50% off", options: Preprocess.options(for: .general), custom: []),
              contains: ["A → B", "50% off"])
        // Math delimiters in the Misc-Technical block stay; only its clock/media emoji go.
        check("keep math delimiters, drop clock emoji",
              Preprocess.clean("f(x) = ⌈x⌉ ⌊y⌋ ⟂ done ⏳", options: Preprocess.options(for: .general), custom: []),
              contains: ["⌈x⌉", "⌊y⌋", "⟂", "done"], absent: ["⏳"])

        print("Fillers — strip disfluencies, keep meaningful words")
        check("remove um/uh", Fillers.clean("so um I uh think"), contains: ["so I think"], absent: ["um", "uh"])
        check("runs + caps", Fillers.clean("Well Ummm yeah UH okay"), contains: ["Well yeah okay"], absent: ["Ummm", "UH"])
        check("keep 'like'/'well'", Fillers.clean("I like it well enough"), contains: ["I like it well enough"])
        check("tidy punctuation", Fillers.clean("wait , um, now"), contains: ["wait, now"], absent: ["um"])
        check("recapitalize after leading filler", Fillers.clean("Um, we should go"),
              contains: ["We should go"], absent: ["we should go"])
        check("recapitalize past leading space", Fillers.clean(" Um, we should go"),
              contains: ["We should go"])

        print("HotKeyCombo — modifier-only chord classification")
        func checkBool(_ name: String, _ got: Bool, _ want: Bool) {
            if got == want { print("  ✓ \(name)") }
            else { failures += 1; print("  ✗ \(name): got \(got) want \(want)") }
        }
        // ⌥⌘ (two modifiers, no key) is a valid modifier-only chord.
        checkBool("two-mod chord valid",
                  HotKeyCombo(keyCode: 0, modifiers: UInt32(optionKey | cmdKey)).isModifierOnly, true)
        // A single modifier alone must NOT qualify (would fire on every ⌘ press).
        checkBool("single mod rejected",
                  HotKeyCombo(keyCode: 0, modifiers: UInt32(cmdKey)).isModifierOnly, false)
        // A normal key chord (⌘⇧R) is not modifier-only.
        checkBool("key chord not modifier-only",
                  HotKeyCombo.defaultCombo.isModifierOnly, false)
        // Three modifiers also valid.
        checkBool("three-mod chord valid",
                  HotKeyCombo(keyCode: 0, modifiers: UInt32(controlKey | optionKey | cmdKey)).isModifierOnly, true)
        check("describe modifier-only", KeyName.describe(HotKeyCombo(keyCode: 0, modifiers: UInt32(optionKey | cmdKey))),
              contains: ["⌥", "⌘"])
        check("describe unset", KeyName.describe(HotKeyCombo(keyCode: 0, modifiers: 0)), contains: ["Unset"])

        print("TranscriptStitch — live tail onto accurate head")
        func checkEq(_ name: String, _ got: String, _ want: String) {
            if got == want { print("  ✓ \(name)") }
            else { failures += 1; print("  ✗ \(name): got «\(got)» want «\(want)»") }
        }
        checkEq("empty refined -> partial",
                TranscriptStitch.merge(refined: "", partial: "hello there"), "hello there")
        checkEq("empty partial -> refined",
                TranscriptStitch.merge(refined: "Hello there.", partial: ""), "Hello there.")
        // Refined's tail anchors in partial; only the words past it are appended.
        checkEq("anchor appends live tail",
                TranscriptStitch.merge(refined: "The quick brown", partial: "the quick brown fox jumps"),
                "The quick brown fox jumps")
        // Anchor matches across casing + punctuation differences between models.
        checkEq("anchor ignores case/punctuation",
                TranscriptStitch.merge(refined: "Hello, world.", partial: "hello world today"),
                "Hello, world. today")
        // Partial caught up to refined — nothing new to append.
        checkEq("no new words keeps refined",
                TranscriptStitch.merge(refined: "all done here", partial: "all done here"),
                "all done here")
        // No anchor match (disjoint) — fall back to word-count stitch.
        checkEq("count fallback when no anchor",
                TranscriptStitch.merge(refined: "alpha", partial: "alpha beta gamma"),
                "alpha beta gamma")
        // Trailing punctuation-only token (empty anchor) must not mis-anchor —
        // falls back to count and still appends the new tail word.
        checkEq("punctuation-only anchor falls back to count",
                TranscriptStitch.merge(refined: "one two .", partial: "one two . three"),
                "one two . three")

        print("Permission — its name, and access to some apps only (macOS 27.3)")
        do {
            checkEq("macOS 26 calls it", Permissions.name(major: 26, perApp: false), "Accessibility")
            checkEq("macOS 27.0 calls it", Permissions.name(major: 27, perApp: false), "Device Control and Data Access")
            checkEq("macOS 27.3 calls it", Permissions.name(major: 27, perApp: true), "System & App Protection Override")
            checkEq("not granted", "\(Permissions.access(trusted: false, all: true))", "none")
            checkEq("granted for some apps", "\(Permissions.access(trusted: true, all: false))", "someApps")
            checkEq("granted for all", "\(Permissions.access(trusted: true, all: true))", "all")
            checkEq("granted, before 27.3", "\(Permissions.access(trusted: true, all: nil))", "all")
            checkEq("copied, this app is not allowed", DictationController.copiedNote(app: "Notes", anyApp: true),
                    "Copied. Yap isn't allowed in Notes. Press ⌘V to paste.")
            let hud = DictationHUD.message(DictationController.copiedNote(app: "Notes", anyApp: true))
            checkEq("the window says it once", "\(hud.title) | \(hud.body)", "Copied | Yap isn't allowed in Notes. Press ⌘V to paste.")
        }

        print("Read press — the menu button reads the clipboard, again and again")
        do {
            func fb(_ src: ReadSource, _ forced: Bool) -> String { AppState.fallsBackToClipboard(src, forced: forced) ? "clipboard" : "nothing" }
            checkEq("menu press, Selected text, nothing selected", fb(.selection, true), "clipboard")
            checkEq("hotkey, Selected text, nothing selected", fb(.selection, false), "nothing")
            checkEq("hotkey, Auto, nothing selected", fb(.auto, false), "clipboard")
            checkEq("menu press, Auto, nothing selected", fb(.auto, true), "clipboard")
            func sel(_ src: ReadSource, _ forced: Bool, _ ax: Bool) -> String { AppState.capturesSelection(src, forced: forced, axTrusted: ax) ? "selection" : "clipboard" }
            checkEq("menu press, Clipboard source, Accessibility on: selection first", sel(.clipboard, true, true), "selection")
            checkEq("menu press, Clipboard source, no Accessibility: clipboard", sel(.clipboard, true, false), "clipboard")
            checkEq("hotkey, Clipboard source: clipboard only", sel(.clipboard, false, true), "clipboard")
            checkEq("hotkey, Selected text: selection", sel(.selection, false, true), "selection")
            checkEq("menu press, Clipboard source falls back", fb(.clipboard, true), "clipboard")
            func rep(_ forced: Bool, _ playing: Bool, _ same: Bool, _ since: Double?) -> String {
                AppState.refusesRepeat(forced: forced, wasPlaying: playing, sameAsLast: same, secondsSinceWarning: since) ? "refuse" : "read"
            }
            checkEq("menu press reads the same text again", rep(true, false, true, nil), "read")
            checkEq("menu press right after a warning reads", rep(true, false, true, 10), "read")
            checkEq("hotkey repeat is refused", rep(false, false, true, nil), "refuse")
            checkEq("hotkey repeat within 4s of the warning reads", rep(false, false, true, 1), "read")
            checkEq("hotkey repeat 4s after the warning is refused again", rep(false, false, true, 4), "refuse")
            checkEq("hotkey with new text reads", rep(false, false, false, nil), "read")
            checkEq("hotkey while playing is not refused here", rep(false, true, true, nil), "read")
        }

        print("Capture — skip a ⌘C that never works in an app")
        do {
            typealias R = TextCapture.CopyRecord
            func skip(_ r: R?, _ changed: Bool?) -> String { TextCapture.shouldSkipCopy(r, clipboardChanged: changed) ? "skip" : "copy" }
            var claude: R? = nil
            for _ in 0..<2 { claude = TextCapture.noting(claude, worked: false) }
            checkEq("two misses are not enough", skip(claude, true), "copy")
            claude = TextCapture.noting(claude, worked: false)
            checkEq("three misses and a fresh clipboard skip", skip(claude, true), "skip")
            checkEq("an unchanged clipboard still tries ⌘C", skip(claude, false), "copy")
            checkEq("an unknown clipboard still tries ⌘C", skip(claude, nil), "copy")
            checkEq("an app never tried is not skipped", skip(nil, true), "copy")
            var learnedWrong = claude
            learnedWrong = TextCapture.noting(learnedWrong, worked: true)
            for _ in 0..<4 { learnedWrong = TextCapture.noting(learnedWrong, worked: false) }
            checkEq("after a success four misses do not skip", skip(learnedWrong, true), "copy")
            checkEq("the fifth in a row does", skip(TextCapture.noting(learnedWrong, worked: false), true), "skip")
            checkEq("a success in between starts the count again",
                    skip(TextCapture.noting(TextCapture.noting(learnedWrong, worked: true), worked: false), true), "copy")
            func settles(_ r: R?, _ changed: Bool?) -> String { TextCapture.settlesFirst(r, clipboardChanged: changed) ? "wait" : "go" }
            checkEq("an app where ⌘C never works waits for its copy", settles(claude, false), "wait")
            checkEq("and waits for a newer one over a fresh copy", settles(claude, true), "wait")
            checkEq("the first press of a run does not wait", settles(claude, nil), "go")
            checkEq("an app never tried does not wait", settles(nil, false), "go")
            checkEq("one miss is enough to wait", settles(TextCapture.noting(nil, worked: false), true), "wait")
            checkEq("an app where ⌘C worked does not wait", settles(learnedWrong, false), "go")
        }

        print("HUD placement — a remembered spot never leaves the screen")
        let mainScreen = CGRect(x: 0, y: 0, width: 2560, height: 1400)
        let sideScreen = CGRect(x: -1080, y: 0, width: 1080, height: 1900)
        let bothScreens = [mainScreen, sideScreen]
        func placed(_ x: CGFloat, _ y: CGFloat, h: CGFloat = 74, on screens: [CGRect]) -> String {
            let o = HUDPlacement.onScreen(CGRect(x: x, y: y, width: 460, height: h), screens: screens)
            return "\(Int(o.x)),\(Int(o.y))"
        }
        checkEq("on screen stays put", placed(900, 300, on: bothScreens), "900,300")
        checkEq("past the right edge comes back", placed(2400, 300, on: bothScreens), "2100,300")
        checkEq("below the bottom comes back", placed(900, -50, on: bothScreens), "900,0")
        checkEq("tall panel near the top shifts down", placed(900, 1300, h: 322, on: bothScreens), "900,1078")
        checkEq("on the side screen stays there", placed(-800, 1700, on: bothScreens), "-800,1700")
        checkEq("straddling two screens goes to the one it is mostly on", placed(-100, 300, on: bothScreens), "0,300")
        checkEq("side screen gone: nearest edge of what is left", placed(-800, 1700, on: [mainScreen]), "0,1326")
        checkEq("far off every screen comes back", placed(90_000, -90_000, on: bothScreens), "2100,0")
        checkEq("no screens leaves it alone", placed(900, 300, on: []), "900,300")
        let homeSpot = HUDPlacement.home(size: CGSize(width: 460, height: 74), in: mainScreen)
        checkEq("home is bottom center", "\(Int(homeSpot.x)),\(Int(homeSpot.y))", "1050,120")

        print("Dictation final segment — finish the ending, retain the accurate head")
        let previewWords = "one two three four five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen".split(separator: " ")
        let timings = previewWords.enumerated().map { i, word in
            TokenTiming(token: " " + word, tokenId: i, startTime: Double(i) * 0.5,
                        endTime: Double(i) * 0.5 + 0.3, confidence: 1)
        }
        let previewText = previewWords.joined(separator: " ")
        let tailPlan = DictationTail.plan(text: previewText, timings: timings, covered: 10)
        checkBool("long preview has a timed final segment", tailPlan != nil, true)
        if let plan = tailPlan {
            checkBool("tail overlaps at least six seconds", plan.start <= 4, true)
            checkEq("decode corrects the ending and keeps the head",
                    plan.finish("five six seven eight nine ten eleven twelve thirteen fourteen fifteen sixteen seventeen.") ?? "",
                    previewText + " seventeen.")
            checkBool("uncertain seam requires full pass", plan.finish("unrelated words at the ending") == nil, true)
            checkBool("repeated seam requires full pass", plan.finish("six seven eight nine six seven eight ten") == nil, true)
            checkEq("the seam's phrase said again later is speech",
                    plan.finish("five six seven eight nine ten a b c d e f g h five six seven eight") ?? "",
                    previewText.replacingOccurrences(of: " eleven twelve thirteen fourteen fifteen sixteen", with: "") + " a b c d e f g h five six seven eight")
            checkBool("empty tail requires full pass", plan.finish("") == nil, true)
        }
        // A phrase the model skipped: speech with no words against it.
        func heard(_ text: String, at: Double, step: Double = 0.3) -> [DictationHoles.Word] {
            DictationHoles.words(text.split(separator: " ").enumerated().map {
                TokenTiming(token: " " + $0.element, tokenId: 0, startTime: at + Double($0.offset) * step,
                            endTime: at + Double($0.offset + 1) * step, confidence: 1) })
        }
        let holed = heard("one two three", at: 0) + heard("eight nine", at: 3)
        let loud = [Bool](repeating: true, count: 360)
        let holes = DictationHoles.find(holed, loud: loud)
        checkBool("speech with no words is one hole", holes.count == 1 && abs(holes[0].from - 0.9) < 0.01 && holes[0].to == 3, true)
        checkBool("silence with no words is none", DictationHoles.find(holed, loud: loud.indices.map { $0 < 90 || $0 >= 300 }).isEmpty, true)
        checkEq("the phrase goes in once, its neighbours not twice", DictationHoles.text(DictationHoles.fill(
            holed, hole: holes[0], with: heard("three four five six seven eight", at: 0.85, step: 0.35))),
            "one two three four five six seven eight nine")
        checkEq("hearing only the neighbours again changes nothing", DictationHoles.text(DictationHoles.fill(
            holed, hole: holes[0], with: heard("two three", at: 0.9))), "one two three eight nine")
        let stretched = DictationHoles.words([(" exp", 0.0, 0.2), ("edition", 2.5, 2.7), (" would", 2.7, 3.0)].map {
            TokenTiming(token: $0.0, tokenId: 0, startTime: $0.1, endTime: $0.2, confidence: 1) })
        checkBool("a word stretched over a skipped phrase hides no hole",
                  DictationHoles.find(stretched, loud: loud.prefix(300).map { $0 }).first?.to == 2.7, true)
        checkBool("crossed times are put in order", DictationHoles.inOrder(
            (heard("a", at: 1) + heard("b", at: 0.9)).flatMap(\.tokens)).map(\.startTime) == [1, 1], true)
        // A long dictation: the head moves up, and a second move keeps the first.
        let h1 = DictationTail.advance(nil, text: previewText, timings: timings, covered: 10, keep: 6)
        checkEq("a head joins what comes after it", DictationTail.join(h1, h1!.anchor.joined(separator: " ") + " more") ?? "",
                (h1!.prefix + " " + h1!.anchor.joined(separator: " ") + " more").trimmingCharacters(in: .whitespaces))
        checkBool("no head is the text itself", DictationTail.join(nil, "all of it") == "all of it", true)
        checkBool("a head whose seam is gone does not join", DictationTail.join(h1, "something else entirely") == nil, true)
        let second = h1!.anchor + (1...20).map { "w\($0)" }
        let h2 = DictationTail.advance(h1, text: second.joined(separator: " "), timings: second.enumerated().map {
            TokenTiming(token: ($0.offset == 0 ? "" : " ") + $0.element, tokenId: 0, startTime: Double($0.offset) + 0.4,
                        endTime: Double($0.offset) + 0.9, confidence: 1) }, covered: 23, keep: 6)
        checkEq("two heads lose and repeat nothing", DictationTail.join(h2, (h2?.anchor ?? []).joined(separator: " ") + " end") ?? "",
                [h1!.prefix, second[..<16].joined(separator: " "), "end"].filter { !$0.isEmpty }.joined(separator: " "))
        checkBool("the second head starts later in the recording", (h2?.start ?? 0) > h1!.start, true)
        checkBool("short capture uses full final pass",
                  DictationTail.plan(text: previewText, timings: timings, covered: 5) == nil, true)
        checkBool("timing text mismatch uses full final pass",
                  DictationTail.plan(text: "wrong text", timings: timings, covered: 10) == nil, true)
        var invalidTimings = timings
        invalidTimings[4] = TokenTiming(token: " five", tokenId: 4, startTime: .nan, endTime: 3, confidence: 1)
        checkBool("invalid timing uses full final pass",
                  DictationTail.plan(text: previewText, timings: invalidTimings, covered: 10) == nil, true)

        // Audio slicing must keep the last frame across tap-buffer boundaries,
        // with both planar and interleaved stereo layouts.
        for interleaved in [false, true] {
            for common in [AVAudioCommonFormat.pcmFormatFloat32, .pcmFormatInt16] {
                let fmt = AVAudioFormat(commonFormat: common, sampleRate: 48_000,
                                        channels: 2, interleaved: interleaved)!
                var buffers: [AVAudioPCMBuffer] = []
                for base in [0, 10] {
                    let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 10)!
                    b.frameLength = 10
                    for f in 0..<10 {
                        for ch in 0..<2 {
                            let plane = interleaved ? 0 : ch
                            let index = interleaved ? f * 2 + ch : f
                            let value = (base + f) * 2 + ch
                            if let p = b.floatChannelData { p[plane][index] = Float(value) }
                            if let p = b.int16ChannelData { p[plane][index] = Int16(value) }
                        }
                    }
                    buffers.append(b)
                }
                let slice = BufferQueue.concat(buffers, from: 13)
                var matches = slice?.frameLength == 7
                if let slice {
                    for f in 0..<7 {
                        for ch in 0..<2 {
                            let plane = interleaved ? 0 : ch
                            let index = interleaved ? f * 2 + ch : f
                            let expected = (13 + f) * 2 + ch
                            if let p = slice.floatChannelData { matches = matches && p[plane][index] == Float(expected) }
                            if let p = slice.int16ChannelData { matches = matches && p[plane][index] == Int16(expected) }
                        }
                    }
                }
                checkBool("final audio slice keeps every sample (\(common), interleaved=\(interleaved))", matches, true)
                checkBool("slice past the recording is refused", BufferQueue.concat(buffers, from: 20) == nil, true)
                checkBool("negative slice is refused", BufferQueue.concat(buffers, from: -1) == nil, true)
            }
        }

        print("Probes — never on the owner's settings")
        checkBool("the real app refuses a probe that writes settings",
                  YapMain.refusedProbe(["Yap", "--apitest"], bundleID: "dev.latentvariable.yap") == "--apitest", true)
        checkBool("the bare executable runs it", YapMain.refusedProbe(["Yap", "--apitest"], bundleID: nil) == nil, true)
        checkBool("a normal launch is not a probe", YapMain.refusedProbe(["Yap"], bundleID: "dev.latentvariable.yap") == nil, true)

        print("Dictation measure — scoring")
        let sc = { (a: String, b: String) in DictationMeasure.score(said: DictationMeasure.words(a), got: DictationMeasure.words(b)) }
        checkBool("spelling of the same words is no error", sc("Mister Jones has 2 dogs", "Mr. Jones has two dogs.").errors == 0, true)
        checkBool("lost start", sc("one two three four", "three four").lostStart == 2, true)
        checkBool("lost end", sc("one two three four", "one two three").lostEnd == 1, true)
        checkBool("lost stretch in the middle", sc("a b c d e f g", "a b f g").lostMiddle == 3, true)
        checkBool("nothing heard is all lost, once", sc("one two", "") == .init(words: 2, missing: 2, lostStart: 2), true)
        checkBool("a wrong word is not a lost one", sc("a cat sat", "a hat sat") == .init(words: 3, wrong: 1), true)

        print("SpeechGate — scheduling accurate previews")
        // 10 ms windows at 48 kHz, as `pushCapped` logs them. -60 = room noise,
        // -20 = speech. Built from (dB, seconds) segments.
        let rate = 48_000.0
        func lv(_ segs: [(Float, Double)]) -> [SpeechGate.Level] {
            var out: [SpeechGate.Level] = []
            for (db, secs) in segs {
                for _ in 0..<Int((secs * 100).rounded()) { out.append(.init(endFrame: (out.count + 1) * 480, db: db)) }
            }
            return out
        }
        func at(_ secs: Double) -> Int { Int(secs * rate) }
        checkBool("pause trigger outlasts the edge margin", SpeechGate.pause > SpeechGate.edgeMargin, true)
        checkBool("too short to judge -> no threshold", SpeechGate.threshold(lv([(-60, 0.4), (-20, 0.2)])) == nil, true)
        checkBool("no speech/noise contrast -> no threshold", SpeechGate.threshold(lv([(-60, 3)])) == nil, true)
        let spoken = lv([(-60, 0.5), (-20, 3), (-60, 1)])
        if let threshold = SpeechGate.threshold(spoken) {
            checkBool("trailing silence can trigger preview", SpeechGate.silent(spoken, from: at(3.8), to: at(4.5), threshold: threshold), true)
            checkBool("speech prevents silence skip", SpeechGate.silent(spoken, from: at(3), to: at(3.5), threshold: threshold), false)
        } else { checkBool("speech and room noise have a threshold", false, true) }
        if let fmt = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1),
           let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 4800) {
            b.frameLength = 4800
            for i in 0..<4800 { b.floatChannelData![0][i] = sin(Float(i) * 0.1) }   // full-scale sine
            let sine = SpeechGate.windowDBs(b)
            checkBool("full-scale sine reads ~-3 dBFS in each of 10 windows",
                      sine.count == 10 && sine.allSatisfy { abs($0 + 3) < 0.5 }, true)
            memset(b.floatChannelData![0], 0, 4800 * 4)
            checkBool("digital silence reads far below any floor", SpeechGate.windowDBs(b).allSatisfy { $0 < -100 }, true)
        }

        print("Dictation — a model load must not reset an active session")
        // An engine switch is one click away in the menu bar AND in Settings, and
        // nothing disables it mid-dictation. A load that commits `state = .idle`
        // over a live session made stopAndTranscribe's `guard state == .listening`
        // fail, and the speech was dropped with no error shown.
        checkBool("listening is protected",
                  Dictation.loadMayWriteState(starting: false, state: .listening), false)
        checkBool("finishing capture is protected", Dictation.loadMayWriteState(starting: false, state: .finishing), false)
        let closedGate = DictationCaptureGate()
        var admitted = 0
        checkBool("capture accepts frames before close", closedGate.whileOpen { admitted += 1 }, true)
        closedGate.close()
        checkBool("capture rejects late frames after close", closedGate.whileOpen { admitted += 1 }, false)
        checkBool("late audio cannot enter the final recording", admitted == 1, true)
        let nextGate = DictationCaptureGate()
        checkBool("next session has independent admission", nextGate.whileOpen { admitted += 1 }, true)
        checkBool("old closure stays closed in the next session", closedGate.whileOpen { admitted += 1 }, false)
        let timedGate = DictationCaptureGate()
        timedGate.finish(until: .now.advanced(by: .seconds(60)))
        checkBool("finishing window still accepts audio", timedGate.whileOpen {}, true)
        timedGate.finish(until: .now.advanced(by: .seconds(-1)))
        checkBool("expired window rejects audio without actor wakeup", timedGate.whileOpen {}, false)
        checkBool("transcribing is protected",
                  Dictation.loadMayWriteState(starting: false, state: .transcribing), false)
        // The mic-permission window: state is still .idle but a session is coming
        // up, so `starting` alone must protect it.
        checkBool("permission window is protected",
                  Dictation.loadMayWriteState(starting: true, state: .idle), false)
        checkBool("starting outranks any state",
                  Dictation.loadMayWriteState(starting: true, state: .loadingModel), false)
        // With no session in flight a load owns the state, or the picker would
        // never show "loading" and a failed load could never surface its error.
        checkBool("idle is writable",
                  Dictation.loadMayWriteState(starting: false, state: .idle), true)
        checkBool("loadingModel is writable",
                  Dictation.loadMayWriteState(starting: false, state: .loadingModel), true)
        checkBool("error is writable",
                  Dictation.loadMayWriteState(starting: false, state: .error("x")), true)

        // Diagnostics says which chip runs a model, by share of the work.
        checkBool("the chip named is the one doing most of the work",
                  ComputeCheck.mainDevice(["CPU": 0.1, "Neural Engine": 99.9]) == .init(device: "Neural Engine", percent: 99), true)
        checkBool("a model still loading after a language switch is not ready",
                  Dictation.liveReady(modelReady: true, loaded: .english, chosen: .multilingual), false)
        checkBool("the chosen live model is ready once loaded",
                  Dictation.liveReady(modelReady: true, loaded: .english, chosen: .english), true)
        checkBool("no plan names no chip", ComputeCheck.mainDevice([:]) == nil, true)

        // The live model for other languages was an English-only one, so the preview was noise.
        checkBool("multilingual live words come from a multilingual model",
                  Dictation.EngineChoice.multilingual.makeLiveModel() is StreamingUnifiedAsrManager, true)
        checkBool("the language list names all 25",
                  Dictation.EngineChoice.languages.count == 25 && Dictation.EngineChoice.languages.contains("Spanish"), true)

        // The batch model must belong to the session's engine, not the live picker
        // selection. Switching multilingual→English mid-utterance loaded the English
        // batch model and ran it over Spanish audio; the garbage overrode the correct
        // live transcript, because a non-empty accurate pass always wins.
        checkBool("batch model matching the session is used",
                  Dictation.batchModelUsable(loaded: .multilingual, session: .multilingual), true)
        checkBool("batch model from a later engine switch is refused",
                  Dictation.batchModelUsable(loaded: .english, session: .multilingual), false)
        checkBool("no batch model loaded yet is refused",
                  Dictation.batchModelUsable(loaded: nil, session: .multilingual), false)
        checkBool("no session binding is refused",
                  Dictation.batchModelUsable(loaded: .english, session: nil), false)

        // Unified names words late; the seam and the read-aloud light need v2's times.
        let shifted = BatchEar.earlier([TokenTiming(token: " a", tokenId: 1, startTime: 0.1, endTime: 0.5, confidence: 1),
                                        TokenTiming(token: " b", tokenId: 2, startTime: 1.0, endTime: 1.5, confidence: 1)], by: 0.32)
        checkBool("late word times move earlier, never before the audio",
                  shifted[0].startTime == 0 && abs(shifted[1].startTime - 0.68) < 1e-9 && shifted.allSatisfy { $0.endTime >= $0.startTime }, true)

        print("AppMigration — recursive merge never strands files")
        do {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appending(path: "yap-migtest-\(UUID().uuidString)")
            let src = root.appending(path: "Parley")
            let dst = root.appending(path: "Yap")
            // src has a cloned voice; dst/hd-voices ALREADY exists but empty — the
            // exact trap a shallow per-child move would skip (silent data loss).
            try? fm.createDirectory(at: src.appending(path: "hd-voices"), withIntermediateDirectories: true)
            fm.createFile(atPath: src.appending(path: "hd-voices/Lino.wav").path, contents: Data("voice".utf8))
            fm.createFile(atPath: src.appending(path: "yap.log").path, contents: Data("log".utf8))
            try? fm.createDirectory(at: dst.appending(path: "hd-voices"), withIntermediateDirectories: true)
            AppMigration.merge(src, into: dst, fm: fm)
            if fm.fileExists(atPath: dst.appending(path: "hd-voices/Lino.wav").path) { print("  ✓ file merged into pre-existing dst subdir") }
            else { failures += 1; print("  ✗ file STRANDED — data loss") }
            if fm.fileExists(atPath: dst.appending(path: "yap.log").path) { print("  ✓ top-level file moved") }
            else { failures += 1; print("  ✗ top-level file not moved") }
            if !fm.fileExists(atPath: src.path) { print("  ✓ emptied source removed") }
            else { failures += 1; print("  ✗ source dir left behind") }
            try? fm.removeItem(at: root)
        }

        print("Clipboard — capture never permanently overwrites it")
        let pb = NSPasteboard.general
        // Save the user's real clipboard so the test itself isn't destructive.
        let userClipboard = pb.string(forType: .string)
        let sentinel = "yap-sentinel-\(UUID().uuidString)"
        pb.clearContents(); pb.setString(sentinel, forType: .string)
        // viaClipboard sends Cmd+C (no selection here), must restore sentinel.
        _ = TextCapture.viaClipboard()
        let after = pb.string(forType: .string) ?? ""
        if after == sentinel { print("  ✓ clipboard restored") }
        else { failures += 1; print("  ✗ clipboard NOT restored: got «\(after)»") }
        // Restore the user's original clipboard contents.
        pb.clearContents()
        if let userClipboard { pb.setString(userClipboard, forType: .string) }

        print("AudioPlayer — engine parks when idle (energy)")
        let ap = AudioPlayer()
        if ap.isEngineRunning { failures += 1; print("  ✗ engine running before any playback") }
        else { print("  ✓ engine idle before first playback") }
        try? ap.start(volume: 1, pitchCents: 0, rate: 1, cushionSeconds: 0.05)
        // With an output device the engine runs now; headless (no device) it may
        // not start — the park invariant below holds either way.
        print(ap.isEngineRunning ? "  ✓ engine runs during a playback session"
                                 : "  · engine didn't start (no output device) — park check still valid")
        ap.stop()
        if ap.isEngineRunning { failures += 1; print("  ✗ engine STILL running after stop — idle CPU drain") }
        else { print("  ✓ engine parked after stop") }
        try? ap.start(volume: 0, pitchCents: -300, rate: 1, effect: .heavyMachine, cushionSeconds: 0.05)
        checkBool("an effect is put on for its session", ap.currentEffect == .heavyMachine && ap.currentPitchCents == -300, true)
        try? ap.start(volume: 0, pitchCents: 0, rate: 1, cushionSeconds: 0.05)
        checkBool("...and off for the next, with the engine still running", ap.currentEffect == nil && ap.currentPitchCents == 0, true)
        ap.stop()
        checkBool("engine parked after an effect", ap.isEngineRunning, false)

        print("AudioPlayer — queued-seconds accounting (drives stream backpressure)")
        do {
            let bp = AudioPlayer()
            try? bp.start(volume: 1, pitchCents: 0, rate: 1, cushionSeconds: 0.05)
            checkBool("fresh session starts empty", bp.queuedSeconds == 0, true)
            // 24000 frames = 1s of int16 mono @ 24 kHz = 48000 bytes.
            bp.feed(Data(count: 48000))
            // feed() is async on the player queue; queuedSeconds syncs on the same
            // queue, so the read is ordered after the append — no sleep needed.
            checkBool("1s of PCM reads as ~1s queued", abs(bp.queuedSeconds - 1.0) < 0.01, true)
            bp.feed(Data(count: 48000 * 3))
            checkBool("queue accumulates across chunks", abs(bp.queuedSeconds - 4.0) < 0.01, true)
            // The gate stalls the reader above this; a queue that couldn't exceed
            // the cap would mean the backpressure branch is dead code.
            checkBool("queue can exceed the cap (gate has something to clamp)",
                      4.0 < AudioPlayer.maxQueuedSeconds, true)
            // An odd trailing byte is carried, not counted as a whole frame.
            bp.feed(Data(count: 1))
            checkBool("odd trailing byte doesn't inflate the count",
                      abs(bp.queuedSeconds - 4.0) < 0.01, true)
            bp.stop()
            checkBool("stop() clears the queue (gate sees an empty player)",
                      bp.queuedSeconds == 0, true)
        }

        print("History — cap keeps newest, drops overflow; entries round-trip")
        do {
            // capped() takes the first N (newest, since we prepend) and drops the rest.
            let many = (0..<10).map { HistoryEntry(kind: .spoken, text: "e\($0)") }
            let kept = HistoryStore.capped(many, cap: 3)
            checkBool("cap bounds count", kept.count == 3, true)
            checkBool("cap keeps newest (head)", kept.first?.text == "e0" && kept.last?.text == "e2", true)
            let under = HistoryStore.capped(many, cap: 50)
            checkBool("under cap is untouched", under.count == 10, true)
            // Codable round-trip preserves every field (persistence format).
            let e = HistoryEntry(kind: .dictated, text: "hello world", detail: "Notes")
            if let data = try? JSONEncoder().encode(e),
               let back = try? JSONDecoder().decode(HistoryEntry.self, from: data) {
                checkBool("entry round-trips", back == e, true)
            } else {
                failures += 1; print("  ✗ entry failed to encode/decode")
            }
            // Load-window merge: window entries lead; a cleared list drops restored;
            // a deleted id isn't resurrected by the restore.
            let id0 = UUID(uuidString: "00000000-0000-0000-0000-000000000000")!
            let id1 = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
            let win = [HistoryEntry(kind: .spoken, text: "new")]
            let old = [HistoryEntry(id: id0, kind: .spoken, text: "old1"),
                       HistoryEntry(id: id1, kind: .spoken, text: "old2")]
            let plain = HistoryStore.merged(window: win, restored: old, cleared: false, deleted: [])
            checkBool("merge keeps window ahead of restored",
                      plain.map(\.text) == ["new", "old1", "old2"], true)
            let cleared = HistoryStore.merged(window: win, restored: old, cleared: true, deleted: [])
            checkBool("merge honors a cleared list", cleared.map(\.text) == ["new"], true)
            let deleted = HistoryStore.merged(window: win, restored: old, cleared: false, deleted: [id0])
            checkBool("merge doesn't resurrect a deleted entry",
                      deleted.map(\.text) == ["new", "old2"], true)
        }

        print("AudioImport — a failed import never destroys the existing voice")
        do {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appending(path: "yap-import-\(UUID().uuidString)")
            try? fm.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: root) }

            // A real 1s source clip (48 kHz stereo float, i.e. needs converting).
            let src = root.appending(path: "source.wav")
            let srcFmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
            do {
                let f = try AVAudioFile(forWriting: src, settings: srcFmt.settings)
                let buf = AVAudioPCMBuffer(pcmFormat: srcFmt, frameCapacity: 48000)!
                buf.frameLength = 48000
                for ch in 0..<Int(srcFmt.channelCount) {
                    for i in 0..<48000 {
                        buf.floatChannelData![ch][i] = sinf(Float(i) * 0.05) * 0.5
                    }
                }
                try f.write(from: buf)
            } catch {
                failures += 1; print("  ✗ could not build the source clip: \(error)")
            }

            // The voice the user already has, standing in for a cloned reference.
            let dest = root.appending(path: "Lino.wav")
            let existing = Data("an existing cloned voice".utf8)
            fm.createFile(atPath: dest.path, contents: existing)

            // maxSeconds: 0 makes the conversion produce nothing and throw — the
            // exact shape of any mid-conversion failure. The original code had
            // already deleted `dest` and opened a new empty file there by this
            // point, so the user lost their voice and got a 0-frame stub.
            var threw = false
            do { try AudioImport.toReferenceWAV(src: src, dest: dest, maxSeconds: 0) }
            catch { threw = true }
            checkBool("failed conversion throws", threw, true)
            checkBool("existing voice survives a failed import",
                      fm.contents(atPath: dest.path) == existing, true)

            // Success must still land: same name, replaced in place, real audio.
            var ok = true
            do { try AudioImport.toReferenceWAV(src: src, dest: dest, maxSeconds: 20) }
            catch { ok = false }
            checkBool("successful import replaces the voice", ok, true)
            if let out = try? AVAudioFile(forReading: dest) {
                checkBool("replacement is mono 24 kHz with audio in it",
                          out.fileFormat.sampleRate == 24000 && out.fileFormat.channelCount == 1
                          && out.length > 0, true)
            } else {
                failures += 1; print("  ✗ replacement is not a readable audio file")
            }
            // The staging dir must not leave a stray *.wav next to the voices —
            // the backend globs that directory and would list it as a voice.
            let strays = (try? fm.contentsOfDirectory(atPath: root.path))?
                .filter { $0.hasSuffix(".wav") && $0 != "Lino.wav" && $0 != "source.wav" } ?? []
            checkBool("no temp file left beside the voice", strays.isEmpty, true)
        }

        print("VoiceID — a cloned voice's id must be one the backend resolves")
        // The claim under test is not "slug rewrites strings" — it is "every id
        // this app mints satisfies hd_voice_path's guard", which is what decides
        // whether an imported voice can ever speak.
        for raw in ["My Sam", "Dad's voice", "Ángel", "パパ", "Дом", "a/b\\c",
                    "  padded  ", "Sam!!!", "voice (2)", "MIXED_case-99",
                    String(repeating: "long name ", count: 20)] {
            guard let id = VoiceID.slug(raw) else {
                failures += 1; print("  ✗ slug dropped a usable name «\(raw)»"); continue
            }
            checkBool("«\(raw)» -> «\(id)» is backend-legal", VoiceID.isLegal(id), true)
        }
        // Control: without slugging, those same names are exactly what the backend
        // rejects. If slug ever degrades to identity, the loop above stops proving
        // anything — this is the assertion that notices.
        checkBool("control: raw «My Sam» is NOT legal", VoiceID.isLegal("My Sam"), false)
        checkBool("control: raw «Dad's voice» is NOT legal", VoiceID.isLegal("Dad's voice"), false)
        checkEq("spaces collapse to one dash", VoiceID.slug("My  Sam") ?? "<nil>", "My-Sam")
        checkEq("apostrophe drops, space joins", VoiceID.slug("Dad's voice") ?? "<nil>", "Dads-voice")
        checkEq("accents transliterate, not vanish", VoiceID.slug("Ángel") ?? "<nil>", "Angel")
        checkEq("legal name passes through untouched", VoiceID.slug("MIXED_case-99") ?? "<nil>", "MIXED_case-99")
        checkEq("no leading or trailing dash", VoiceID.slug("  !Sam!  ") ?? "<nil>", "Sam")
        checkEq("path separators can't escape the dir", VoiceID.slug("../../etc/x") ?? "<nil>", "etc-x")
        checkBool("emoji-only name yields no id", VoiceID.slug("🎤🎤") == nil, true)
        checkBool("separator-only name yields no id", VoiceID.slug("---") == nil, true)
        checkBool("empty name yields no id", VoiceID.slug("") == nil, true)
        checkBool("id is capped and still legal",
                  VoiceID.slug(String(repeating: "long name ", count: 20)).map {
                      $0.count <= 64 && VoiceID.isLegal($0) } ?? false, true)
        // The starter voices ship as ids already; slugging must not rename them
        // out from under a user's saved selection.
        for starter in ["Aria", "Clara", "Ben", "Cole", "Jake", "Angus", "Ravi"] {
            checkEq("starter «\(starter)» unchanged", VoiceID.slug(starter) ?? "<nil>", starter)
        }

        print("VoiceID — repairing clips a previous build already broke")
        do {
            let fm = FileManager.default
            let root = fm.temporaryDirectory.appending(path: "yap-repair-\(UUID().uuidString)")
            try? fm.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? fm.removeItem(at: root) }
            func put(_ stem: String, _ body: String) {
                fm.createFile(atPath: root.appending(path: "\(stem).wav").path,
                              contents: Data(body.utf8))
            }
            put("My Sam", "broken")            // renameable
            put("Ravi", "starter")             // already legal — must not move
            put("Clara", "legal-clara")        // the collision target below
            put("Clara!", "would-clobber")     // slugs onto Clara — must be left alone
            put("🎤", "nothing-sluggable")     // no id to rename it to
            fm.createFile(atPath: root.appending(path: "notes.txt").path, contents: Data())

            let renamed = AppState.repairVoiceIDs(in: root, fm: fm)
            let names = Set((try? fm.contentsOfDirectory(atPath: root.path)) ?? [])

            checkBool("broken clip is renamed to a legal id", names.contains("My-Sam.wav"), true)
            checkBool("the illegal name is gone", names.contains("My Sam.wav"), false)
            checkEq("rename is reported so the selection can follow",
                    renamed.renamed.map { "\($0.0)->\($0.1)" }.joined(separator: ","), "My Sam->My-Sam")
            // The bytes must be the SAME file, not a fresh empty one.
            checkEq("the audio moved, not just the name",
                    (try? String(contentsOf: root.appending(path: "My-Sam.wav"), encoding: .utf8)) ?? "<gone>",
                    "broken")
            checkBool("an already-legal voice is untouched", names.contains("Ravi.wav"), true)
            // A collision must never overwrite the voice that already works.
            checkEq("a colliding rename does not clobber the working voice",
                    (try? String(contentsOf: root.appending(path: "Clara.wav"), encoding: .utf8)) ?? "<gone>",
                    "legal-clara")
            checkBool("the colliding clip is left in place", names.contains("Clara!.wav"), true)
            checkBool("an unsluggable stem is left alone", names.contains("🎤.wav"), true)
            checkBool("non-wav files are ignored", names.contains("notes.txt"), true)
            // Every clip left behind must be REPORTED, not silently abandoned —
            // it is still listed by the backend and still refuses to synthesize,
            // so the caller has to know not to leave it selected.
            checkEq("skipped clips are reported as unresolved",
                    renamed.unresolved.sorted().joined(separator: ","), "Clara!,🎤")
            // Re-running must be a no-op, not a second round of renames.
            let again = AppState.repairVoiceIDs(in: root, fm: fm)
            checkBool("repair is idempotent", again.renamed.isEmpty, true)
            checkEq("and still reports the same leftovers",
                    again.unresolved.sorted().joined(separator: ","), "Clara!,🎤")

            // Where the saved selection ends up. A selection left pointing at an
            // id the backend refuses can only 400 — that's the case the repair has
            // to catch, not just the one it can rename.
            func sel(_ current: String) -> String {
                AppState.selection(after: renamed, current: current)
            }
            checkEq("a renamed selection follows its voice", sel("My Sam"), "My-Sam")
            checkEq("a selection left unresolvable is dropped", sel("Clara!"), "")
            checkEq("an unsluggable selection is dropped too", sel("🎤"), "")
            checkEq("a working selection is left alone", sel("Ravi"), "Ravi")
            checkEq("a catalog voice is left alone", sel("eve"), "eve")
            checkEq("no selection stays no selection", sel(""), "")
        }

        print("Delete guard — only our own Application Support dirs")
        do {
            let support = URL(fileURLWithPath: NSHomeDirectory())
                .appending(path: "Library/Application Support/Yap")
            // Refuses anything outside, however it was computed.
            checkBool("home itself is refused",
                      AppState.isDeletableAppSupportDir(URL(fileURLWithPath: NSHomeDirectory())), false)
            checkBool("Application Support itself is refused",
                      AppState.isDeletableAppSupportDir(support.deletingLastPathComponent()), false)
            checkBool("a nested path is refused",
                      AppState.isDeletableAppSupportDir(support.appending(path: "a/b")), false)
            checkBool("someone else's app dir is refused",
                      AppState.isDeletableAppSupportDir(
                        support.deletingLastPathComponent().appending(path: "OtherApp")), false)
            // A real one of ours passes only when it actually exists as a directory.
            checkBool("a non-existent dir of ours is refused (nothing to delete)",
                      AppState.isDeletableAppSupportDir(support.appending(path: "no-such-dir-xyz")), false)
            let tmp = support.appending(path: "selftest-delete-guard")
            try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
            checkBool("a real dir of ours is allowed",
                      AppState.isDeletableAppSupportDir(tmp), true)
            try? FileManager.default.removeItem(at: tmp)
        }

        print("Voice picker — a cloned voice is locked while cloning is off")
        do {
            // Shape the backend actually returns: catalog voices plus cloned refs
            // flagged needs_cloning, listed even when cloning failed to load.
            let vs = [
                VoiceInfo(id: "eve", lang: "en", lang_label: "English", gender: "female",
                          section: "Pocket Voices", needs_cloning: nil),
                VoiceInfo(id: "Philip", lang: "en", lang_label: "English", gender: "male",
                          section: "✨ Cloned", needs_cloning: true),
            ]
            // Absent reads as unavailable here, so presence is asserted separately —
            // "locked" and "dropped from the list" are different bugs.
            func avail(_ list: [EngineVoice], _ id: String) -> Bool {
                list.first { $0.voiceId == id }?.available ?? false
            }
            let off = AppState.pocketVoices(vs, cloningReady: false)
            checkBool("catalog voice stays available with cloning off", avail(off, "eve"), true)
            checkBool("cloned voice is locked with cloning off", avail(off, "Philip"), false)
            checkBool("a locked cloned voice is still LISTED, not hidden",
                      off.contains { $0.voiceId == "Philip" }, true)

            let on = AppState.pocketVoices(vs, cloningReady: true)
            checkBool("cloned voice unlocks once cloning loads", avail(on, "Philip"), true)
            checkBool("catalog voice unaffected by cloning state", avail(on, "eve"), true)
        }

        failures += AgentSelftest.run()

        print("Kokoro on disk — a read is only refused when the voice is truly missing")
        do {
            let fm = FileManager.default
            let dir = fm.temporaryDirectory.appending(path: "yap-kokoro-\(UUID().uuidString)")
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            checkBool("empty models dir reads as missing", BackendManager.kokoroFiles(in: dir), false)
            fm.createFile(atPath: dir.appending(path: "kokoro-v1.0.onnx").path, contents: Data("m".utf8))
            checkBool("model without voices reads as missing", BackendManager.kokoroFiles(in: dir), false)
            fm.createFile(atPath: dir.appending(path: "voices-v1.0.bin").path, contents: Data("v".utf8))
            checkBool("both files read as installed", BackendManager.kokoroFiles(in: dir), true)
            if dir.path.hasPrefix(fm.temporaryDirectory.path), dir.lastPathComponent.hasPrefix("yap-kokoro-") {
                try? fm.trashItem(at: dir, resultingItemURL: nil)
            }
        }

        print("UpdateChecker — semantic version compare")
        checkBool("newer patch is newer", UpdateChecker.isNewer("0.8.2", than: "0.8.1"), true)
        checkBool("older is not newer", UpdateChecker.isNewer("0.8.0", than: "0.8.1"), false)
        checkBool("equal is not newer", UpdateChecker.isNewer("0.8.1", than: "0.8.1"), false)
        checkBool("v-prefix tolerated", UpdateChecker.isNewer("v0.9.0", than: "0.8.9"), true)
        checkBool("1.2 equals 1.2.0 (not newer)", UpdateChecker.isNewer("1.2", than: "1.2.0"), false)
        checkBool("minor beats high patch", UpdateChecker.isNewer("0.9.0", than: "0.8.99"), true)
        checkBool("major beats all", UpdateChecker.isNewer("1.0.0", than: "0.99.99"), true)
        checkBool("prerelease is not newer than its stable", UpdateChecker.isNewer("0.8.1-beta", than: "0.8.1"), false)
        checkBool("stable IS newer than same-core prerelease", UpdateChecker.isNewer("0.8.1", than: "0.8.1-beta"), true)
        checkBool("higher release beats a prerelease", UpdateChecker.isNewer("0.9.0", than: "0.8.9-beta"), true)
        checkBool("normalized strips leading v", UpdateChecker.normalized("v1.2.3") == "1.2.3", true)

        print(failures == 0 ? "\nALL PASS" : "\n\(failures) FAILURE(S)")
        exit(failures == 0 ? 0 : 1)
    }
}
