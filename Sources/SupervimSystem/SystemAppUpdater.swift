import Foundation
import SupervimCore
#if canImport(CryptoKit)
import CryptoKit
#endif

public struct InstalledAppBundle: Equatable, Sendable {
    public var bundleURL: URL
    public var bundleIdentifier: String
    public var shortVersionString: String
    public var processIdentifier: Int32

    public init(
        bundleURL: URL,
        bundleIdentifier: String,
        shortVersionString: String,
        processIdentifier: Int32
    ) {
        self.bundleURL = bundleURL
        self.bundleIdentifier = bundleIdentifier
        self.shortVersionString = shortVersionString
        self.processIdentifier = processIdentifier
    }

    public static func currentMainBundle() -> InstalledAppBundle {
        let bundle = Bundle.main
        let version = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? ""
        return InstalledAppBundle(
            bundleURL: bundle.bundleURL,
            bundleIdentifier: bundle.bundleIdentifier ?? "com.lijigang.supervim",
            shortVersionString: version,
            processIdentifier: ProcessInfo.processInfo.processIdentifier
        )
    }
}

public protocol InstalledAppProviding: Sendable {
    func currentInstalledApp() -> InstalledAppBundle
    func isDirectoryWritable(atPath path: String) -> Bool
}

public struct MainBundleAppProvider: InstalledAppProviding {
    public init() {}

    public func currentInstalledApp() -> InstalledAppBundle {
        InstalledAppBundle.currentMainBundle()
    }

    public func isDirectoryWritable(atPath path: String) -> Bool {
        FileManager.default.isWritableFile(atPath: path)
    }
}

public protocol ReleaseTransporting: Sendable {
    func fetchReleaseMetadata(from url: URL, userAgent: String) async throws -> (Data, Int)
    func downloadAsset(from url: URL, to destinationURL: URL, userAgent: String) async throws -> Int
}

/// Ephemeral `URLSession` transport created on demand only when the user invokes an update check.
public struct EphemeralReleaseTransport: ReleaseTransporting {
    public init() {}

    public func fetchReleaseMetadata(from url: URL, userAgent: String) async throws -> (Data, Int) {
        let session = makeSession(requestTimeout: 20, resourceTimeout: 30)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw AppUpdateError.networkFailure(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        return (data, status)
    }

    public func downloadAsset(from url: URL, to destinationURL: URL, userAgent: String) async throws -> Int {
        let session = makeSession(requestTimeout: 30, resourceTimeout: 300)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let downloadedURL: URL
        let response: URLResponse
        do {
            (downloadedURL, response) = try await session.download(for: request)
        } catch {
            throw AppUpdateError.networkFailure(error.localizedDescription)
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            try? FileManager.default.removeItem(at: downloadedURL)
            return status
        }
        do {
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }
            try FileManager.default.moveItem(at: downloadedURL, to: destinationURL)
        } catch {
            try? FileManager.default.removeItem(at: downloadedURL)
            throw AppUpdateError.stagingFailed(error.localizedDescription)
        }
        return status
    }

    private func makeSession(requestTimeout: TimeInterval, resourceTimeout: TimeInterval) -> URLSession {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = requestTimeout
        configuration.timeoutIntervalForResource = resourceTimeout
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }
}

public protocol UpdateRelaunchScheduling: Sendable {
    func scheduleReplacement(
        waitingForPID pid: Int32,
        targetAppURL: URL,
        stagedAppURL: URL,
        backupAppURL: URL,
        workDirectoryURL: URL
    ) throws
}

/// Spawns a detached POSIX shell helper that waits for the current process to exit,
/// atomically swaps the verified bundle into place (rolling back on error), and relaunches.
public struct SystemUpdateRelaunchScheduler: UpdateRelaunchScheduling {
    public var relaunchAfterSwap: Bool

    public init(relaunchAfterSwap: Bool = true) {
        self.relaunchAfterSwap = relaunchAfterSwap
    }

