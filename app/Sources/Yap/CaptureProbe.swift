import AppKit

/// `Yap --capturetest [--legacy]`: in an app where a synthetic ⌘C copies
/// nothing, does a read with a fresh clipboard skip the doomed ⌘C, and does the
/// app come off that list the moment a ⌘C works there?
///
/// TextEdit with nothing selected stands in for Claude Code's fullscreen view,
/// where the highlight is drawn by Claude Code, so ⌘C finds nothing, while
/// Claude Code copies the highlight to the clipboard itself. The probe makes
/// that copy by writing the clipboard. `--legacy` runs the Auto read with the
/// skip off, the pre-fix behaviour, as the control that must fail.
///
/// Posting ⌘C needs the Accessibility grant of the signed bundle, so:
///
///     open -n -W dist/Yap.app --stdout /tmp/capturetest.txt --args --capturetest
///
/// Takes the keyboard focus for a few seconds. Closes only its own document (and
/// TextEdit, if it was not already running) and puts the clipboard back.
enum CaptureProbe {
    static func run(legacy: Bool) -> Never {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        setvbuf(stdout, nil, _IOLBF, 0)
        Task { @MainActor in exit(await probe(legacy: legacy)) }
        app.run()
        exit(1)
    }

    @MainActor
    private static func until(_ seconds: Double, _ cond: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if cond() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return cond()
    }

