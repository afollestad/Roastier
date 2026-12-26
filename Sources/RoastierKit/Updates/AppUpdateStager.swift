import Foundation

/// Extracts a downloaded ZIP and admits its app into update storage only if `AppUpdateBundleValidator` accepts it.
struct AppUpdateStager: AppUpdateStaging, @unchecked Sendable {
    private let storagePaths: AppUpdateStoragePaths
    private let processRunner: any ProcessRunning
    private let fileManager: FileManager
    private let installLocation: AppUpdateInstallLocation
    private let bundleValidator: AppUpdateBundleValidator
    private let now: @Sendable () -> Date

    init(
        updatesDirectory: URL,
        processRunner: any ProcessRunning,
        fileManager: FileManager = .default,
        bundle: Bundle = .main,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        storagePaths = AppUpdateStoragePaths(updatesDirectory: updatesDirectory)
        self.processRunner = processRunner
        self.fileManager = fileManager
        installLocation = AppUpdateInstallLocation(bundle: bundle, fileManager: fileManager)
        bundleValidator = AppUpdateBundleValidator(processRunner: processRunner, installLocation: installLocation)
        self.now = now
    }

    func validateInstallLocation() throws {
        _ = try installLocation.validatedBundleURL()
    }

    func stageDownloadedUpdate(release: AppUpdateRelease, downloadedZIPURL: URL) async throws -> StagedAppUpdate {
        try validateInstallLocation()
        let workingRoot = storagePaths.updatesDirectory.appendingPathComponent("Working", isDirectory: true)
        // Quitting while staging skips the cleanup below, so clear what an earlier launch left behind.
        try? fileManager.removeItem(at: workingRoot)
        let workingDirectory = workingRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let extractedDirectory = workingDirectory.appendingPathComponent("Extracted", isDirectory: true)
        try fileManager.createDirectory(at: extractedDirectory, withIntermediateDirectories: true)
        defer {
            try? fileManager.removeItem(at: workingDirectory)
            try? fileManager.removeItem(at: downloadedZIPURL)
        }

        try await processRunner.runRequired(
            executable: "/usr/bin/ditto",
            args: ["-x", "-k", downloadedZIPURL.path, extractedDirectory.path],
            failureMessage: "Could not extract the update archive."
        )

        let extractedAppURL = extractedDirectory.appendingPathComponent(AppUpdateStoragePaths.appBundleName, isDirectory: true)
        try await validateExtractedApp(extractedAppURL, release: release)

        let stagedAppURL = try storagePaths.stagedAppURL(directoryName: release.tagName.sanitizedForPathComponent)
        let stagedDirectory = stagedAppURL.deletingLastPathComponent()
        try? fileManager.removeItem(at: stagedDirectory)
        try fileManager.createDirectory(at: stagedDirectory, withIntermediateDirectories: true)
        try fileManager.moveItem(at: extractedAppURL, to: stagedAppURL)

        let stagedUpdate = StagedAppUpdate(
            release: release,
            appBundleURL: stagedAppURL,
            metadataURL: storagePaths.metadataURL,
            stagedAt: now()
        )
        try JSONEncoder.appUpdateMetadata
            .encode(AppUpdateStagedMetadata(stagedUpdate: stagedUpdate))
            .write(to: storagePaths.metadataURL, options: [.atomic])
        removeSupersededStagedDirectories(keeping: stagedDirectory)
        return stagedUpdate
    }

    func loadValidatedStagedUpdate() async throws -> StagedAppUpdate? {
        let metadataData: Data
        do {
            metadataData = try Data(contentsOf: storagePaths.metadataURL)
        } catch {
            guard !error.isMissingFile else {
                return nil
            }
            try? fileManager.removeItem(at: storagePaths.metadataURL)
            throw error
        }

        let stagedUpdate: StagedAppUpdate
        do {
            let metadata = try JSONDecoder.appUpdateMetadata.decode(AppUpdateStagedMetadata.self, from: metadataData)
            let stagedDirectory = try storagePaths.validatedStagedDirectory(containing: metadata.appBundleURL)
            let candidate = try metadata.stagedUpdate(metadataURL: storagePaths.metadataURL)

            // The helper deletes staged files only after relaunching, so an installed update can still be on disk.
            if let runningVersion = installLocation.runningVersion, candidate.release.version <= runningVersion {
                try? fileManager.removeItem(at: storagePaths.metadataURL)
                try? fileManager.removeItem(at: stagedDirectory)
                return nil
            }

            try validateInstallLocation()
            try await validateExtractedApp(candidate.appBundleURL, release: candidate.release)
            stagedUpdate = candidate
        } catch let loadError {
            // Another copy may have staged a replacement while this one validated; leave that one alone.
            guard let metadataMatches = try? stagedMetadataMatches(metadataData) else {
                throw loadError
            }
            guard metadataMatches else {
                return nil
            }
            try? fileManager.removeItem(at: storagePaths.metadataURL)
            throw loadError
        }

        guard try stagedMetadataMatches(metadataData) else {
            return nil
        }
        return stagedUpdate
    }

    func discardStagedUpdate(_ stagedUpdate: StagedAppUpdate) {
        try? fileManager.removeItem(at: storagePaths.metadataURL)
        if let stagedDirectory = try? storagePaths.validatedStagedDirectory(containing: stagedUpdate.appBundleURL) {
            try? fileManager.removeItem(at: stagedDirectory)
        }
    }
}

private extension AppUpdateStager {
    func stagedMetadataMatches(_ expectedData: Data) throws -> Bool {
        do {
            return try Data(contentsOf: storagePaths.metadataURL) == expectedData
        } catch {
            guard error.isMissingFile else {
                throw error
            }
            return false
        }
    }

    /// Staging a newer release leaves the older one's directory behind; the install helper only removes its own.
    func removeSupersededStagedDirectories(keeping keptDirectory: URL) {
        // Lists names rather than URLs, which come back with symlinks resolved and so look outside storage.
        let names = (try? fileManager.contentsOfDirectory(atPath: storagePaths.stagedRootURL.path)) ?? []
        for name in names where name != keptDirectory.lastPathComponent {
            guard let directory = try? storagePaths.stagedAppURL(directoryName: name).deletingLastPathComponent() else {
                continue
            }
            try? fileManager.removeItem(at: directory)
        }
    }

    func validateExtractedApp(_ appURL: URL, release: AppUpdateRelease) async throws {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: appURL.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw AppUpdateFailure(message: "The update archive did not contain Roastier.app at the top level.")
        }
        try await bundleValidator.validate(appURL, release: release)
    }
}

private extension Error {
    var isMissingFile: Bool {
        let error = self as NSError
        return error.domain == NSCocoaErrorDomain && error.code == CocoaError.Code.fileReadNoSuchFile.rawValue
    }
}
