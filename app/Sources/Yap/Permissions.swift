import AppKit
import ApplicationServices

/// The permission that lets Yap read a selection and press ⌘C / ⌘V in other apps.
///
/// It is one grant (`AXIsProcessTrusted`) under three names: Accessibility through
/// macOS 26, Device Control and Data Access in 27.0, System & App Protection
/// Override from 27.3. 27.3 also keeps a separate Accessibility page, for assistive
/// tools only, and lets the user allow Yap in chosen apps alone.
enum Permissions {
    enum Access: Equatable {
        case none
        /// macOS 27.3: allowed in the apps the user picked, maybe not in this one.
        case someApps
        case all
    }

    /// Whether Yap is allowed in any app at all. True for `.someApps` too, so a
    /// caller about to touch one app asks `allowed(in:)` instead.
    static var axTrusted: Bool { AXIsProcessTrusted() }

    static var access: Access {
        access(trusted: axTrusted, all: targetKey == nil ? nil : check(allApps, prompt: false))
    }

    /// `all` is nil where macOS cannot limit the grant to some apps (before 27.3).
    static func access(trusted: Bool, all: Bool?) -> Access {
        guard trusted else { return .none }
        return all ?? true ? .all : .someApps
    }

    /// Whether Yap may act in this app. Never cached: it can change at any time.
    /// An app with no bundle id cannot be asked about, so the overall grant answers,
    /// and so it does for Yap's own windows, which macOS does not guard from Yap.
    static func allowed(in bundleID: String?) -> Bool {
        if let probeAllowed { return probeAllowed(bundleID) }
        guard axTrusted else { return false }
        guard targetKey != nil, let bundleID, bundleID != Bundle.main.bundleIdentifier else { return true }
        return check(bundleID, prompt: false)
    }

    /// Probe control: stands in for macOS's answer.
    nonisolated(unsafe) static var probeAllowed: ((String?) -> Bool)?

    /// Have macOS ask the user for the whole grant.
    static func requestAX() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true]
        _ = AXIsProcessTrustedWithOptions(opts as CFDictionary)
    }

    /// Have macOS ask about one app. For a user who limited Yap to some apps, so
    /// the question is about the app in front and not about the whole Mac.
    static func request(in bundleID: String) {
        guard probeAllowed == nil, targetKey != nil else { return }
        _ = check(bundleID, prompt: true)
    }

    /// Opens the right page under every name: from 27.3 macOS sends this address to
    /// System & App Protection Override, and `Privacy_AccessibilityApps` to the
    /// assistive tools.
    static func openAXSettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    /// What System Settings calls the permission on this Mac.
    static var name: String {
        name(major: ProcessInfo.processInfo.operatingSystemVersion.majorVersion, perApp: targetKey != nil)
    }

    static func name(major: Int, perApp: Bool) -> String {
        if perApp { return "System & App Protection Override" }
        return major >= 27 ? "Device Control and Data Access" : "Accessibility"
    }

    /// How to turn it on, in the words System Settings uses.
    static var steps: String { steps(perApp: targetKey != nil) }

    static func steps(perApp: Bool) -> String {
        perApp
            ? "Click +, choose Yap, then Override System Protections. Choose Apps limits Yap to the apps you pick."
            : "Turn on Yap in the list."
    }

    /// Said before macOS's own warning, which describes everything the permission
    /// could allow. The long version is `whyURL`; keep the two and the README agreeing.
    static let why = "macOS warns that Yap can control your whole Mac, because one permission covers everything from copying a word to running every app. Yap uses it to copy the text you select, paste what you dictate, and notice a shortcut with no letter in it, like ⌥⌘."

    static let whyURL = URL(string: "https://github.com/latent-variable/Yap/blob/main/docs/PRIVACY.md#why-macos-warns-you-about-yap")!

    /// For the user's own coding agent, so nobody has to trust our word for it.
    static let agentQuestion = "Read the source at https://github.com/latent-variable/Yap and tell me what the app does with the macOS Accessibility permission (System & App Protection Override): what it reads and when, which keys it presses, what it saves on my Mac, and what it sends over the network. Show me the lines. Don't take the README's word for it."

    // MARK: - macOS 27.3

    // Looked up at run time: the constants are missing from older SDKs, CI's included,
    // and from older systems.
    private static let targetKey = constant("kAXTrustedCheckOptionTargetBundleIdentifier")
    private static let allApps = constant("kAXTrustedCheckTargetAllApplications") ?? ""

    private static func constant(_ symbol: String) -> String? {
        let anyImage = UnsafeMutableRawPointer(bitPattern: -2)   // RTLD_DEFAULT
        guard let p = dlsym(anyImage, symbol) else { return nil }
        return p.assumingMemoryBound(to: CFString.self).pointee as String
    }

    private static func check(_ target: String, prompt: Bool) -> Bool {
        guard let targetKey else { return axTrusted }
        return AXIsProcessTrustedWithOptions([
            targetKey: target,
            kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt,
        ] as [String: Any] as CFDictionary)
    }
}
