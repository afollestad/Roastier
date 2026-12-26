import Foundation
import Synchronization
import Testing
@testable import RoastierKit

@MainActor
final class AppUpdateInstallerTests {
    private let fixture: UpdateFixture
    private let launches = HelperLaunches()
    private var didTerminate = false

    init() throws {
        fixture = try UpdateFixture()
    }

    deinit {
        fixture.remove()
    }

    @Test
    func launchesHelperThenTerminates() async throws {
        let stagedUpdate = try stageUpdate()
        let runner = FakeProcessRunner(handler: UpdateFixture.stagingHandler())

        try await makeInstaller(runner).installAndRelaunch(stagedUpdate: stagedUpdate)

        let launch = try #require(launches.all.first)
        #expect(FileManager.default.fileExists(atPath: launch[1]))
        #expect(launch[2] == "4242")
        #expect(launch[3] == stagedUpdate.appBundleURL.path)
        #expect(URL(fileURLWithPath: launch[5]).lastPathComponent == "Roastier.app")
        #expect(URL(fileURLWithPath: launch[6]).lastPathComponent.hasPrefix(".Roastier.app.backup-"))
        #expect(didTerminate)
        let verifiedStagedApp = runner.invocations.contains { invocation in
            invocation.last == stagedUpdate.appBundleURL.path
                && invocation.contains("--strict")
                && invocation.contains("=anchor apple generic")
        }
        #expect(verifiedStagedApp)
    }

    @Test
    func refusesMissingStagedAppWithoutLaunching() async throws {
        let stagedUpdate = try stageUpdate()
        try FileManager.default.removeItem(at: stagedUpdate.appBundleURL)

        await expectInstallFails("The downloaded update is no longer available.", stagedUpdate, runner: FakeProcessRunner())
    }

    @Test
    func refusesStagedAppWithInvalidSignature() async throws {
        let stagedUpdate = try stageUpdate()
        let runner = FakeProcessRunner { _, args in
            let isStaged = args.last?.contains("/Updates/") ?? false
            return ProcessResult(stdout: "", stderr: isStaged ? "code object is not signed" : "", exitCode: isStaged ? 1 : 0)
        }

        await expectInstallFails("The update's code signature is invalid. code object is not signed", stagedUpdate, runner: runner)
    }

    @Test
    func refusesStagedAppReplacedByAnotherSigner() async throws {
        let stagedUpdate = try stageUpdate()
        let otherTeam = UpdateFixture.signature.replacingOccurrences(of: "TEAM123456", with: "OTHER12345")
        let runner = FakeProcessRunner(handler: UpdateFixture.stagingHandler(stagedSignature: otherTeam))

        await expectInstallFails("The update is not signed by the same team as Roastier.", stagedUpdate, runner: runner)
    }

    @Test
    func refusesStagedAppReplacedByAnotherVersion() async throws {
        let stagedUpdate = try stageUpdate()
        // Loads the bundle before replacing it, since a cached `Bundle` would still report the staged version.
        #expect(Bundle(url: stagedUpdate.appBundleURL)?.infoDictionary?["CFBundleShortVersionString"] as? String == "0.2.0")
        try UpdateFixture.writeApp(at: stagedUpdate.appBundleURL, version: "0.0.9")
        let runner = FakeProcessRunner(handler: UpdateFixture.stagingHandler())

        await expectInstallFails("The update's version does not match v0.2.0.", stagedUpdate, runner: runner)
    }

    @Test
    func refusesToInstallOverALockedApp() async throws {
        let stagedUpdate = try stageUpdate()
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: fixture.runningAppURL.path)
        defer {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: fixture.runningAppURL.path)
        }

        await expectInstallFails(
            "Roastier is locked. Uncheck Locked in its Finder Info window to install updates.",
            stagedUpdate,
            runner: FakeProcessRunner(handler: UpdateFixture.stagingHandler())
        )
    }

    @Test
    func refusesToInstallOverAModifiedApp() async throws {
        let stagedUpdate = try stageUpdate()
        let runningAppPath = fixture.runningAppURL.path
        let runner = FakeProcessRunner { _, args in
            let isRunningApp = args.last == runningAppPath
            return ProcessResult(stdout: "", stderr: isRunningApp ? "a sealed resource is missing" : "", exitCode: isRunningApp ? 1 : 0)
        }

        await expectInstallFails(
            "This copy of Roastier was modified, so it can't update itself. Download it again from GitHub.",
            stagedUpdate,
            runner: runner
        )
    }

    @Test
    func installsOverAnAppCarryingFinderMetadata() async throws {
        let stagedUpdate = try stageUpdate()
        let signing = UpdateFixture.stagingHandler()
        let runner = FakeProcessRunner { executable, args in
            let isRunningApp = !(args.last?.contains("/Updates/") ?? false)
            guard isRunningApp, args.contains("--strict") else {
                return try signing(executable, args)
            }
            return ProcessResult(stdout: "", stderr: "Disallowed xattr com.apple.FinderInfo", exitCode: 1)
        }

        try await makeInstaller(runner).installAndRelaunch(stagedUpdate: stagedUpdate)
        #expect(didTerminate)
    }

    private func expectInstallFails(
        _ message: String,
        _ stagedUpdate: StagedAppUpdate,
        runner: FakeProcessRunner,
        sourceLocation: SourceLocation = #_sourceLocation
    ) async {
        await #expect(throws: AppUpdateFailure(message: message), sourceLocation: sourceLocation) {
            try await self.makeInstaller(runner).installAndRelaunch(stagedUpdate: stagedUpdate)
        }
        #expect(launches.all.isEmpty, sourceLocation: sourceLocation)
        #expect(!didTerminate, sourceLocation: sourceLocation)
    }

    private func makeInstaller(_ runner: FakeProcessRunner) -> AppUpdateInstaller {
        AppUpdateInstaller(
            updatesDirectory: fixture.updatesDirectory,
            processRunner: runner,
            terminateApp: { [weak self] in
                self?.didTerminate = true
            },
            bundle: fixture.runningBundle,
            processIdentifier: { 4242 },
            launchHelper: { [launches] shellArguments in
                launches.record(shellArguments)
            }
        )
    }

    /// Writes a staged app and its metadata where the stager would have.
    private func stageUpdate() throws -> StagedAppUpdate {
        let paths = AppUpdateStoragePaths(updatesDirectory: fixture.updatesDirectory)
        let appURL = try paths.stagedAppURL(directoryName: "v0.2.0")
        try UpdateFixture.writeApp(at: appURL, version: "0.2.0")
        let stagedUpdate = StagedAppUpdate(
            release: makeRelease(),
            appBundleURL: appURL,
            metadataURL: paths.metadataURL,
            stagedAt: Date()
        )
        try JSONEncoder.appUpdateMetadata
            .encode(AppUpdateStagedMetadata(stagedUpdate: stagedUpdate))
            .write(to: paths.metadataURL)
        return stagedUpdate
    }
}

private final class HelperLaunches: Sendable {
    private let launches = Mutex<[[String]]>([])

    var all: [[String]] {
        launches.withLock { $0 }
    }

    func record(_ shellArguments: [String]) {
        launches.withLock { $0.append(shellArguments) }
    }
}
