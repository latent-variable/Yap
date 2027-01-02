import Foundation
import AppKit

/// Spawns and supervises the local Python Kokoro backend.
@MainActor
final class BackendManager: NSObject, ObservableObject {
    @Published var ready = false
    /// True only when THIS app spawned the backend process (vs reusing an
    /// already-running one). Model deletion is unsafe against a backend we don't
    /// own — restart() can't replace it, so it would keep serving deleted files.
    @Published private(set) var ownsProcess = false
    @Published var lastError: String?

    private var process: Process?
    /// PID of an orphaned Yap backend we've adopted (we have no Process handle
    /// to it — it outlived its spawner — so we manage it by PID/signal instead).
    /// What runs Kokoro. Not a setting: Core ML was slower on every text (`docs/agent/engines.md`,
    /// *Which chip*). `YAP_PROVIDER=coreml` measures it again.
    var provider = ProcessInfo.processInfo.environment["YAP_PROVIDER"] ?? "auto"
    private var stopping = false
    @Published private(set) var restarting = false
    private var adoptedPID: pid_t?
    let client: BackendClient
    /// Injectable so a probe (`--providertest`) can drive a real backend on a
    /// spare port without evicting the one the running app owns. The app itself
    /// always uses the default.
    let port: Int
    private let repoRootOverride: URL?

    init(port: Int = 8766, repoRootOverride: URL? = nil) {
        self.port = port
        self.repoRootOverride = repoRootOverride
        var c = BackendClient()
        c.base = URL(string: "http://127.0.0.1:\(port)")!
        self.client = c
        super.init()
        // Kill our own backend when the app quits so it doesn't linger as an
        // orphan (reparented to launchd) that the next launch can't cleanly own.
        // Selector-based observer: auto-removed on dealloc (since 10.11), so no
        // token to store and no deinit-isolation problem under strict concurrency.
        NotificationCenter.default.addObserver(
            self, selector: #selector(appWillTerminate),
            name: NSApplication.willTerminateNotification, object: nil)
    }

    /// willTerminate is always posted on the main thread, so this @MainActor
    /// handler runs synchronously there — the backend is killed before the app
    /// exits (no async hop that the process could race past).
    @objc private func appWillTerminate() {
        process?.terminate()
        if let pid = adoptedPID, pid > 1 { kill(pid, SIGTERM) }
    }

    var modelsDir: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Yap/models")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Locate the repo (containing scripts/run_backend.sh). Checks the app
    /// bundle, an env override, then walks up from the executable.
    func repoRoot() -> URL? {
        if let repoRootOverride { return repoRootOverride }
        if let env = ProcessInfo.processInfo.environment["YAP_REPO"] ?? ProcessInfo.processInfo.environment["PARLEY_REPO"] {
            return URL(fileURLWithPath: env)
        }
        // Bundled inside the app: Contents/Resources/repo
        if let res = Bundle.main.resourceURL {
            let bundled = res.appending(path: "repo")
            if FileManager.default.fileExists(atPath: bundled.appending(path: "scripts/run_backend.sh").path) {
                return bundled
            }
        }
        // Walk up from the executable looking for the script.
        var dir = Bundle.main.bundleURL
        for _ in 0..<8 {
            if FileManager.default.fileExists(atPath: dir.appending(path: "scripts/run_backend.sh").path) {
                return dir
            }
            dir.deleteLastPathComponent()
        }
        return nil
    }

