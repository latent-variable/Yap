import Darwin
import Foundation

/// When speech may be made before it is asked for (`POST /prepare`): only while Yap has
/// nothing else to do and the Mac has memory to spare. The sound itself is held by the
/// sidecar (`backend/prepared.py`).
enum SpeechAhead {
    struct Now {
        var voice: Status
        var waiting: Int            // reads in line
        var dictation: Dictation.State
        var backendReady: Bool
        var changingModels: Bool
        var pressure: Int32?        // nil: not known
    }

    /// Why not now, as a word a program can match on; nil when it may.
    static func refusal(_ now: Now) -> String? {
        switch now.voice {
        case .reading, .paused, .capturing, .loadingModel:
            return "speaking"
        case .idle, .error:
            break
        }
        if now.waiting > 0 { return "speaking" }
        if now.dictation != .idle { return "dictating" }
        if now.changingModels || !now.backendReady { return "not_ready" }
        // 1 is normal. One that cannot be read is no reason to take more.
        if now.pressure != 1 { return "memory" }
        return nil
    }

    static func memoryPressure() -> Int32? {
        var level: Int32 = 0, size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 ? level : nil
    }

    struct Made: Equatable { var sentences = 0, seconds = 0.0 }

    /// Runs `make` until it is done, `refusal` gives a reason, or the caller goes away.
    /// `make` tells what it has made so far. Returns why it was stopped, or nil.
    /// `replaced`: whether work cancelled from outside made room for newer work; if not,
    /// it was a read.
    @MainActor
    static func run(refusal: @MainActor () -> String?, make: @escaping @Sendable () async throws -> Void,
                    started: (Task<Void, Error>) -> Void = { _ in },
                    replaced: @MainActor (Task<Void, Error>) -> Bool = { _ in false }) async throws -> String? {
        let work = Task { try await make() }
        started(work)
        let over = Flag()
        Task { _ = await work.result; over.set() }
        while !over.isSet {
            if let why = Task.isCancelled ? "gone" : refusal() { work.cancel(); return why }
            // A cancelled sleep returns at once, and then the line above ends it.
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        do { try await work.value } catch {
            if work.isCancelled { return replaced(work) ? "replaced" : "speaking" }
            throw error
        }
        // A read that was asked for ends the stream the way its own end does.
        guard work.isCancelled else { return nil }
        return replaced(work) ? "replaced" : "speaking"
    }

    /// Counts what is ready, from the stream's own thread.
    final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var sum = Made()
        func add(_ seconds: Double) { lock.lock(); sum.sentences += 1; sum.seconds += seconds; lock.unlock() }
        var made: Made { lock.lock(); defer { lock.unlock() }; return sum }
    }

    private final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var on = false
        func set() { lock.lock(); on = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return on }
    }
}