    private static func key(_ code: CGKeyCode, cmd: Bool = true) {
        let src = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down)
            e?.flags = cmd ? .maskCommand : []
            e?.post(tap: .cghidEventTap)
        }
    }

    @MainActor
    private static func probe(legacy: Bool) async -> Int32 {
        guard CGPreflightPostEventAccess() else {
            print("capturetest SKIPPED: not allowed to post events. Launch the signed bundle through `open`.")
            return 2
        }
        let fm = FileManager.default
        let pb = NSPasteboard.general
        // The dictations below must not land in the user's own history.
        setenv("YAP_HISTORY_FILE", fm.temporaryDirectory.appending(path: "yap-capture-history-\(getpid()).json").path, 1)
        // The user's clipboard, every type, put back on every exit.
        let saved: [[String: Data]] = (pb.pasteboardItems ?? []).map { item in
            var d: [String: Data] = [:]
            for t in item.types { if let v = item.data(forType: t) { d[t.rawValue] = v } }
            return d
        }
        defer {
            pb.clearContents()
            pb.writeObjects(saved.map { d in
                let item = NSPasteboardItem()
                for (t, v) in d { item.setData(v, forType: NSPasteboard.PasteboardType(t)) }
                return item
            })
        }

        let marker = "Yap capture probe \(UUID().uuidString.prefix(8))"
        let file = fm.temporaryDirectory.appending(path: "yap-capture-\(getpid()).txt")
        try? Data((marker + "\n").utf8).write(to: file)
        defer {
            if file.lastPathComponent.hasPrefix("yap-capture-") { try? fm.trashItem(at: file, resultingItemURL: nil) }
        }

        let editID = "com.apple.TextEdit"
        let wasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: editID).isEmpty
        guard let editURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: editID) else {
            print("capturetest SKIPPED: no TextEdit"); return 2
        }
        TextCapture.trackFrontApp()
        NSApp.activate()
        _ = await until(2) { NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier }
        NSApp.yieldActivation(toApplicationWithBundleIdentifier: editID)
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        guard let edit = try? await NSWorkspace.shared.open([file], withApplicationAt: editURL, configuration: config) else {
            print("capturetest FAILED: could not open TextEdit"); return 1
        }
        @MainActor func closeDocument() async {
            NSApp.yieldActivation(to: edit)
            edit.activate(from: NSRunningApplication.current, options: [])
            if await until(3, { NSWorkspace.shared.frontmostApplication?.processIdentifier == edit.processIdentifier }) {
                try? await Task.sleep(for: .milliseconds(200))
                key(13)   // ⌘W, the unmodified scratch file closes without a prompt
                try? await Task.sleep(for: .milliseconds(400))
            }
            if !wasRunning { edit.terminate() }
        }
        guard await until(5, { NSWorkspace.shared.frontmostApplication?.processIdentifier == edit.processIdentifier }) else {
            print("capturetest FAILED: TextEdit never came forward (front: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"))")
            await closeDocument(); return 1
        }
        try? await Task.sleep(for: .milliseconds(600))   // the document window settles
        key(125, cmd: true)   // ⌘↓: caret to the end, nothing selected

        var failures = 0
        func ok(_ name: String, _ cond: Bool, _ detail: String = "") {
            print("  \(cond ? "PASS" : "FAIL") \(name) \(detail)")
            if !cond { failures += 1 }
        }
        /// Someone is using this Mac: stop before a key or a paste lands in their app.
        /// Checked before every press, key and paste below.
        func stillInFront() async {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier != edit.processIdentifier else { return }
            print("capturetest STOPPED: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "another app") came forward. Run it again when the Mac is idle.")
            pb.clearContents()
            pb.writeObjects(saved.map { d in
                let item = NSPasteboardItem()
                for (t, v) in d { item.setData(v, forType: NSPasteboard.PasteboardType(t)) }
                return item
            })
            if !wasRunning { edit.terminate() }
            exit(2)
        }
        /// One press as the Auto read source makes it. "Copied" stands in for
        /// Claude Code's copy-on-select landing before the press.
        func press(copied: String?, mode: CaptureMode = .auto) async -> (text: String, ms: Int, clipboard: String) {
            await stillInFront()
            if let copied { pb.clearContents(); pb.setString(copied, forType: .string) }
            let t0 = ProcessInfo.processInfo.systemUptime
            let c = await TextCapture.capture(mode: mode, allowCopySkip: !legacy)
            let ms = Int((ProcessInfo.processInfo.systemUptime - t0) * 1000)
            return (c.text, ms, pb.string(forType: .string) ?? "")
        }

        // The first misses still try ⌘C: an app is not judged on one press.
        _ = await press(copied: "warm-up")   // gives the capture its clipboard baseline
        for n in 1...2 {
            let r = await press(copied: "copy \(n)")
            ok("press \(n + 1): ⌘C is still tried while the app is unknown", r.ms >= 200, "(\(r.ms) ms)")
        }
        // Three misses, and a fresh copy is waiting: read it now.
        let fresh = "Claude Code copied this \(UUID().uuidString.prefix(6))"
        let skipped = await press(copied: fresh)
        // Skipping saves the three ⌘C attempts (600+ ms); the settle still waits
        // a moment for a newer copy.
        ok("a fresh copy in an app where ⌘C never works skips the ⌘C", skipped.ms < 500, "(\(skipped.ms) ms)")
        ok("and leaves that copy on the clipboard for the read", skipped.clipboard == fresh)
        // The press beat the app's own copy of the new highlight: wait for it.
        pb.clearContents(); pb.setString("an older copy", forType: .string)
        let late = "the highlight, copied late \(UUID().uuidString.prefix(6))"
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            pb.clearContents(); pb.setString(late, forType: .string)
        }
        let settled = await press(copied: nil)
        ok("a copy landing just after the press is the one read", settled.clipboard == late, "(\(settled.ms) ms)")
        // Nothing new on the clipboard: nothing fresh to read, so try ⌘C.
        let unchanged = await press(copied: nil)
        ok("an unchanged clipboard still tries ⌘C, once", unchanged.ms >= 400 && unchanged.ms < 650, "(\(unchanged.ms) ms)")
        // The app clears the clipboard, and writes the text a moment later.
        let twoStep = "written after a clear \(UUID().uuidString.prefix(6))"
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(50))
            pb.clearContents()
            try? await Task.sleep(for: .milliseconds(350))
            pb.setString(twoStep, forType: .string)
        }
        let halfway = await press(copied: nil)
        ok("a copy cleared first and written after is read whole", halfway.clipboard == twoStep, "(\(halfway.ms) ms)")
        // The press beats the app's copy with nothing fresh waiting. Its ⌘C would
        // be credited with that copy and take the app off the list for the run.
        let beaten = "copied after the press \(UUID().uuidString.prefix(6))"
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(100))
            pb.clearContents(); pb.setString(beaten, forType: .string)
        }
        let beat = await press(copied: nil)
        ok("a press that beats the app's copy reads it without a ⌘C", beat.clipboard == beaten && beat.ms < 500,
           "(\(beat.ms) ms)")
        let stillSkipped = await press(copied: "the next copy")
        ok("and the app keeps its place on the skip list", stillSkipped.ms < 500, "(\(stillSkipped.ms) ms)")
        // Dictation pastes by writing the clipboard and putting it back. That is
        // no new copy: skipping the ⌘C would read the old text before the user's
        // new highlight lands.
        TextInsert.postsPaste = false
        defer { TextInsert.postsPaste = true }
        await stillInFront()
        TextInsert.insertAtCursor("dictated words")
        try? await Task.sleep(for: .milliseconds(900))   // the paste's restore runs at 0.65 s
        let afterDictation = await press(copied: nil)
        ok("a dictation paste is not taken for a fresh copy", afterDictation.ms >= 400, "(\(afterDictation.ms) ms)")
        // A copy that was waiting before the dictation is still fresh after it.
        let waiting = "copied before dictating \(UUID().uuidString.prefix(6))"
        pb.clearContents(); pb.setString(waiting, forType: .string)
        await stillInFront()
        TextInsert.insertAtCursor("more dictated words")
        try? await Task.sleep(for: .milliseconds(900))
        let keptFresh = await press(copied: nil)
        ok("a copy waiting before a dictation still skips the ⌘C", keptFresh.ms < 350 && keptFresh.clipboard == waiting,
           "(\(keptFresh.ms) ms)")
        // The user selects text in it after all: the ⌘C works and clears its record.
        await stillInFront(); key(0)   // ⌘A
        try? await Task.sleep(for: .milliseconds(250))
        let copiedSel = await press(copied: nil, mode: .clipboard)
        ok("a ⌘C that works still reads the selection", copiedSel.text.contains(marker), "(got \(copiedSel.text.count) chars)")
        await stillInFront(); key(125, cmd: true)   // deselect
        try? await Task.sleep(for: .milliseconds(250))
        let after = await press(copied: "copy after a success")
        ok("after a success one press is not enough to skip it again", after.ms >= 200, "(\(after.ms) ms)")

        // A refused press shows a notice next to the pointer, and focus stays
        // in the user's app, or the next press would copy from Yap.
        Notice.show("Same text as last read", seconds: 2)
        try? await Task.sleep(for: .milliseconds(300))
        let f = Notice.panel?.frame ?? .zero
        let onAScreen = NSScreen.screens.contains { $0.frame.contains(f) }
        ok("the notice is on screen at a real size", Notice.panel?.isVisible == true && f.width > 60 && f.height > 20 && onAScreen,
           "(\(Int(f.width))x\(Int(f.height)) at \(Int(f.minX)),\(Int(f.minY)))")
        ok("and the app behind keeps focus", NSWorkspace.shared.frontmostApplication?.processIdentifier == edit.processIdentifier,
           "(front: \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "?"))")
        try? await Task.sleep(for: .milliseconds(2400))
        ok("and it goes away by itself", Notice.panel?.isVisible != true)

        // macOS 27.3 can allow Yap in some apps and not in this one. First the real
        // answer: with the whole grant, the per-app check must not say no.
        ok("with access to all apps, this app is allowed", Permissions.access != .all || Permissions.allowed(in: edit.bundleIdentifier),
           "(access: \(Permissions.access))")
        TextInsert.postsPaste = true   // off since the dictations above; these must really paste
        let dictation = DictationController.shared
        let allowedWords = "pasted where allowed \(UUID().uuidString.prefix(6))"
        await stillInFront()
        let pasted = dictation.insertDictated(allowedWords)
        try? await Task.sleep(for: .milliseconds(900))
        await stillInFront(); key(0)   // ⌘A
        try? await Task.sleep(for: .milliseconds(250))
        ok("a dictation is pasted in an allowed app", await press(copied: nil, mode: .clipboard).text.contains(allowedWords) && pasted)

        Permissions.probeAllowed = { _ in false }
        let refusedRead = await press(copied: "already copied", mode: .clipboard)
        ok("a refused app gets no ⌘C", refusedRead.text.isEmpty && refusedRead.ms < 150 && refusedRead.clipboard == "already copied",
           "(\(refusedRead.ms) ms)")
        let refusedWords = "copied where refused \(UUID().uuidString.prefix(6))"
        await stillInFront()
        let claimed = dictation.insertDictated(refusedWords)
        try? await Task.sleep(for: .milliseconds(900))   // past the paste's clipboard restore
        ok("a dictation there stays on the clipboard", !claimed && pb.string(forType: .string) == refusedWords)
        Permissions.probeAllowed = nil
        await stillInFront(); key(0)
        try? await Task.sleep(for: .milliseconds(250))
        let whole = await press(copied: nil, mode: .clipboard).text
        ok("and is not pasted, and the app is read again once allowed", whole.contains(marker) && !whole.contains(refusedWords))

        await closeDocument()
        print(failures == 0 ? "capturetest PASS" : "capturetest FAIL (\(failures))")
        return failures == 0 ? 0 : 1
    }
}