    public func scheduleReplacement(
        waitingForPID pid: Int32,
        targetAppURL: URL,
        stagedAppURL: URL,
        backupAppURL: URL,
        workDirectoryURL: URL
    ) throws {
        #if os(macOS)
        let script = """
        PID="$1"
        TARGET="$2"
        STAGED="$3"
        BACKUP="$4"
        WORKDIR="$5"
        RELAUNCH="$6"
        i=0
        while kill -0 "$PID" 2>/dev/null; do
          if [ "$i" -ge 150 ]; then
            rm -rf "$STAGED" "$WORKDIR"
            exit 1
          fi
          /bin/sleep 0.1
          i=$((i + 1))
        done
        rm -rf "$BACKUP"
        if [ -d "$TARGET" ]; then
          if ! mv "$TARGET" "$BACKUP"; then
            rm -rf "$STAGED" "$WORKDIR"
            exit 1
          fi
        fi
        if mv "$STAGED" "$TARGET"; then
          rm -rf "$BACKUP" "$WORKDIR"
          if [ "$RELAUNCH" = "1" ]; then
            /usr/bin/open -n "$TARGET"
          fi
          exit 0
        else
          if [ -d "$BACKUP" ] && [ ! -d "$TARGET" ]; then
            mv "$BACKUP" "$TARGET"
          fi
          rm -rf "$STAGED" "$WORKDIR"
          exit 1
        fi
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [
            "-c",
            script,
            "supervim-updater",
            "\(pid)",
            targetAppURL.path,
            stagedAppURL.path,
            backupAppURL.path,
            workDirectoryURL.path,
            relaunchAfterSwap ? "1" : "0",
        ]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw AppUpdateError.relaunchFailed(error.localizedDescription)
        }
        #else
        throw AppUpdateError.relaunchFailed("Self-update requires macOS.")
        #endif
    }
}

/// Manual self-updater: queries GitHub Releases only when invoked, verifies SHA-256 and `codesign`
/// designated requirements on the downloaded DMG's `Supervim.app`, stages beside the installed bundle,
/// and schedules an atomic replacement on quit.
public final class SystemAppUpdater: AppUpdating, Sendable {
    private let latestReleaseURL: URL
    private let expectedAppBundleName: String
    private let appProvider: any InstalledAppProviding
    private let transport: any ReleaseTransporting
    private let relauncher: any UpdateRelaunchScheduling

    public init(
        latestReleaseURL: URL = GitHubReleaseParser.defaultLatestReleaseURL,
        expectedAppBundleName: String = "Supervim.app",
        appProvider: any InstalledAppProviding = MainBundleAppProvider(),
        transport: any ReleaseTransporting = EphemeralReleaseTransport(),
        relauncher: any UpdateRelaunchScheduling = SystemUpdateRelaunchScheduler()
    ) {
        self.latestReleaseURL = latestReleaseURL
        self.expectedAppBundleName = expectedAppBundleName
        self.appProvider = appProvider
        self.transport = transport
        self.relauncher = relauncher
    }

    public func checkForUpdates() async throws -> AppUpdateCheckOutcome {
        let installed = try validatedInstalledApp()
        let userAgent = "Supervim/\(installed.version.rawValue)"
        let (data, status) = try await transport.fetchReleaseMetadata(
            from: latestReleaseURL,
            userAgent: userAgent
        )
        guard (200..<300).contains(status) else {
            throw AppUpdateError.httpStatus(status)
        }
        let latest = try GitHubReleaseParser.decodeLatestRelease(from: data)
        return AppUpdateCheckOutcome.evaluate(currentVersion: installed.version, latest: latest)
    }

    public func installAndScheduleRelaunch(_ release: AvailableRelease) async throws {
        guard GitHubReleaseParser.isTrustedGitHubHTTPS(release.asset.downloadURL) else {
            throw AppUpdateError.untrustedDownloadURL(release.asset.downloadURL.absoluteString)
        }
        let installed = try validatedInstalledApp()
        let token = UUID().uuidString.lowercased()
        let workDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("supervim-update-\(token)", isDirectory: true)
        try createCleanDirectory(workDir)

        var keepWorkDirForHelper = false
        defer {
            if !keepWorkDirForHelper {
                try? FileManager.default.removeItem(at: workDir)
            }
        }

        let dmgURL = workDir.appendingPathComponent("update.dmg")
        let userAgent = "Supervim/\(installed.version.rawValue)"
        let status = try await transport.downloadAsset(
            from: release.asset.downloadURL,
            to: dmgURL,
            userAgent: userAgent
        )
        guard (200..<300).contains(status) else {
            throw AppUpdateError.httpStatus(status)
        }

        let expectedBundleName = expectedAppBundleName
        let relaunchScheduler = relauncher
        try await Task.detached(priority: .userInitiated) {
            try Self.verifyChecksumIfPresent(of: dmgURL, expectedSHA256Hex: release.asset.sha256Hex)
            let extractedApp = try Self.extractAppFromDiskImage(
                dmgURL: dmgURL,
                workDirectoryURL: workDir,
                expectedAppBundleName: expectedBundleName
            )
            try Self.verifyExtractedBundle(
                at: extractedApp,
                expectedBundleIdentifier: installed.app.bundleIdentifier,
                expectedVersion: release.version,
                installedBundleURL: installed.app.bundleURL
            )

            let targetURL = installed.app.bundleURL.standardizedFileURL
            let parentURL = targetURL.deletingLastPathComponent()
            let baseName = targetURL.lastPathComponent
            let stagedBesideTarget = parentURL.appendingPathComponent(".\(baseName).staged-\(token)")
            let backupBesideTarget = parentURL.appendingPathComponent(".\(baseName).backup-\(token)")

            try? FileManager.default.removeItem(at: stagedBesideTarget)
            do {
                try Self.copyBundlePreservingMetadata(from: extractedApp, to: stagedBesideTarget)
            } catch {
                try? FileManager.default.removeItem(at: stagedBesideTarget)
                throw error
            }

            do {
                try relaunchScheduler.scheduleReplacement(
                    waitingForPID: installed.app.processIdentifier,
                    targetAppURL: targetURL,
                    stagedAppURL: stagedBesideTarget,
                    backupAppURL: backupBesideTarget,
                    workDirectoryURL: workDir
                )
            } catch {
                try? FileManager.default.removeItem(at: stagedBesideTarget)
                throw error
            }
        }.value

        keepWorkDirForHelper = true
    }

    public static func sha256Hex(of fileURL: URL) throws -> String {
        let data: Data
        do {
            data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        } catch {
            throw AppUpdateError.stagingFailed(error.localizedDescription)
        }
        #if canImport(CryptoKit)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
        #else
        _ = data
        throw AppUpdateError.stagingFailed("SHA-256 verification requires CryptoKit.")
        #endif
    }

    public static func extractMountPoint(fromPlistData data: Data) -> String? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let root = plist as? [String: Any],
              let entities = root["system-entities"] as? [[String: Any]] else {
            return nil
        }
        for entity in entities {
            if let mountPoint = entity["mount-point"] as? String,
               !mountPoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return mountPoint
            }
        }
        return nil
    }

    private func validatedInstalledApp() throws -> (app: InstalledAppBundle, version: ReleaseVersion) {
        let app = appProvider.currentInstalledApp()
        let parentPath = app.bundleURL.standardizedFileURL.deletingLastPathComponent().path
        try InstallTargetValidation.validate(
            bundleURL: app.bundleURL,
            isParentWritable: appProvider.isDirectoryWritable(atPath: parentPath)
        )
        guard let version = ReleaseVersion(parsing: app.shortVersionString) else {
            throw AppUpdateError.invalidCurrentVersion(app.shortVersionString)
        }
        return (app, version)
    }

    private func createCleanDirectory(_ url: URL) throws {
        do {
            if FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        } catch {
            throw AppUpdateError.stagingFailed(error.localizedDescription)
        }
    }

    private static func verifyChecksumIfPresent(of fileURL: URL, expectedSHA256Hex: String?) throws {
        guard let expected = expectedSHA256Hex else {
            return
        }
        let actual = try sha256Hex(of: fileURL)
        guard actual.lowercased() == expected.lowercased() else {
            throw AppUpdateError.checksumMismatch(expected: expected.lowercased(), actual: actual.lowercased())
        }
    }

    private static func extractAppFromDiskImage(
        dmgURL: URL,
        workDirectoryURL: URL,
        expectedAppBundleName: String
    ) throws -> URL {
        let mountRoot = workDirectoryURL.appendingPathComponent("mnt", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: mountRoot, withIntermediateDirectories: true)
        } catch {
            throw AppUpdateError.mountFailed(error.localizedDescription)
        }

        let attach = try runProcess(
            executable: "/usr/bin/hdiutil",
            arguments: [
                "attach",
                "-nobrowse",
                "-readonly",
                "-noautoopen",
                "-mountrandom",
                mountRoot.path,
                "-plist",
                dmgURL.path,
            ]
        )
        guard attach.exitCode == 0,
              let mountPoint = extractMountPoint(fromPlistData: attach.stdout) else {
            let reason = attach.stderrString.isEmpty ? "hdiutil exited with \(attach.exitCode)" : attach.stderrString
            throw AppUpdateError.mountFailed(reason)
        }
        defer {
            _ = try? runProcess(
                executable: "/usr/bin/hdiutil",
                arguments: ["detach", mountPoint, "-force"]
            )
        }

        let mountedApp = URL(fileURLWithPath: mountPoint, isDirectory: true)
            .appendingPathComponent(expectedAppBundleName, isDirectory: true)
        guard FileManager.default.fileExists(atPath: mountedApp.path) else {
            throw AppUpdateError.missingAppInDiskImage
        }

        let extractedApp = workDirectoryURL.appendingPathComponent(expectedAppBundleName, isDirectory: true)
        try copyBundlePreservingMetadata(from: mountedApp, to: extractedApp)
        _ = try? runProcess(
            executable: "/usr/bin/xattr",
            arguments: ["-dr", "com.apple.quarantine", extractedApp.path]
        )
        return extractedApp
    }

    private static func verifyExtractedBundle(
        at candidateAppURL: URL,
        expectedBundleIdentifier: String,
        expectedVersion: ReleaseVersion,
        installedBundleURL: URL
    ) throws {
        let plistURL = candidateAppURL.appendingPathComponent("Contents/Info.plist")
        let plistData: Data
        do {
            plistData = try Data(contentsOf: plistURL)
        } catch {
            throw AppUpdateError.missingAppInDiskImage
        }
        let manifest: MenuBarManifest
        do {
            manifest = try MenuBarPlistDecoder.decode(plistData)
        } catch {
            throw AppUpdateError.invalidCodeSignature("Invalid Info.plist inside downloaded bundle.")
        }
        guard manifest.bundleIdentifier == expectedBundleIdentifier else {
            throw AppUpdateError.bundleIdentifierMismatch(
                expected: expectedBundleIdentifier,
                actual: manifest.bundleIdentifier
            )
        }

        let rawPlist = (try? PropertyListSerialization.propertyList(from: plistData, options: [], format: nil)) as? [String: Any]
        let rawShortVersion = (rawPlist?["CFBundleShortVersionString"] as? String) ?? ""
        guard let candidateVersion = ReleaseVersion(parsing: rawShortVersion),
              candidateVersion == expectedVersion else {
            throw AppUpdateError.bundledVersionMismatch(
                expected: expectedVersion.rawValue,
                actual: rawShortVersion
            )
        }

        let verify = try runProcess(
            executable: "/usr/bin/codesign",
            arguments: ["--verify", "--deep", "--strict", candidateAppURL.path]
        )
        guard verify.exitCode == 0 else {
            throw AppUpdateError.invalidCodeSignature(verify.combinedOutput)
        }

        let candidateReqRun = try runProcess(
            executable: "/usr/bin/codesign",
            arguments: ["-dv", "-r-", candidateAppURL.path]
        )
        guard candidateReqRun.exitCode == 0 else {
            throw AppUpdateError.invalidCodeSignature(candidateReqRun.combinedOutput)
        }
        let candidateRequirement = DesignatedRequirement.parse(candidateReqRun.combinedOutput)
        let installedRequirement = readDesignatedRequirementIfSigned(at: installedBundleURL)
        try DesignatedRequirement.verifyUpgrade(
            installed: installedRequirement,
            candidate: candidateRequirement,
            expectedBundleIdentifier: expectedBundleIdentifier
        )
    }

    private static func readDesignatedRequirementIfSigned(at bundleURL: URL) -> DesignatedRequirement? {
        guard let run = try? runProcess(
            executable: "/usr/bin/codesign",
            arguments: ["-dv", "-r-", bundleURL.path]
        ), run.exitCode == 0 else {
            return nil
        }
        return DesignatedRequirement.parse(run.combinedOutput)
    }

    private static func copyBundlePreservingMetadata(from sourceURL: URL, to destinationURL: URL) throws {
        let copy = try runProcess(
            executable: "/usr/bin/ditto",
            arguments: [sourceURL.path, destinationURL.path]
        )
        guard copy.exitCode == 0 else {
            throw AppUpdateError.stagingFailed(copy.combinedOutput)
        }
    }

    private static func runProcess(executable: String, arguments: [String]) throws -> ProcessOutput {
        #if os(macOS)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe
        do {
            try process.run()
        } catch {
            throw AppUpdateError.stagingFailed(error.localizedDescription)
        }
        let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return ProcessOutput(
            exitCode: process.terminationStatus,
            stdout: stdoutData,
            stderr: stderrData
        )
        #else
        _ = executable
        _ = arguments
        throw AppUpdateError.stagingFailed("Process execution requires macOS.")
        #endif
    }
}

private struct ProcessOutput {
    var exitCode: Int32
    var stdout: Data
    var stderr: Data

    var stderrString: String {
        String(data: stderr, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    var combinedOutput: String {
        let out = String(data: stdout, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let err = stderrString
        if out.isEmpty { return err }
        if err.isEmpty { return out }
        return "\(out)\n\(err)"
    }
}
