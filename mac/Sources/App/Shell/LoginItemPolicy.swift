import Foundation
import ServiceManagement

/// Ensures only the signed production app installed under `/Applications/` can register as a
/// macOS login item (`SMAppService.mainApp`). Debug, test, QA, worktree, DerivedData, and
/// temporary copies never register — and actively unregister if they ever appear enabled.
enum LoginItemPolicy {
    private static let blockedArguments: Set<String> = [
        "--tryit-check",
        "--gallery",
        "--tester-guide",
        "--vocab-dry-run",
        "--mock-engine",
    ]

    private static let blockedBundleSuffixes: [String] = [
        ".dev",
        ".debug",
        ".test",
        ".tests",
        ".testrun",
        "-qa",
        "-qa2",
    ]

    static var currentIsDebugBuild: Bool {
        #if DEBUG
        return true
        #else
        return false
        #endif
    }

    static func isEligible(
        bundleID: String = Bundle.main.bundleIdentifier ?? "",
        bundlePath: String = Bundle.main.bundleURL.standardizedFileURL.path,
        isDebugBuild: Bool = Self.currentIsDebugBuild,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = CommandLine.arguments
    ) -> Bool {
        guard !isDebugBuild else { return false }
        guard environment["XCTestConfigurationFilePath"] == nil else { return false }
        if arguments.contains(where: { blockedArguments.contains($0) }) { return false }
        guard bundlePath.hasPrefix("/Applications/") else { return false }
        let normalizedID = bundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedID.isEmpty else { return false }
        if blockedBundleSuffixes.contains(where: { normalizedID.hasSuffix($0) }) { return false }
        if normalizedID.contains("-audit-") || normalizedID.contains(".qa") || normalizedID.contains("-qa-") {
            return false
        }
        return true
    }

    @discardableResult
    static func apply(
        wantsEnabled: Bool,
        bundleID: String = Bundle.main.bundleIdentifier ?? "",
        bundlePath: String = Bundle.main.bundleURL.standardizedFileURL.path,
        isDebugBuild: Bool = Self.currentIsDebugBuild,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        arguments: [String] = CommandLine.arguments
    ) -> Bool {
        let eligible = isEligible(
            bundleID: bundleID,
            bundlePath: bundlePath,
            isDebugBuild: isDebugBuild,
            environment: environment,
            arguments: arguments
        )
        let service = SMAppService.mainApp
        do {
            if !eligible {
                if service.status == .enabled {
                    try service.unregister()
                    NSLog("login item: unregistered ineligible build (%@ at %@)", bundleID, bundlePath)
                }
                return false
            }
            if wantsEnabled, service.status != .enabled { try service.register() }
            if !wantsEnabled, service.status == .enabled { try service.unregister() }
            NSLog("login item status=%ld", service.status.rawValue) // 1 = enabled, 2 = requires approval
            return service.status == .enabled
        } catch {
            NSLog("login item: \(error.localizedDescription)")
            return false
        }
    }
}
