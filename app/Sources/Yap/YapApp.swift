import SwiftUI

/// Real entry point.
///
/// The probes that park the main thread on `dispatchMain()` (`--pipetest`,
/// `--backpressure`) must run BEFORE SwiftUI installs its scene. Run from
/// `applicationDidFinishLaunching` they abort with
/// `NSViewIsCurrentlyBuildingLayerTreeForDisplay != currentlyBuildingLayerTree`
/// (SIGTRAP): the MenuBarExtra's layer tree is mid-build, and parking main
/// re-enters AppKit while it is. The flags that just print and `exit(0)` are
/// unaffected and stay in the delegate.
@main
enum YapMain {
    /// Probes that write settings. The bare executable has a settings domain of its
    /// own; the bundled app's is the owner's.
    static let settingsProbes: Set<String> = ["--apitest", "--apiserve", "--dictmeasure", "--dictstop", "--dictending", "--dictlive",
                                              "--providertest", "--uishot", "--uihold", "--firstrun"]

    /// The settings probe being asked of the bundled app, which must refuse it.
    /// `--apitest` run that way once muted the owner's Yap, changed the voice and,
    /// having crashed half way, left agent listening switched on (2026-12-24).
    static func refusedProbe(_ args: [String], bundleID: String?) -> String? {
        bundleID == nil ? nil : args.dropFirst().first(where: settingsProbes.contains)
    }

