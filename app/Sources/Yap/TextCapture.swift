import AppKit
import ApplicationServices

/// Result of a capture attempt: the text plus which method produced it.
struct Capture {
    enum Method: String { case accessibility = "Accessibility", clipboard = "Clipboard", none = "None" }
    var text: String
    var method: Method
}

/// System-wide selected-text capture. Tries the Accessibility API first
/// (no clipboard side effects), falls back to a Cmd+C clipboard round-trip
/// that restores the user's original clipboard.
enum TextCapture {

    /// Async capture on the main actor. NSPasteboard is not thread-safe, so all
    /// pasteboard access stays on the main thread; the clipboard fallback's
    /// up-to-0.8s wait yields the actor between polls (Task.sleep) instead of
    /// blocking it, so a slow or failed ⌘C never freezes the UI.
    ///
    /// `allowCopySkip`: the caller reads the clipboard itself when this comes
    /// back empty (the Auto read source), so a ⌘C that cannot work in this app
    /// may be skipped. See `shouldSkipCopy`.
    ///
    /// `isRepeat`: whether a text is the one just read. A clipboard that still holds
    /// it probably means the new copy is on its way, so that copy gets longer.
    @MainActor
    static func capture(mode: CaptureMode, allowCopySkip: Bool = false,
                        isRepeat: @MainActor (String) -> Bool = { _ in false }) async -> Capture {
        let started = ProcessInfo.processInfo.systemUptime
        let trusted = Permissions.axTrusted
        let app = targetAppID()
        let pb = NSPasteboard.general
        let clipboardChanged = lastSeenChangeCount.map { pb.changeCount != $0 }
        Log.write("capture start mode=\(mode.rawValue) axTrusted=\(trusted) app=\(app ?? "unknown")"
                  + " clipboardChanged=\(clipboardChanged.map { String($0) } ?? "unknown")")
        // A ⌘C that macOS blocks would also count as "⌘C never works here", and that
        // outlives the user allowing the app.
        if let refused = refusedApp() {
            Log.write("capture: not allowed in \(refused.bundleIdentifier ?? "this app")")
            lastSeenChangeCount = pb.changeCount
            return Capture(text: "", method: .none)
        }
        let record = allowCopySkip ? app.flatMap { copyRecords[$0] } : nil
        func viaCopy() async -> String? {
            // A press right after the highlight can beat the app's own copy of it
            // to the clipboard, so wait for that copy before deciding. One that
            // lands is read without a ⌘C, which would otherwise be credited with
            // it and take the app off the list for the rest of the run.
            let landed = settlesFirst(record, clipboardChanged: clipboardChanged)
                ? await settleClipboard(fresh: clipboardChanged == true, isRepeat: isRepeat) : false
            if landed || shouldSkipCopy(record, clipboardChanged: clipboardChanged) {
                Log.write("clipboard: skipped ⌘C, it has not worked in \(app ?? "this app") this run"
                          + " and the clipboard has a new copy")
                return nil
            }
            return await viaClipboardAsync(copyNeverWorks: neverCopies(record))
        }
        let result: Capture
        switch mode {
        case .accessibility:
            result = viaAccessibility().map { Capture(text: $0, method: .accessibility) }
                ?? Capture(text: "", method: .none)
        case .clipboard:
            result = await viaCopy().map { Capture(text: $0, method: .clipboard) }
                ?? Capture(text: "", method: .none)
        case .auto:
            if let t = viaAccessibility(), !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                result = Capture(text: t, method: .accessibility)
            } else {
                result = await viaCopy().map { Capture(text: $0, method: .clipboard) }
                    ?? Capture(text: "", method: .none)
            }
        }
        // After the clipboard restore, which itself advances the count: the next
        // press compares against this, so only a copy made since counts as new.
        lastSeenChangeCount = pb.changeCount
        let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
        Log.write("capture done method=\(result.method.rawValue) chars=\(result.text.count) ms=\(ms)")
        return result
    }

    // MARK: - apps where ⌘C never works

    /// How a synthetic ⌘C has done in one app this run. `fails` counts the misses
    /// since it last worked.
    struct CopyRecord: Equatable {
        var fails = 0
        var worked = false
    }

    /// A read that takes the clipboard without a capture (the Clipboard read
    /// source) still moves the freshness baseline, so a copy it already read is
    /// not taken for a fresh one after switching back to Auto.
    @MainActor static func noteClipboardRead() {
        lastSeenChangeCount = NSPasteboard.general.changeCount
    }

    /// Yap wrote the clipboard itself: dictation's paste, then its restore. That
    /// is no copy of the user's, so the next press must not take it for one and
    /// skip the ⌘C. It did: a press read the old text back in 3 ms while the
    /// highlight just made was still on its way (log, 2026-11-21). A copy that
    /// was already waiting stays fresh, since the restore puts that copy back.
    /// Take `wasFresh` before the first write.
    @MainActor static func noteOwnClipboardWrite(wasFresh: Bool) {
        ownWrites += 1
        if !wasFresh { lastSeenChangeCount = NSPasteboard.general.changeCount }
    }

    /// Whether the clipboard changed since the last press (false when unknown).
    @MainActor static var clipboardIsFresh: Bool {
        lastSeenChangeCount.map { NSPasteboard.general.changeCount != $0 } ?? false
    }

    /// How long a press in an app where ⌘C never works waits for the app's own
    /// copy (Lino asked for about a quarter second, 2026-11-20).
    static let settleSeconds = 0.25

    /// The wait when a new text is on the clipboard already, most likely the
    /// highlight itself. Of 69 newer copies that still came, none took over 150 ms.
    static let freshSettleSeconds = 0.16

    /// The same wait when the clipboard still holds the text just read: that is
    /// either a wish to hear it again or a copy that is late, and reading the old
    /// text (or refusing it) is the worse mistake.
    static let repeatSettleSeconds = 0.6

    /// How long a copy that has begun may take to put its text there. An app
    /// clears the clipboard and then writes to it, and a read in between found it
    /// empty (17 presses, log, Nov to Dec 2026).
    static let textSeconds = 1.0

    /// Give a copy a moment to land (how long: the constants above), and stop waiting the moment one
    /// does. True when one landed.
    @MainActor private static func settleClipboard(fresh: Bool, isRepeat: @MainActor (String) -> Bool) async -> Bool {
        let pb = NSPasteboard.general
        let before = pb.changeCount
        let started = ProcessInfo.processInfo.systemUptime
        // Cleared just before the press: that copy has begun already.
        let old = pb.string(forType: .string) ?? ""
        let begun = fresh && old.isEmpty
        let again = !old.isEmpty && isRepeat(old)
        let wait = again ? repeatSettleSeconds : fresh ? freshSettleSeconds : settleSeconds
        let landed = await copyLands(on: pb, after: begun ? before - 1 : before, within: wait)
        if landed {
            let ms = Int((ProcessInfo.processInfo.systemUptime - started) * 1000)
            Log.write("clipboard: a copy landed \(ms) ms after the press")
        }
        return landed
    }

    @MainActor private static func hasText(_ pb: NSPasteboard) -> Bool {
        !(pb.string(forType: .string) ?? "").isEmpty
    }

    /// Wait up to `seconds` for the clipboard to move on from `count`, and then up
    /// to `textSeconds` for the text itself. True only once there is text to read.
    @MainActor static func copyLands(on pb: NSPasteboard, after count: Int, within seconds: Double,
                                     textWithin textSeconds: Double = textSeconds) async -> Bool {
        var deadline = ProcessInfo.processInfo.systemUptime + seconds
        var begun = false
        while true {
            if !begun, pb.changeCount != count {
                begun = true
                deadline = ProcessInfo.processInfo.systemUptime + textSeconds
            }
            if begun, hasText(pb) { return true }
            if ProcessInfo.processInfo.systemUptime >= deadline { return false }
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return false }
        }
    }

    /// How long a press refused as a repeat goes on looking for the copy it was
    /// meant for. After such a press the new text was there 1 to 6 s later (log,
    /// Nov to Dec 2026), far too long to hold every press for.
    static let lateCopySeconds = 3.0
    @MainActor private static var ownWrites = 0

    /// The next text copied after change `count`, within `seconds`, that is not
    /// `isRepeat`, or nil. `count` is what the refused press saw, so a copy landing
    /// before this starts is not missed, and what was there already is not read. Ends
    /// when `live` says so, and when Yap writes the clipboard itself (dictation's
    /// paste): that text is not to be read aloud.
    @MainActor static func lateCopy(on pb: NSPasteboard, after count: Int, within seconds: Double = lateCopySeconds,
                                    live: @MainActor () -> Bool,
                                    isRepeat: @MainActor (String) -> Bool) async -> String? {
        var seen = count
        let own = ownWrites
        let deadline = ProcessInfo.processInfo.systemUptime + seconds
        while ProcessInfo.processInfo.systemUptime < deadline {
            do { try await Task.sleep(for: .milliseconds(30)) } catch { return nil }
            guard live(), ownWrites == own else { return nil }
            guard pb.changeCount != seen, let text = pb.string(forType: .string), !text.isEmpty else { continue }
            seen = pb.changeCount
            if !isRepeat(text) { return text }
        }
        return nil
    }

    /// Per app (bundle id), this run only. A restart starts every app fresh.
    @MainActor private static var copyRecords: [String: CopyRecord] = [:]

    /// The pasteboard's change count when the last capture finished.
    @MainActor private(set) static var lastSeenChangeCount: Int?

    /// Skip the ⌘C only when BOTH hold:
    /// - it has failed in this app 3 times and never once worked this run, or 5
    ///   times in a row since it did (Claude Code's fullscreen view, which draws its own highlight, so
    ///   neither macOS nor iTerm ever sees a selection to copy), and
    /// - the clipboard changed since the last press, so a fresh copy is waiting
    ///   (that view copies a highlight to the clipboard by itself).
    /// An unchanged or unknown clipboard still gets the ⌘C: there is nothing
    /// fresh to read instead, and an app learned wrongly gets its chance to
    /// work again, which clears its misses. A copy that lands during
    /// the settle (`settlesFirst`) skips it too.
    nonisolated static func shouldSkipCopy(_ record: CopyRecord?, clipboardChanged: Bool?) -> Bool {
        neverCopies(record) && clipboardChanged == true
    }

    /// Wait for the app's own copy before the ⌘C decision: in an app where ⌘C has
    /// failed and never worked, with the clipboard's state known. One miss is
    /// enough to wait (skipping the ⌘C takes three): a ⌘C sent while the app's own
    /// copy is on its way gets the credit for it. An unknown clipboard is the
    /// first press of the run, which has no baseline to tell a copy by.
    nonisolated static func settlesFirst(_ record: CopyRecord?, clipboardChanged: Bool?) -> Bool {
        (onlyMissed(record) || neverCopies(record)) && clipboardChanged != nil
    }

    nonisolated private static func onlyMissed(_ record: CopyRecord?) -> Bool {
        record.map { !$0.worked && $0.fails > 0 } ?? false
    }

    nonisolated private static func neverCopies(_ record: CopyRecord?) -> Bool {
        guard let record else { return false }
        // More misses for an app where it seemed to work: a copy the app made by
        // itself during a ⌘C looks the same, and used to cost every later read of
        // the run three vain tries (540 of 1,683 presses, 0.86 s each, Dec 2026).
        return record.fails >= (record.worked ? 5 : 3)
    }

    /// Pure update so `--selftest` can drive it.
    nonisolated static func noting(_ record: CopyRecord?, worked: Bool) -> CopyRecord {
        var r = record ?? CopyRecord()
        if worked { r = CopyRecord(fails: 0, worked: true) } else { r.fails += 1 }
        return r
    }

    @MainActor private static func noteCopy(worked: Bool) {
        guard let app = targetAppID() else { return }
        copyRecords[app] = noting(copyRecords[app], worked: worked)
    }

    /// The app a capture would read, when the user allowed Yap in some apps and not
    /// in that one (macOS 27.3). Nil when it is allowed, and when Yap is allowed
    /// nowhere, which the callers already handle.
    @MainActor static func refusedApp() -> NSRunningApplication? {
        guard Permissions.axTrusted || Permissions.probeAllowed != nil, let pid = targetPID(),
              let app = NSRunningApplication(processIdentifier: pid),
              !Permissions.allowed(in: app.bundleIdentifier) else { return nil }
        return app
    }

    /// Bundle id of the app whose selection a capture reads.
    @MainActor private static func targetAppID() -> String? {
        guard let pid = targetPID() else { return nil }
        return NSRunningApplication(processIdentifier: pid)?.bundleIdentifier ?? "pid:\(pid)"
    }

    /// Full state dump for the `--diag` CLI and the Diagnostics tab.
    static func diagnose() -> String {
        var s = "\(Permissions.name): \(Permissions.access)\n"
        let front = NSWorkspace.shared.frontmostApplication
        s += "Allowed in \(front?.localizedName ?? "the front app"): \(Permissions.allowed(in: front?.bundleIdentifier))\n"
        let ax = viaAccessibility()
        s += "AX selected text: \(ax.map { "\($0.count) chars" } ?? "nil")\n"
        let clip = viaClipboard()
        s += "Clipboard ⌘C capture: \(clip.map { "\($0.count) chars" } ?? "nil")\n"
        s += "Existing clipboard: \((NSPasteboard.general.string(forType: .string) ?? "").count) chars\n"
        return s
    }

    /// Pids already switched to full accessibility this run.
    private static var wokenPIDs = Set<pid_t>()

    /// Chrome and other Chromium/Electron apps build their web accessibility tree
    /// only once an assistive app asks (AXManualAccessibility). Until then the
    /// focused element has no selected text, so selections in a page come back
    /// empty. Ask once per app; the tree appears shortly after, so the first read
    /// right after launch may still miss and the next one works.
    private static func wakeWebAccessibility() {
        guard let pid = targetPID(), !wokenPIDs.contains(pid) else { return }
        let app = AXUIElementCreateApplication(pid)
        let r1 = AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        let r2 = AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
        // Remember the app only once a switch took, so an app that refused
        // (still launching, say) is asked again on the next read.
        guard r1 == .success || r2 == .success else { return }
        wokenPIDs.insert(pid)
        Log.write("accessibility: woke pid \(pid) (manual=\(r1.rawValue) enhanced=\(r2.rawValue))")
    }

    /// The last app other than Yap that was in front. Clicking Yap's menu-bar
    /// button (unlike the hotkey) makes Yap itself the active app, so "the focused
    /// element" is Yap's own popover and the selection the user made is in this app.
    private static var lastExternalPID: pid_t?
    private static var frontObserver: NSObjectProtocol?

    /// Start remembering the last non-Yap frontmost app. Call once at launch.
    static func trackFrontApp() {
        guard frontObserver == nil else { return }
        let me = ProcessInfo.processInfo.processIdentifier
        func note(_ app: NSRunningApplication?) {
            if let pid = app?.processIdentifier, pid != me { lastExternalPID = pid }
        }
        note(NSWorkspace.shared.frontmostApplication)
        frontObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { n in
            note(n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
        }
    }

    /// Probe control (`--readbuttontest --legacy`): skip handing focus back.
    static var returnsFocusForCopy = true

    /// When Yap is frontmost (its menu's Read button was clicked), activate the
    /// app that was in front before it and wait until it is, so the ⌘C lands
    /// there. Activating it also closes the menu, as clicking that app would.
    /// No-op from the hotkey, which never brings Yap forward. False only when Yap
    /// is frontmost and there is no app behind it, or it would not come forward.
    @MainActor
    static func returnFocusForCopy() async -> Bool {
        let me = ProcessInfo.processInfo.processIdentifier
        guard returnsFocusForCopy,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == me else { return true }
        // Yap is in front from here on: with no app to hand back to, copy nothing.
        guard let pid = lastExternalPID,
              let app = NSRunningApplication(processIdentifier: pid), !app.isTerminated else {
            Log.write("capture: Yap is in front and no app is behind it; not copying from Yap")
            return false
        }
        NSApp.yieldActivation(to: app)
        app.activate(from: NSRunningApplication.current, options: [])
        let deadline = ProcessInfo.processInfo.systemUptime + 1.0
        while ProcessInfo.processInfo.systemUptime < deadline {
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid {
                Log.write("capture: handed focus back to \(app.localizedName ?? "pid \(pid)") for ⌘C")
                return true
            }
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return false }
        }
        Log.write("capture: \(app.localizedName ?? "pid \(pid)") did not come forward; not copying from Yap")
        return false
    }

    /// The app whose selection to read: the frontmost one, or when that is Yap
    /// itself, the app that was in front before it.
    private static func targetPID() -> pid_t? {
        let me = ProcessInfo.processInfo.processIdentifier
        if let front = NSWorkspace.shared.frontmostApplication?.processIdentifier, front != me { return front }
        return lastExternalPID
    }

    /// Read currently selected text from the focused UI element via AXUIElement.
    static func viaAccessibility() -> String? {
        guard Permissions.axTrusted else { return nil }
        wakeWebAccessibility()
        let me = ProcessInfo.processInfo.processIdentifier
        let source: AXUIElement
        if NSWorkspace.shared.frontmostApplication?.processIdentifier == me, let pid = lastExternalPID {
            source = AXUIElementCreateApplication(pid)   // Yap is active: ask the app behind it
        } else if Permissions.access == .someApps, let pid = targetPID() {
            source = AXUIElementCreateApplication(pid)   // allowed in this app, not system-wide
        } else {
            source = AXUIElementCreateSystemWide()
        }
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(source, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let element = focused else { return nil }
        let el = element as! AXUIElement

        // Direct selected-text attribute.
        var sel: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXSelectedTextAttribute as CFString, &sel) == .success,
           let s = sel as? String, !s.isEmpty {
            return s
        }
        // Some elements expose selection via range + value.
        var rangeVal: CFTypeRef?
        if AXUIElementCopyAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, &rangeVal) == .success,
           let rv = rangeVal, CFGetTypeID(rv) == AXValueGetTypeID() {
            // CFGetTypeID guard above: a buggy app could hand back a String or
            // number for this attribute; force-casting that would crash. Verified
            // it's an AXValue, so the cast is safe.
            var range = CFRange()
            if AXValueGetValue(rv as! AXValue, .cfRange, &range), range.length > 0 {
                var sub: CFTypeRef?
                if AXUIElementCopyParameterizedAttributeValue(
                    el, kAXStringForRangeParameterizedAttribute as CFString,
                    rv, &sub) == .success, let s = sub as? String, !s.isEmpty {
                    return s
                }
            }
        }
        return nil
    }

    /// Clipboard fallback: save pasteboard, send Cmd+C, read the *fresh* copy,
    /// restore the original. Returns nil if Cmd+C produced no new clipboard
    /// content — critically, it never returns the pre-existing clipboard, so a
    /// failed copy can't make Yap read text the user didn't select.
    static func viaClipboard() -> String? {
        let pb = NSPasteboard.general
        let saved = snapshot(pb)
        let beforeCount = pb.changeCount

        sendCopy()

        // Wait for the pasteboard's changeCount to actually advance.
        var changed = false
        let deadline = Date().addingTimeInterval(0.8)
        while Date() < deadline {
            if pb.changeCount != beforeCount { changed = true; break }
            usleep(15_000) // 15 ms
        }

        // Only trust a genuinely fresh copy. No change => no selection => nil.
        let text = changed ? pb.string(forType: .string) : nil
        if !changed {
            Log.write(Permissions.axTrusted
                ? "clipboard: ⌘C produced no change (no selection?)"
                : "clipboard: ⌘C produced no change AND Yap is not allowed to control apps — synthetic Copy is likely blocked")
        }

        restore(pb, saved)
        if let t = text, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return t }
        return nil
    }

    // Guards against async re-entrancy: viaClipboardAsync yields the main actor
    // during its wait, so a second trigger (double hotkey) could otherwise
    // interleave save/copy/restore on the single global pasteboard and corrupt
    // the user's clipboard. A concurrent attempt just returns nil. Readable so
    // callers (AppState) can skip re-triggering a read while one is mid-capture.
    @MainActor private(set) static var isCapturing = false

    /// Async twin of `viaClipboard`: identical logic and the same
    /// never-return-the-stale-clipboard guarantee, but the wait yields the main
    /// actor between polls (Task.sleep) instead of busy-waiting with usleep, so
    /// it never freezes the UI. NSPasteboard stays on the main thread.
    @MainActor
    static func viaClipboardAsync(copyNeverWorks: Bool = false) async -> String? {
        guard !isCapturing else { return nil }
        isCapturing = true
        defer { isCapturing = false }

        // A synthetic ⌘C goes to the frontmost app, and the menu's Read button
        // makes that Yap. Hand focus back to the app the selection is in first,
        // and if it will not come forward, copy nothing rather than copy from Yap.
        guard await returnFocusForCopy() else { return nil }

        // The read hotkey (e.g. ⌘⇧R) is almost always still physically held when
        // capture fires. A synthetic ⌘C posted now merges with those held
        // modifiers into ⌘⇧C, which is NOT Copy — the clipboard never changes and
        // the read fails. It only ever "worked" when the user released the keys
        // fast enough before the post landed (hence the intermittent failures).
        // Wait briefly for the real modifiers to clear, then post a clean ⌘C.
        //
        // Snapshot the pasteboard AFTER this wait: the wait yields the main actor
        // for up to 0.5s, and snapshotting before it would let a copy that lands
        // during the wait be clobbered when `restore` runs the stale snapshot.
        await waitForModifiersToClear()

        let pb = NSPasteboard.general
        let saved = snapshot(pb)
        // Put the user's clipboard back, except over a copy the app made itself.
        // Where ⌘C never works (`copyNeverWorks`), a change is most likely the
        // user's own highlight landing late, and restoring would put the old text
        // back over it: the next paste then got the previous copy.
        var keepCopy = false
        defer { if !keepCopy { restore(pb, saved) } }

        // Post ⌘C and wait for the pasteboard to actually change — but retry a
        // few times before giving up. A single synthetic Copy is unreliable: on
        // the first try a hotkey modifier (the ⇧ in ⌘⇧R) may still be physically
        // held, turning ⌘C into ⌘⇧C (not Copy), and apps that expose no AX
        // selection (iTerm) can also just drop the event. Aborting the whole read
        // on one miss is what made captures flaky unless the user manually copied
        // first. So re-clear modifiers and re-post instead. The clipboard is
        // restored by the defer however many attempts we make.
        // Baseline the change counter ONCE, before any attempt. A copy that lands
        // late (after its own attempt's short window) still advances this same
        // baseline and is caught by a later poll — a per-attempt baseline would
        // absorb that late change and then miss it if the next ⌘C did nothing.
        let beforeCount = pb.changeCount
        var changed = false
        // One try is enough where it never works: the other two only made a press
        // that stops a read take 0.9 s.
        retry: for attempt in 0..<(copyNeverWorks ? 1 : 3) {
            if attempt > 0 { await waitForModifiersToClear() }
            await sendCopyHeld()
            // Short per-attempt window: a copy that's going to land does so in tens
            // of ms, so 0.2s × 3 tries (~0.6s worst case) catches dropped events
            // without the multi-second stall a single long timeout would add on a
            // genuine no-selection. Monotonic clock — immune to clock/sleep changes.
            let deadline = ProcessInfo.processInfo.systemUptime + 0.2
            while ProcessInfo.processInfo.systemUptime < deadline {
                if pb.changeCount != beforeCount { changed = true; break retry }
                // On cancellation, bail immediately (the defers still restore the
                // clipboard and reset the flag) — don't fall through to the
                // "no change" log, and don't spin hot as a swallowed error would.
                do { try await Task.sleep(for: .milliseconds(15)) } catch { return nil }
            }
        }

        // The clipboard is cleared first and written after: wait for the text, or
        // this comes back empty and the restored, older clipboard is read instead.
        if changed {
            let landed = await copyLands(on: pb, after: beforeCount, within: 0)
            keepCopy = copyNeverWorks && landed
        }
        noteCopy(worked: changed)
        let text = changed ? pb.string(forType: .string) : nil
        if !changed {
            Log.write(Permissions.axTrusted
                ? "clipboard: ⌘C produced no change after retries (no selection?)"
                : "clipboard: ⌘C produced no change AND Yap is not allowed to control apps — synthetic Copy is likely blocked")
        }

        // clipboard restored by the defer above, unless the copy is kept
        if let t = text, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return t }
        return nil
    }

    /// Modifier bits that, if still held, would corrupt a synthetic ⌘C into a
    /// different chord (⌘⇧C, ⌥⌘C, …). Command itself is excluded on purpose: a
    /// held ⌘ matches the modifier the synthetic Copy already sets, so it doesn't
    /// corrupt anything — waiting on it would just add 0.5s of lag to every
    /// ⌘-based read shortcut (e.g. ⌘⇧R) for no benefit.
    private static let chordMods: CGEventFlags = [.maskShift, .maskAlternate, .maskControl]

    /// Poll up to ~0.5s for the user to lift the hotkey modifiers, yielding the
    /// main actor between checks so the UI never freezes. Returns as soon as no
    /// modifier is held; gives up after the deadline and lets the copy proceed
    /// (better a possibly-contaminated attempt than hanging forever).
    @MainActor
    private static func waitForModifiersToClear() async {
        let deadline = ProcessInfo.processInfo.systemUptime + 0.5
        while ProcessInfo.processInfo.systemUptime < deadline {
            if CGEventSource.flagsState(.combinedSessionState).intersection(chordMods).isEmpty { return }
            do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
        }
    }

    // MARK: - clipboard plumbing

    private static func snapshot(_ pb: NSPasteboard) -> [[String: Data]] {
        var items: [[String: Data]] = []
        for item in pb.pasteboardItems ?? [] {
            var dict: [String: Data] = [:]
            for type in item.types {
                if let d = item.data(forType: type) { dict[type.rawValue] = d }
            }
            items.append(dict)
        }
        return items
    }

    private static func restore(_ pb: NSPasteboard, _ items: [[String: Data]]) {
        pb.clearContents()
        guard !items.isEmpty else { return }
        var newItems: [NSPasteboardItem] = []
        for dict in items {
            let item = NSPasteboardItem()
            for (type, data) in dict {
                item.setData(data, forType: NSPasteboard.PasteboardType(type))
            }
            newItems.append(item)
        }
        pb.writeObjects(newItems)
    }

    private static func copyEvents() -> (down: CGEvent?, up: CGEvent?) {
        let src = CGEventSource(stateID: .combinedSessionState)
        let cKey: CGKeyCode = 8 // 'c'
        let down = CGEvent(keyboardEventSource: src, virtualKey: cKey, keyDown: true)
        down?.flags = .maskCommand
        let up = CGEvent(keyboardEventSource: src, virtualKey: cKey, keyDown: false)
        up?.flags = .maskCommand
        return (down, up)
    }

    /// Post ⌘C with an ~8ms key-hold — some apps (iTerm) miss a zero-duration
    /// synthetic press. Async so the hold yields the main actor (`Task.sleep`)
    /// instead of blocking it with `usleep`. This is the live capture path.
    @MainActor private static func sendCopyHeld() async {
        let (down, up) = copyEvents()
        down?.post(tap: .cghidEventTap)
        try? await Task.sleep(for: .milliseconds(8))   // non-blocking key-hold
        up?.post(tap: .cghidEventTap)
    }

    /// Synchronous ⌘C (used only by the sync diagnostics path). No key-hold.
    private static func sendCopy() {
        let (down, up) = copyEvents()
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}