    /// App-support base, WITHOUT the directory-creating side effect of `modelsDir`
    /// (which would re-create an empty models dir just from an existence check).
    private var appSupportBase: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Yap")
    }
    /// HD engine installed on disk (torch present in hd-packages). The backend
    /// can serve HD even when the Kokoro model files are absent — a cheap check
    /// so `ready` doesn't depend solely on Kokoro.
    var hdInstalledOnDisk: Bool {
        let hd = appSupportBase.appending(path: "hd-packages")
        return FileManager.default.fileExists(atPath: hd.appending(path: "torch").path)
    }
    /// Whether the Kokoro model files are present (from the last /health). Distinct
    /// from `ready`: the backend can be ready (HD) with Kokoro deleted.
    @Published private(set) var kokoroFilesPresent = false

    /// Kokoro's model files, read straight from disk. Unlike `kokoroFilesPresent`
    /// this is right before the backend has answered, so a read pressed during
    /// launch is never told an installed voice is missing.
    var kokoroFilesOnDisk: Bool { Self.kokoroFiles(in: appSupportBase.appending(path: "models")) }

    /// Both files server.py's `files_present` requires.
    nonisolated static func kokoroFiles(in dir: URL) -> Bool {
        ["kokoro-v1.0.onnx", "voices-v1.0.bin"].allSatisfy {
            FileManager.default.fileExists(atPath: dir.appending(path: $0).path)
        }
    }

    /// A ready flag can outlive its child by a small scheduling window after a
    /// crash. Read the Process state synchronously so a read still enters start().
    var needsStart: Bool {
        !ready || (process.map { !$0.isRunning } ?? false) || adoptedExited
    }

    /// For a caller that shows nothing: up, or an error that says why not.
    func startIfNeeded() async throws {
        guard needsStart else { return }
        await start()
        if !ready { throw NSError(domain: "Yap", code: 503, userInfo: [NSLocalizedDescriptionKey: lastError ?? "Backend not ready"]) }
    }

    /// An adopted orphan has no Process handle, only its PID, so its death is
    /// read from the kernel: ESRCH means gone (EPERM would mean alive).
    private var adoptedExited: Bool {
        guard let pid = adoptedPID, pid > 1 else { return false }
        return kill(pid, 0) != 0 && errno == ESRCH
    }

    /// Apply a /health response to published state. `ready` means the backend can
    /// serve *some* engine — Kokoro loaded OR HD installed — so deleting one model
    /// doesn't make the backend look dead.
    private func apply(_ h: HealthInfo) {
        kokoroFilesPresent = h.files_present
        ready = h.model_loaded || hdInstalledOnDisk
        lastError = (h.files_present || hdInstalledOnDisk) ? nil : "Model files not installed."
    }

    /// Ensure the backend is up: reuse a running one, else launch it.
    func start() async {
        discardExitedProcess()
        if let h = await client.health() {
            // A server we didn't spawn answers on our port. Don't trust it with
            // captured text until it proves it's a genuine Yap backend (knows the
            // shared secret via /verify) — an impostor that squatted :8766 can't
            // read the 0600 token file, so it can't produce a valid proof.
            if process == nil, adoptedPID == nil, !(await client.verifyAuthentic()) {
                // Verification failed. Distinguish two cases:
                //  • Identifiably a Yap server.py orphan (ppid==1) → almost always
                //    a STALE pre-auth backend left running across an app upgrade
                //    (no /verify endpoint yet). Reclaim it: kill and relaunch a
                //    fresh, authenticated backend so the upgrade "just works".
                //  • Otherwise it's a foreign listener / impostor → never hand it
                //    captured text; bail with a clear error.
                if let pid = await Self.orphanBackendPID(port: port) {
                    adoptedPID = pid
                    await stopAndWait()          // SIGTERM + wait, frees the port
                    await launchProcess()
                    await waitForHealth()
                } else {
                    lastError = "Another process is using port \(port); it's not a Yap backend. Quit it and relaunch."
                    ready = false
                }
                return
            }
            apply(h)
            // Reusing a verified live backend. If it's an orphaned Yap backend
            // (its spawner died → reparented to launchd), adopt it so model
            // management isn't blocked. A backend started by hand in a terminal
            // (ppid != 1) is left external on purpose.
            if process == nil, adoptedPID == nil, let pid = await Self.orphanBackendPID(port: port) {
                adoptedPID = pid
                ownsProcess = true
            }
            if ready { return }
            // Responsive but nothing installable (no Kokoro files, no HD) — don't
            // launch/spin waiting for a model that was deleted.
            if !h.files_present && !hdInstalledOnDisk { return }
            // A live backend is holding the port but isn't ready. Don't spawn a
            // second process onto the same port (it would fail to bind / crash):
            //  • adopted orphan → we own it, so free the port, then relaunch fresh.
            //  • not ours (e.g. a hand-started dev backend) → leave it; bail.
            if adoptedPID != nil { await stopAndWait() } else { return }
        }
        await launchProcess()
        await waitForHealth()
    }

    /// Path to a bundled, self-contained Python runtime, if present.
    private var bundledPython: URL? {
        guard let res = Bundle.main.resourceURL else { return nil }
        let py = res.appending(path: "python/bin/python3")
        return FileManager.default.isExecutableFile(atPath: py.path) ? py : nil
    }

    /// Strip the download-quarantine flag from our own bundle so the nested
    /// Python binaries can be spawned. Safe no-op if not quarantined.
    private func stripQuarantine() async {
        let bundle = Bundle.main.bundleURL.path
        guard bundle.hasSuffix(".app") else { return }
        // xattr -dr walks the whole bundle (thousands of files) — run it off the
        // main actor so app launch stays responsive.
        await Task.detached(priority: .userInitiated) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
            p.arguments = ["-dr", "com.apple.quarantine", bundle]
            // Only wait if the launch actually succeeded — waitUntilExit() on a
            // process that never ran raises an Obj-C exception.
            do { try p.run(); p.waitUntilExit() } catch { }
        }.value
    }

    private func launchProcess() async {
        discardExitedProcess()
        guard process == nil else { return }
        if bundledPython != nil { await stripQuarantine() }
        let p = Process()
        var env = ProcessInfo.processInfo.environment
        env["YAP_MODELS_DIR"] = modelsDir.path
        env["YAP_PORT"] = String(port)
        env["YAP_PROVIDER"] = provider
        // Hand the spawned backend the same token file we read, so it requires
        // our shared secret on every request (blocks website CSRF + impostors).
        env["YAP_AUTH_TOKEN_FILE"] = BackendAuth.tokenFileURL.path
        // If the Pocket (HD) engine is installed, run in the combined env (torch +
        // kokoro) so one process serves both engines. hd-packages must be FIRST on
        // PYTHONPATH so its numpy/torch import before the bundled ones.
        let hd = modelsDir.deletingLastPathComponent().appending(path: "hd-packages")
        let hdPresent = FileManager.default.fileExists(atPath: hd.appending(path: "torch").path)

        if let py = bundledPython, let root = repoRoot() {
            // Preferred: run the bundled runtime directly — no system Python.
            let server = root.appending(path: "backend/server.py")
            p.executableURL = py
            p.arguments = [server.path, "--port", String(port),
                           "--models-dir", modelsDir.path, "--provider", provider]
            // Drop inherited vars that would pull in the user's Python so the
            // relocatable runtime self-locates — THEN set PYTHONPATH to just
            // hd-packages (when present). Order matters: a prior bug cleared this
            // key AFTER setting it, so the engine loaded the bundled numpy instead
            // of hd-packages' and torch failed on the version mismatch.
            env.removeValue(forKey: "PYTHONHOME")
            env.removeValue(forKey: "PYTHONSTARTUP")
            env["PYTHONNOUSERSITE"] = "1"   // ignore ~/.local site-packages
            if hdPresent {
                env["PYTHONPATH"] = hd.path
            } else {
                env.removeValue(forKey: "PYTHONPATH")
            }
        } else if let root = repoRoot() {
            // Dev fallback: build a venv via the shell launcher.
            p.executableURL = URL(fileURLWithPath: "/bin/bash")
            p.arguments = [root.appending(path: "scripts/run_backend.sh").path]
            if hdPresent {
                // Append the existing PYTHONPATH only if it's non-empty — a bare
                // ":" would add an empty entry (== cwd) to sys.path.
                if let existing = env["PYTHONPATH"], !existing.isEmpty {
                    env["PYTHONPATH"] = hd.path + ":" + existing
                } else {
                    env["PYTHONPATH"] = hd.path
                }
            }
            env["PATH"] = (env["PATH"] ?? "") + ":/opt/homebrew/bin:\(NSHomeDirectory())/.local/bin"
        } else {
            lastError = "Backend not found (no bundled runtime or dev scripts)."
            return
        }
        p.environment = env

        let logURL = FileManager.default.temporaryDirectory.appending(path: "yap_backend.log")
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let fh = try? FileHandle(forWritingTo: logURL)
        if let fh {
            p.standardOutput = fh
            p.standardError = fh
        }
        p.terminationHandler = { [weak self, weak p] _ in
            Task { @MainActor [weak self, weak p] in
                guard let self, let p, self.process === p else { return }
                self.process = nil
                self.ownsProcess = false
                self.ready = false
                self.noteExit()
            }
        }
        do { try p.run(); process = p; ownsProcess = true }
        catch { lastError = "Failed to launch backend: \(error.localizedDescription)" }
        // The child dup'd the log fd at run(); close the parent's copy so we
        // don't leak a descriptor on every launch.
        try? fh?.close()
    }

    /// Say the engine died, unless Yap is the one stopping it: the child's exit reaches
    /// the main actor while `stopAndWait` is still waiting for it.
    private func noteExit() {
        if !stopping, lastError == nil { lastError = "Backend exited unexpectedly." }
    }

    /// Drop an exited child before health checks or launch guards can mistake its
    /// retained Process handle for a live backend.
    private func discardExitedProcess() {
        if let process, !process.isRunning {
            self.process = nil
        } else if adoptedExited {
            adoptedPID = nil
        } else {
            return
        }
        ownsProcess = false
        ready = false
        noteExit()
    }

    private func waitForHealth() async {
        for _ in 0..<120 { // up to ~60s (covers first-run install/model load)
            // If we own the process and it has already exited, it crashed on
            // startup — fail fast instead of polling /health for 60s.
            if let p = process, !p.isRunning {
                noteExit()
                return
            }
            if let h = await client.health() {
                apply(h)
                if ready { return }
                // Responsive but no model will ever load (Kokoro deleted, no HD) —
                // stop waiting instead of hanging the full 60s.
                if !h.files_present && !hdInstalledOnDisk { return }
            }
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        if !ready && lastError == nil { lastError = "Backend did not become ready in time." }
    }

    func stop() {
        process?.terminate()
        // pid > 1: never signal pid 0 / -1 / 1 (process group, every process, or
        // launchd). adoptedPID always comes from lsof so it's a real PID, but the
        // guard makes a bad parse harmless.
        if let pid = adoptedPID, pid > 1 { kill(pid, SIGTERM) }
        process = nil
        adoptedPID = nil
        ownsProcess = false
    }

    // MARK: Orphan detection (lsof + ps, off the main actor)

    /// PID of an orphaned Yap backend listening on `port`: the process must be
    /// running `server.py` AND have been reparented to launchd (ppid == 1), the
    /// signature of a backend whose spawning Yap quit or crashed.
    private nonisolated static func orphanBackendPID(port: Int) async -> pid_t? {
        // lsof/ps block until the child exits; run them on a background queue (not
        // the cooperative pool that Task.detached uses) so a hung tool can't starve
        // the async runtime.
        await withCheckedContinuation { (cont: CheckedContinuation<pid_t?, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let pid = listenerPID(port: port),
                      let info = psInfo(pid),
                      info.ppid == 1, info.command.contains("server.py")
                else { cont.resume(returning: nil); return }
                cont.resume(returning: pid)
            }
        }
    }

    /// PID holding the listen socket on `port` (first match), via `lsof -t`
    /// (terse: one bare PID per line).
    private nonisolated static func listenerPID(port: Int) -> pid_t? {
        let out = runTool("/usr/sbin/lsof", ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-t"])
        for line in out.split(whereSeparator: \.isNewline) {
            if let v = Int32(line.trimmingCharacters(in: .whitespaces)) { return v }
        }
        return nil
    }

    /// (ppid, full command) for `pid`, via `ps`.
    private nonisolated static func psInfo(_ pid: pid_t) -> (ppid: pid_t, command: String)? {
        let out = runTool("/bin/ps", ["-o", "ppid=,command=", "-p", String(pid)])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !out.isEmpty else { return nil }
        let parts = out.split(separator: " ", maxSplits: 1).map(String.init)
        guard parts.count == 2, let ppid = Int32(parts[0]) else { return nil }
        return (ppid, parts[1])
    }

    private nonisolated static func runTool(_ path: String, _ args: [String]) -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: path)
        p.arguments = args
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return "" }
        // Watchdog: lsof/ps return in milliseconds; if one wedges (e.g. lsof on a
        // stuck network mount), terminate it so this never blocks indefinitely.
        let timer = DispatchSource.makeTimerSource(queue: .global())
        timer.schedule(deadline: .now() + 3)
        timer.setEventHandler { if p.isRunning { p.terminate() } }
        timer.resume()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        timer.cancel()
        return String(data: data, encoding: .utf8) ?? ""
    }

    /// Terminate the backend process and WAIT for it to exit, so its file handles
    /// are released before a caller deletes model files. (stop() returns before
    /// the process has actually exited — a fixed sleep would race the unlink.)
    func stopAndWait() async {
        stopping = true
        defer { stopping = false }
        let deadline = Date().addingTimeInterval(5)
        if let p = process {
            p.terminate()
            // Wait up to ~5s for exit; never hang the UI if the process ignores
            // SIGTERM (the unlink that follows works on still-open files anyway).
            while p.isRunning && Date() < deadline {
                // do/catch (not try?) so cancellation breaks instead of busy-spinning:
                // try? would swallow CancellationError and burn CPU until the deadline.
                do { try await Task.sleep(nanoseconds: 50_000_000) } catch { break }
            }
        } else if let pid = adoptedPID, pid > 1 {
            // Adopted orphan: no Process handle, signal it and poll with kill(,0).
            // pid > 1 guard: never signal a process group / launchd on a bad parse.
            // Only poll if SIGTERM was actually delivered. If it fails with
            // ESRCH (already gone) or EPERM (not ours to signal), there's nothing
            // to wait on — don't stall the main actor for the full 5s. And since
            // we could signal it, the kill(,0) poll below can't hit EPERM either.
            if kill(pid, SIGTERM) == 0 {
                while kill(pid, 0) == 0 && Date() < deadline {
                    do { try await Task.sleep(nanoseconds: 50_000_000) } catch { break }
                }
            }
        }
        process = nil
        adoptedPID = nil
        ownsProcess = false
    }

    /// Restart the backend (e.g. after installing HD deps, to load the new env).
    func restart() async {
        restarting = true
        defer { restarting = false }
        // stopAndWait (not stop + fixed sleep): wait for the old process to
        // actually exit and release port 8766 before relaunching, else the new
        // backend can fail to bind.
        await stopAndWait()
        ready = false
        await start()
    }
}