    static func main() {
        if let probe = refusedProbe(CommandLine.arguments, bundleID: Bundle.main.bundleIdentifier) {
            print("\(probe) writes settings, and this is the real app: they would be the owner's. "
                  + "Run the bare executable instead (docs/agent/build-validate.md).")
            exit(2)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--pipetest") {
            let path = CommandLine.arguments.count > i + 1 ? CommandLine.arguments[i + 1] : ""
            let prof = CommandLine.arguments.count > i + 2 ? CommandLine.arguments[i + 2] : nil
            CLITest.run(path: path, profileName: prof)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--voicerender") {
            CLITest.runVoiceRender(Array(CommandLine.arguments.dropFirst(i + 1)))
        }
        if let i = CommandLine.arguments.firstIndex(of: "--wordtest") {
            WordProbe.run(Array(CommandLine.arguments.dropFirst(i + 1)))
        }
        if let i = CommandLine.arguments.firstIndex(of: "--backpressure") {
            let path = CommandLine.arguments.count > i + 1 ? CommandLine.arguments[i + 1] : ""
            let secs = CommandLine.arguments.count > i + 2 ? Double(CommandLine.arguments[i + 2]) : nil
            CLITest.runBackpressure(path: path, seconds: secs ?? 25)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--tailtest") {
            let path = CommandLine.arguments.count > i + 1 ? CommandLine.arguments[i + 1] : ""
            let cap = CommandLine.arguments.count > i + 2 ? Int(CommandLine.arguments[i + 2]) : nil
            let port = CommandLine.arguments.count > i + 3 ? Int(CommandLine.arguments[i + 3]) : nil
            CLITest.runTailTest(path: path, maxChars: cap ?? 3000, port: port ?? 8766)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--providertest") {
            let port = CommandLine.arguments.count > i + 1 ? Int(CommandLine.arguments[i + 1]) : nil
            CLITest.runProviderRestart(port: port ?? 8767,
                                       legacy: CommandLine.arguments.contains("--legacy"))
        }
        if let i = CommandLine.arguments.firstIndex(of: "--backendrecoverytest") {
            let port = CommandLine.arguments.count > i + 1 ? Int(CommandLine.arguments[i + 1]) : nil
            CLITest.runBackendRecovery(port: port ?? 18768)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--dictmeasure"), i + 1 < CommandLine.arguments.count {
            DictationMeasure.run(dir: CommandLine.arguments[i + 1], args: CommandLine.arguments)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--dictsweep"), i + 2 < CommandLine.arguments.count {
            DictationMeasure.sweep(dir: CommandLine.arguments[i + 1], shard: CommandLine.arguments[i + 2])
        }
        if let i = CommandLine.arguments.firstIndex(of: "--dictbench") {
            let path = CommandLine.arguments.count > i + 1 ? CommandLine.arguments[i + 1] : ""
            let name = CommandLine.arguments.count > i + 2 ? CommandLine.arguments[i + 2] : ""
            DictationProbe.runBench(path: path, model: BatchEar.Model(rawValue: name) ?? .unified)
        }
        if CommandLine.arguments.contains("--computecheck") {   // which chip runs each dictation model on disk
            Task {
                for c in Dictation.EngineChoice.allCases {
                    async let t = ComputeCheck.run(c.finalModel.encoder), l = ComputeCheck.run(c.liveEncoder, units: c.liveUnits)
                    print("\(c.finalModel.name): \(await t?.label ?? "no answer")\n\(c.liveModelName): \(await l?.label ?? "no answer")")
                }
                exit(0)
            }
            dispatchMain()
        }
        if let i = CommandLine.arguments.firstIndex(of: "--dictlive"), CommandLine.arguments.count > i + 1 {
            let c = CommandLine.arguments.dropFirst(i + 2).first.flatMap(Dictation.EngineChoice.init) ?? .multilingual
            DictationProbe.runLive(path: CommandLine.arguments[i + 1], choice: c)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--dictending") {
            let path = CommandLine.arguments.count > i + 1 ? CommandLine.arguments[i + 1] : ""
            DictationProbe.runEnding(path: path, immediate: CommandLine.arguments.contains("--immediate-stop"))
        }
        if let i = CommandLine.arguments.firstIndex(of: "--dictstop") {
            let path = CommandLine.arguments.count > i + 1 ? CommandLine.arguments[i + 1] : ""
            let secs = CommandLine.arguments.count > i + 2 ? Double(CommandLine.arguments[i + 2]) : nil
            DictationProbe.runStop(path: path, seconds: secs ?? 20,
                                   legacy: CommandLine.arguments.contains("--legacy"),
                                   quick: CommandLine.arguments.contains("--quick"))
        }
        if let i = CommandLine.arguments.firstIndex(of: "--uihold") {
            let a = CommandLine.arguments
            UIShotProbe.hold(pane: a.count > i + 1 ? a[i + 1] : "general",
                             seconds: a.count > i + 2 ? Double(a[i + 2]) ?? 10 : 10)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--uishot") {
            let dir = CommandLine.arguments.count > i + 1 ? CommandLine.arguments[i + 1] : "uishot"
            UIShotProbe.run(dir: dir)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--apitest") {
            let rest = CommandLine.arguments.dropFirst(i + 1).filter { !$0.hasPrefix("--") }
            let port = rest.first.flatMap { Int($0) }
            let speech = rest.first(where: { Int($0) == nil })
            AgentProbe.run(port: port ?? 18770, speechPath: speech)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--apiserve") {
            let rest = CommandLine.arguments.dropFirst(i + 1).filter { !$0.hasPrefix("--") }
            AgentProbe.serve(port: rest.first.flatMap { Int($0) } ?? 18771,
                             speechPath: rest.first(where: { Int($0) == nil }))
        }
        if let i = CommandLine.arguments.firstIndex(of: "--firstrun") {
            let port = CommandLine.arguments.count > i + 1 ? Int(CommandLine.arguments[i + 1]) : nil
            FirstRunProbe.run(port: port ?? 18772)
        }
        if CommandLine.arguments.contains("--readbuttontest") {
            ReadButtonProbe.run(legacy: CommandLine.arguments.contains("--legacy"))
        }
        if CommandLine.arguments.contains("--capturetest") {
            CaptureProbe.run(legacy: CommandLine.arguments.contains("--legacy"))
        }
        if CommandLine.arguments.contains("--hudtest") {
            HUDProbe.run(legacy: CommandLine.arguments.contains("--legacy"))
        }
        YapApp.main()
    }
}

