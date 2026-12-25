import Foundation

/// Tiny file logger so capture/runtime issues are inspectable.
/// Writes to ~/Library/Application Support/Yap/yap.log and stderr.
enum Log {
    static let url: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Yap")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appending(path: "yap.log")
    }()

    private static let queue = DispatchQueue(label: "yap.log")
    private static let fmt: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter(); f.formatOptions = [.withInternetDateTime]; return f
    }()

    /// A probe turns this off: its sessions are not the owner's, and mixed into
    /// yap.log they pass for real use when someone reads it to find a fault.
    nonisolated(unsafe) static var toFile = true

    static func write(_ msg: String) {
        let line = "\(fmt.string(from: Date())) \(msg)\n"
        let data = Data(line.utf8)
        try? FileHandle.standardError.write(contentsOf: data)
        guard toFile else { return }
        queue.async {
            // Throwing FileHandle APIs (seek/write/close were deprecated on
            // macOS 10.15+); deployment target is macOS 14.
            if let h = try? FileHandle(forWritingTo: url) {
                defer { try? h.close() }
                _ = try? h.seekToEnd()
                try? h.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
    }
}
