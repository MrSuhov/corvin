import AppKit

/// One Corvin per Mac. Two of them both act on every hotkey: the text is
/// typed twice and a layout switch is undone by the second copy.
///
/// Told by the executable's name, not the bundle ID: a build with another ID,
/// or a bare `.build/debug/Corvin` with none, is a second Corvin all the same.
enum SingleInstance {
    /// Set to run a build next to the installed app. It then leaves the
    /// keyboard alone (`HotkeyService` is not started).
    static let isTestInstance = ProcessInfo.processInfo.environment["CORVIN_TEST_INSTANCE"] == "1"

    enum Verdict: Equatable {
        case run
        /// Same bundle ID: a newer copy taking over, e.g. after a drag from the DMG.
        case replaceOthers
        case quit
    }

    static func verdict(others: [String?], own: String?, isTest: Bool) -> Verdict {
        if isTest || others.isEmpty { return .run }
        return own != nil && others.allSatisfy { $0 == own } ? .replaceOthers : .quit
    }

    /// Call before anything is set up. Does not return if this copy must not run.
    static func enforce() {
        let executable = Bundle.main.executableURL?.lastPathComponent ?? "Corvin"
        let others = NSWorkspace.shared.runningApplications.filter {
            $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
                && $0.executableURL?.lastPathComponent == executable
        }
        switch verdict(others: others.map(\.bundleIdentifier), own: Bundle.main.bundleIdentifier, isTest: isTestInstance) {
        case .run:
            break
        case .replaceOthers:
            others.forEach { $0.terminate() }
        case .quit:
            let running = others.compactMap { $0.bundleURL?.path ?? $0.executableURL?.path }.joined(separator: ", ")
            FileHandle.standardError.write(Data("Corvin is already running (\(running)); set CORVIN_TEST_INSTANCE=1 to run a test copy beside it.\n".utf8))
            exit(1)
        }
    }
}
