import Foundation

/// Admits an update's app bundle only if it is the expected, newer, Gatekeeper-approved build signed by the same
/// identity as the running app.
struct AppUpdateBundleValidator: Sendable {
    let processRunner: any ProcessRunning
    let installLocation: AppUpdateInstallLocation

    func validate(_ appURL: URL, release: AppUpdateRelease) async throws {
        // `Bundle(url:)` returns a cached instance for a path it has seen, so read the version from disk.
        let infoPlist = NSDictionary(contentsOf: appURL.appendingPathComponent("Contents/Info.plist"))
        guard let bundleIdentifier = infoPlist?["CFBundleIdentifier"] as? String,
              bundleIdentifier == installLocation.bundle.bundleIdentifier else {
            throw AppUpdateFailure(message: "The update's bundle identifier does not match Roastier.")
        }
        let version = (infoPlist?["CFBundleShortVersionString"] as? String).flatMap(AppUpdateVersion.init(string:))
        guard let version, version == release.version else {
            throw AppUpdateFailure(message: "The update's version does not match \(release.tagName).")
        }
        if let runningVersion = installLocation.runningVersion, version <= runningVersion {
            throw AppUpdateFailure(message: "The update is not newer than this Roastier build.")
        }
        // macOS refuses to open such an app, so the helper would roll back and Roastier would offer it again.
        if let requiredSystemVersion = infoPlist?["LSMinimumSystemVersion"] as? String,
           requiredSystemVersion.compare(Self.systemVersion, options: .numeric) == .orderedDescending {
            throw AppUpdateFailure(message: "Roastier \(version) needs macOS \(requiredSystemVersion) or later.")
        }

        // The signing checks below compare names as text, so require a chain to Apple's root here.
        try await processRunner.runRequired(
            executable: "/usr/bin/codesign",
            args: ["--verify", "--deep", "--strict", "--verbose=2", "-R", "=anchor apple generic", appURL.path],
            failureMessage: "The update's code signature is invalid."
        )
        try await processRunner.runRequired(
            executable: "/usr/sbin/spctl",
            args: ["--assess", "--type", "execute", "--verbose=2", appURL.path],
            failureMessage: "Gatekeeper rejected the update."
        )
        try await verifySigningMatchesRunningApp(appURL)
    }
}

private extension AppUpdateBundleValidator {
    static var systemVersion: String {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }

    func verifySigningMatchesRunningApp(_ appURL: URL) async throws {
        let runningSignature = try await signatureDetails(for: installLocation.bundle.bundleURL)
        let updateSignature = try await signatureDetails(for: appURL)
        guard let runningTeamIdentifier = runningSignature.teamIdentifier,
              runningTeamIdentifier == updateSignature.teamIdentifier else {
            throw AppUpdateFailure(message: "The update is not signed by the same team as Roastier.")
        }
        guard !runningSignature.authorities.isEmpty,
              runningSignature.authorities == updateSignature.authorities else {
            throw AppUpdateFailure(message: "The update's signing identity does not match Roastier's.")
        }
    }

    func signatureDetails(for appURL: URL) async throws -> AppUpdateSignatureDetails {
        let result = try await processRunner.run(
            executable: "/usr/bin/codesign",
            args: ["-dv", "--verbose=4", appURL.path],
            timeout: .seconds(30)
        )
        guard result.succeeded else {
            throw AppUpdateFailure(message: "Could not read the app's signing identity.")
        }
        // `codesign -d` writes its report to stderr.
        return AppUpdateSignatureDetails(output: result.stderr)
    }
}

private struct AppUpdateSignatureDetails {
    let teamIdentifier: String?
    let authorities: [String]

    init(output: String) {
        var teamIdentifier: String?
        var authorities: [String] = []
        for line in output.components(separatedBy: .newlines) {
            if line.hasPrefix("TeamIdentifier=") {
                teamIdentifier = String(line.dropFirst("TeamIdentifier=".count))
            } else if line.hasPrefix("Authority=") {
                authorities.append(String(line.dropFirst("Authority=".count)))
            }
        }
        // Ad hoc signatures report "not set", which must never count as a match.
        self.teamIdentifier = teamIdentifier == "not set" ? nil : teamIdentifier
        self.authorities = authorities
    }
}
