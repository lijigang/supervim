import XCTest
@testable import SupervimCore
@testable import SupervimSystem

final class SystemAppUpdaterTests: XCTestCase {
    func testExtractMountPointReadsHdiutilPlistOutput() throws {
        let plist = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>system-entities</key>
            <array>
                <dict>
                    <key>dev-entry</key>
                    <string>/dev/disk4s1</string>
                </dict>
                <dict>
                    <key>dev-entry</key>
                    <string>/dev/disk4s2</string>
                    <key>mount-point</key>
                    <string>/private/tmp/mnt/dmg.ABC123</string>
                </dict>
            </array>
        </dict>
        </plist>
        """
        XCTAssertEqual(
            SystemAppUpdater.extractMountPoint(fromPlistData: Data(plist.utf8)),
            "/private/tmp/mnt/dmg.ABC123"
        )
        XCTAssertNil(SystemAppUpdater.extractMountPoint(fromPlistData: Data("invalid".utf8)))
    }

    func testCheckForUpdatesEvaluatesVersionAndRejectsInvalidInstallLocationsBeforeNetworking() async throws {
        let releaseJSON = """
        {
          "tag_name": "v0.1.7",
          "html_url": "https://github.com/lijigang/supervim/releases/tag/v0.1.7",
          "assets": [
            {
              "name": "Supervim-0.1.7.dmg",
              "browser_download_url": "https://github.com/lijigang/supervim/releases/download/v0.1.7/Supervim-0.1.7.dmg"
            }
          ]
        }
        """
        let transport = StubReleaseTransport(metadataData: Data(releaseJSON.utf8), metadataStatus: 200)
        let provider = StubInstalledAppProvider(
            bundleURL: URL(fileURLWithPath: "/Applications/Supervim.app"),
            version: "0.1.6",
            writable: true
        )
        let updater = SystemAppUpdater(
            appProvider: provider,
            transport: transport,
            relauncher: RecordingRelaunchScheduler()
        )
        let available = try await updater.checkForUpdates()
        if case .updateAvailable(let current, let latest) = available {
            XCTAssertEqual(current.rawValue, "0.1.6")
            XCTAssertEqual(latest.version.rawValue, "0.1.7")
        } else {
            XCTFail("expected updateAvailable, got \(available)")
        }
        XCTAssertEqual(transport.metadataCalls, 1)

        provider.version = "0.1.7"
        let upToDate = try await updater.checkForUpdates()
        XCTAssertEqual(upToDate, .upToDate(current: ReleaseVersion(parsing: "0.1.7")!))

        transport.metadataStatus = 502
        do {
            _ = try await updater.checkForUpdates()
            XCTFail("expected httpStatus(502)")
        } catch {
            XCTAssertEqual(error as? AppUpdateError, .httpStatus(502))
        }

        let beforeCalls = transport.metadataCalls
        provider.bundleURL = URL(fileURLWithPath: "/Volumes/Supervim/Supervim.app")
        do {
            _ = try await updater.checkForUpdates()
            XCTFail("expected runningFromDiskImage")
        } catch {
            XCTAssertEqual(error as? AppUpdateError, .runningFromDiskImage)
        }
        XCTAssertEqual(transport.metadataCalls, beforeCalls, "must not contact network when running from DMG")
    }

    #if os(macOS)
    func testEndToEndDMGVerificationAndAtomicBundleReplacement() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("supervim-e2e-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let appsDir = root.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: appsDir, withIntermediateDirectories: true)
        let installedApp = appsDir.appendingPathComponent("Supervim.app", isDirectory: true)
        try buildTestAppBundle(at: installedApp, version: "0.1.6", payload: "old-0.1.6", sign: true)

        let dmgBuildDir = root.appendingPathComponent("dmg-build", isDirectory: true)
        try FileManager.default.createDirectory(at: dmgBuildDir, withIntermediateDirectories: true)
        let candidateApp = dmgBuildDir.appendingPathComponent("Supervim.app", isDirectory: true)
        try buildTestAppBundle(at: candidateApp, version: "0.1.7", payload: "new-0.1.7", sign: true)

        let builtDMG = root.appendingPathComponent("Supervim-0.1.7.dmg")
        try createDiskImage(sourceDirectory: dmgBuildDir, outputDMG: builtDMG)
        let sha256 = try SystemAppUpdater.sha256Hex(of: builtDMG)

        let dummyProcess = Process()
        dummyProcess.executableURL = URL(fileURLWithPath: "/bin/sleep")
        dummyProcess.arguments = ["0.25"]
        try dummyProcess.run()

        let provider = StubInstalledAppProvider(
            bundleURL: installedApp,
            version: "0.1.6",
            writable: true,
            pid: dummyProcess.processIdentifier
        )
        let transport = StubReleaseTransport(localDMGURL: builtDMG)
        let updater = SystemAppUpdater(
            appProvider: provider,
            transport: transport,
            relauncher: SystemUpdateRelaunchScheduler(relaunchAfterSwap: false)
        )

        let release = AvailableRelease(
            version: ReleaseVersion(parsing: "0.1.7")!,
            tagName: "v0.1.7",
            releasePageURL: URL(string: "https://github.com/lijigang/supervim/releases/tag/v0.1.7")!,
            asset: ReleaseAsset(
                name: "Supervim-0.1.7.dmg",
                downloadURL: URL(string: "https://github.com/lijigang/supervim/releases/download/v0.1.7/Supervim-0.1.7.dmg")!,
                sha256Hex: sha256
            )
        )

        try await updater.installAndScheduleRelaunch(release)
        dummyProcess.waitUntilExit()

        let deadline = Date().addingTimeInterval(6.0)
        var updatedVersion: String?
        while Date() < deadline {
            if let plistData = try? Data(contentsOf: installedApp.appendingPathComponent("Contents/Info.plist")),
               let plist = (try? PropertyListSerialization.propertyList(from: plistData, format: nil)) as? [String: Any],
               let shortVersion = plist["CFBundleShortVersionString"] as? String,
               shortVersion == "0.1.7" {
                let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: appsDir.path)) ?? []
                if leftovers == ["Supervim.app"] {
                    updatedVersion = shortVersion
                    break
                }
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }

        XCTAssertEqual(updatedVersion, "0.1.7")
        let binaryText = try String(
            contentsOf: installedApp.appendingPathComponent("Contents/MacOS/Supervim"),
            encoding: .utf8
        )
        XCTAssertTrue(binaryText.contains("new-0.1.7"))
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: appsDir.path),
            ["Supervim.app"]
        )
        try runChecked("/usr/bin/codesign", ["--verify", "--deep", "--strict", installedApp.path])
    }

    func testInstallRejectsTamperedChecksumUnsignedBundleAndVersionMismatch() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("supervim-reject-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let appsDir = root.appendingPathComponent("Applications", isDirectory: true)
        try FileManager.default.createDirectory(at: appsDir, withIntermediateDirectories: true)
        let installedApp = appsDir.appendingPathComponent("Supervim.app", isDirectory: true)
        try buildTestAppBundle(at: installedApp, version: "0.1.6", payload: "keep-0.1.6", sign: true)

        let signedDir = root.appendingPathComponent("signed-src", isDirectory: true)
        try FileManager.default.createDirectory(at: signedDir, withIntermediateDirectories: true)
        try buildTestAppBundle(
            at: signedDir.appendingPathComponent("Supervim.app", isDirectory: true),
            version: "0.1.7",
            payload: "new",
            sign: true
        )
        let signedDMG = root.appendingPathComponent("signed.dmg")
        try createDiskImage(sourceDirectory: signedDir, outputDMG: signedDMG)

        let provider = StubInstalledAppProvider(bundleURL: installedApp, version: "0.1.6", writable: true)
        let relauncher = RecordingRelaunchScheduler()
        let transport = StubReleaseTransport(localDMGURL: signedDMG)
        let updater = SystemAppUpdater(appProvider: provider, transport: transport, relauncher: relauncher)

        let badHashRelease = AvailableRelease(
            version: ReleaseVersion(parsing: "0.1.7")!,
            tagName: "v0.1.7",
            releasePageURL: URL(string: "https://github.com/lijigang/supervim/releases/tag/v0.1.7")!,
            asset: ReleaseAsset(
                name: "Supervim-0.1.7.dmg",
                downloadURL: URL(string: "https://github.com/lijigang/supervim/releases/download/v0.1.7/Supervim-0.1.7.dmg")!,
                sha256Hex: String(repeating: "0", count: 64)
            )
        )
        do {
            try await updater.installAndScheduleRelaunch(badHashRelease)
            XCTFail("expected checksumMismatch")
        } catch let AppUpdateError.checksumMismatch(expected, actual) {
            XCTAssertEqual(expected, String(repeating: "0", count: 64))
            XCTAssertNotEqual(actual, expected)
        }

        // Version mismatch: DMG says 0.1.7 in release metadata, but Info.plist inside says 0.1.8.
        let wrongVersionRelease = AvailableRelease(
            version: ReleaseVersion(parsing: "0.1.8")!,
            tagName: "v0.1.8",
            releasePageURL: URL(string: "https://github.com/lijigang/supervim/releases/tag/v0.1.8")!,
            asset: ReleaseAsset(
                name: "Supervim-0.1.8.dmg",
                downloadURL: URL(string: "https://github.com/lijigang/supervim/releases/download/v0.1.8/Supervim-0.1.8.dmg")!,
                sha256Hex: nil
            )
        )
        do {
            try await updater.installAndScheduleRelaunch(wrongVersionRelease)
            XCTFail("expected bundledVersionMismatch")
        } catch {
            XCTAssertEqual(error as? AppUpdateError, .bundledVersionMismatch(expected: "0.1.8", actual: "0.1.7"))
        }

        // Unsigned app inside DMG must be rejected before staging.
        let unsignedDir = root.appendingPathComponent("unsigned-src", isDirectory: true)
        try FileManager.default.createDirectory(at: unsignedDir, withIntermediateDirectories: true)
        try buildTestAppBundle(
            at: unsignedDir.appendingPathComponent("Supervim.app", isDirectory: true),
            version: "0.1.7",
            payload: "unsigned",
            sign: false
        )
        let unsignedDMG = root.appendingPathComponent("unsigned.dmg")
        try createDiskImage(sourceDirectory: unsignedDir, outputDMG: unsignedDMG)
        transport.localDMGURL = unsignedDMG

        let unsignedRelease = AvailableRelease(
            version: ReleaseVersion(parsing: "0.1.7")!,
            tagName: "v0.1.7",
            releasePageURL: URL(string: "https://github.com/lijigang/supervim/releases/tag/v0.1.7")!,
            asset: ReleaseAsset(
                name: "Supervim-0.1.7.dmg",
                downloadURL: URL(string: "https://github.com/lijigang/supervim/releases/download/v0.1.7/Supervim-0.1.7.dmg")!,
                sha256Hex: nil
            )
        )
        do {
            try await updater.installAndScheduleRelaunch(unsignedRelease)
            XCTFail("expected invalidCodeSignature")
        } catch let AppUpdateError.invalidCodeSignature(detail) {
            XCTAssertFalse(detail.isEmpty)
        }

        XCTAssertEqual(relauncher.calls, 0)
        let intactText = try String(
            contentsOf: installedApp.appendingPathComponent("Contents/MacOS/Supervim"),
            encoding: .utf8
        )
        XCTAssertTrue(intactText.contains("keep-0.1.6"))
    }

    private func buildTestAppBundle(
        at appURL: URL,
        bundleIdentifier: String = "com.lijigang.supervim",
        version: String,
        payload: String,
        sign: Bool
    ) throws {
        let contents = appURL.appendingPathComponent("Contents", isDirectory: true)
        let macOS = contents.appendingPathComponent("MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)

        let binary = macOS.appendingPathComponent("Supervim")
        let script = "#!/bin/sh\necho \"\(payload)\"\n"
        try Data(script.utf8).write(to: binary)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)

        let plist: [String: Any] = [
            "CFBundleIdentifier": bundleIdentifier,
            "CFBundleName": "Supervim",
            "CFBundleDisplayName": "Supervim",
            "CFBundleExecutable": "Supervim",
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": version,
            "CFBundleVersion": version,
            "LSMinimumSystemVersion": "13.0",
            "LSUIElement": true,
        ]
        let plistData = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try plistData.write(to: contents.appendingPathComponent("Info.plist"))

        if sign {
            try runChecked("/usr/bin/codesign", ["--force", "--sign", "-", "--timestamp=none", binary.path])
            try runChecked(
                "/usr/bin/codesign",
                ["--force", "--sign", "-", "--identifier", bundleIdentifier, "--timestamp=none", appURL.path]
            )
        }
    }

    private func createDiskImage(sourceDirectory: URL, outputDMG: URL) throws {
        try runChecked(
            "/usr/bin/hdiutil",
            [
                "create",
                "-volname", "Supervim",
                "-srcfolder", sourceDirectory.path,
                "-ov",
                "-format", "UDZO",
                outputDMG.path,
            ]
        )
    }

    private func runChecked(_ executable: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        let err = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = err
        try process.run()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            let message = String(data: errData, encoding: .utf8) ?? ""
            XCTFail("\(executable) \(arguments.joined(separator: " ")) failed (\(process.terminationStatus)): \(message)")
        }
    }
    #endif
}

private final class StubInstalledAppProvider: InstalledAppProviding, @unchecked Sendable {
    var bundleURL: URL
    var bundleIdentifier: String
    var version: String
    var writable: Bool
    var pid: Int32

    init(
        bundleURL: URL,
        bundleIdentifier: String = "com.lijigang.supervim",
        version: String,
        writable: Bool,
        pid: Int32 = 99_999
    ) {
        self.bundleURL = bundleURL
        self.bundleIdentifier = bundleIdentifier
        self.version = version
        self.writable = writable
        self.pid = pid
    }

    func currentInstalledApp() -> InstalledAppBundle {
        InstalledAppBundle(
            bundleURL: bundleURL,
            bundleIdentifier: bundleIdentifier,
            shortVersionString: version,
            processIdentifier: pid
        )
    }

    func isDirectoryWritable(atPath path: String) -> Bool {
        _ = path
        return writable
    }
}

private final class StubReleaseTransport: ReleaseTransporting, @unchecked Sendable {
    var metadataData: Data
    var metadataStatus: Int
    var localDMGURL: URL?
    var downloadStatus: Int
    private(set) var metadataCalls = 0
    private(set) var downloadCalls = 0

    init(
        metadataData: Data = Data(),
        metadataStatus: Int = 200,
        localDMGURL: URL? = nil,
        downloadStatus: Int = 200
    ) {
        self.metadataData = metadataData
        self.metadataStatus = metadataStatus
        self.localDMGURL = localDMGURL
        self.downloadStatus = downloadStatus
    }

    func fetchReleaseMetadata(from url: URL, userAgent: String) async throws -> (Data, Int) {
        _ = url
        _ = userAgent
        metadataCalls += 1
        return (metadataData, metadataStatus)
    }

    func downloadAsset(from url: URL, to destinationURL: URL, userAgent: String) async throws -> Int {
        _ = url
        _ = userAgent
        downloadCalls += 1
        if (200..<300).contains(downloadStatus), let localDMGURL {
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }
            try FileManager.default.copyItem(at: localDMGURL, to: destinationURL)
        }
        return downloadStatus
    }
}

private final class RecordingRelaunchScheduler: UpdateRelaunchScheduling, @unchecked Sendable {
    private(set) var calls = 0

    func scheduleReplacement(
        waitingForPID pid: Int32,
        targetAppURL: URL,
        stagedAppURL: URL,
        backupAppURL: URL,
        workDirectoryURL: URL
    ) throws {
        _ = pid
        _ = targetAppURL
        _ = stagedAppURL
        _ = backupAppURL
        _ = workDirectoryURL
        calls += 1
    }
}