struct YapApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @ObservedObject private var state = AppState.shared
    @ObservedObject private var prefs = Prefs.shared

    var body: some Scene {
        MenuBarExtra {
            MenuContent()
                .environmentObject(state)
                .environmentObject(prefs)
        } label: {
            state.status.menuBarImage
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environmentObject(state)
                .environmentObject(prefs)
                // MINIMUM, not an exact size: an exact frame once pinned the
                // window too narrow to reach its last tabs, with no way to widen it.
                .frame(minWidth: SettingsView.minSize.width, minHeight: SettingsView.minSize.height)
        }
        // A Settings window is fixed-size by default; let it grow past the floor.
        .windowResizability(.contentMinSize)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        if CommandLine.arguments.contains("--selftest") { Selftest.run() }
        // Cross-language check for the backend /verify HMAC. Prints the proof
        // BackendAuth computes for a nonce (using the real 0600 token file) so a
        // test can confirm it matches the Python backend byte-for-byte.
        if let i = CommandLine.arguments.firstIndex(of: "--authproof"),
           CommandLine.arguments.count > i + 1 {
            print(BackendAuth.proof(nonce: CommandLine.arguments[i + 1]) ?? "NO_TOKEN")
            exit(0)
        }
        if CommandLine.arguments.contains("--diag") {
            print("Yap capture diagnostics\n")
            print(TextCapture.diagnose())
            print("Log file: \(Log.url.path)")
            exit(0)
        }
        if let i = CommandLine.arguments.firstIndex(of: "--audiotest"),
           CommandLine.arguments.count > i + 1 {
            let src = URL(fileURLWithPath: CommandLine.arguments[i + 1])
            let dest = FileManager.default.temporaryDirectory.appending(path: "yap_audiotest.wav")
            do {
                try AudioImport.toReferenceWAV(src: src, dest: dest)
                let sz = (try? FileManager.default.attributesOfItem(atPath: dest.path)[.size]) as? Int ?? 0
                print("AudioImport OK -> \(dest.path) (\(sz) bytes)")
            } catch {
                print("AudioImport FAILED: \(error)")
            }
            exit(0)
        }
        // --pipetest / --backpressure are handled in YapMain, before SwiftUI
        // builds its scene (see the note there).
        NSApp.setActivationPolicy(.accessory) // menu-bar only
        // Register the "Read with Yap" Services-menu provider (see NSServices
        // in Info.plist). Strong ref kept so it isn't deallocated.
        NSApp.servicesProvider = serviceProvider
        AppState.shared.bootstrap()
        DictationController.shared.bootstrap()   // the "ears": ⌘⇧D dictation
        AgentAPIController.shared.bootstrap()    // the agent socket (docs/AGENT-API.md)
    }
    func applicationWillTerminate(_ notification: Notification) {
        AgentAPIController.shared.stop()   // removes the socket file
        AppState.shared.backend.stop()
    }

    private let serviceProvider = ServiceProvider()
}

/// Backs the macOS Services menu item. The system calls `readWithYap:…` with
/// the selected text on a pasteboard; we hand it to AppState to speak.
@MainActor
final class ServiceProvider: NSObject {
    // Services always dispatch on the main thread, so @MainActor on the class
    // lets us call AppState directly. The error pointer is optional — Cocoa may
    // pass nil when the caller doesn't want error details, so never
    // force-dereference it.
    @objc func readWithYap(_ pboard: NSPasteboard, userData: String?,
                              error: AutoreleasingUnsafeMutablePointer<NSString>?) {
        guard let text = pboard.string(forType: .string),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            error?.pointee = "No text to read." as NSString
            return
        }
        AppState.shared.readAloud(text)
    }
}
