import XCTest
@testable import SupervimCore

final class AppUpdateTests: XCTestCase {
    func testReleaseVersionParsingNormalizationAndComparison() throws {
        let v016 = try XCTUnwrap(ReleaseVersion(parsing: "v0.1.6"))
        let plain016 = try XCTUnwrap(ReleaseVersion(parsing: " 0.1.6 "))
        let padded = try XCTUnwrap(ReleaseVersion(parsing: "V0.1.6.0"))
        let v0110 = try XCTUnwrap(ReleaseVersion(parsing: "0.1.10"))
        let v020 = try XCTUnwrap(ReleaseVersion(parsing: "0.2"))

        XCTAssertEqual(v016.rawValue, "0.1.6")
        XCTAssertEqual(v016.description, "0.1.6")
        XCTAssertEqual(v016, plain016)
        XCTAssertEqual(v016, padded)
        XCTAssertLessThan(v016, v0110)
        XCTAssertLessThan(v0110, v020)
        XCTAssertGreaterThan(v020, v016)

        for invalid in ["", "   ", "v", "V", "1.2.3.4.5", "0.1.a", "0..1", ".1.0", "1.0.", "-1.0.0"] {
            XCTAssertNil(ReleaseVersion(parsing: invalid), invalid)
        }
    }

    func testGitHubReleaseParserDecodesLatestDMGAndSHA256Digest() throws {
        let digest = "31477e69b82ecba7da3d5a0bd8b2699f8b121d865f5d46a4338cbdd4ea11c209"
        let json = """
        {
          "tag_name": "v0.1.7",
          "html_url": "https://github.com/lijigang/supervim/releases/tag/v0.1.7",
          "draft": false,
          "prerelease": false,
          "assets": [
            {
              "name": "checksums.txt",
              "browser_download_url": "https://github.com/lijigang/supervim/releases/download/v0.1.7/checksums.txt"
            },
            {
              "name": "Other.dmg",
              "browser_download_url": "https://github.com/lijigang/supervim/releases/download/v0.1.7/Other.dmg"
            },
            {
              "name": "Supervim-0.1.7.dmg",
              "browser_download_url": "https://objects.githubusercontent.com/github-production-release-asset/Supervim-0.1.7.dmg",
              "digest": "SHA256:\(digest.uppercased())"
            }
          ]
        }
        """
        let release = try GitHubReleaseParser.decodeLatestRelease(from: Data(json.utf8))
        XCTAssertEqual(release.version, ReleaseVersion(parsing: "0.1.7"))
        XCTAssertEqual(release.tagName, "v0.1.7")
        XCTAssertEqual(release.releasePageURL.absoluteString, "https://github.com/lijigang/supervim/releases/tag/v0.1.7")
        XCTAssertEqual(release.asset.name, "Supervim-0.1.7.dmg")
        XCTAssertEqual(release.asset.sha256Hex, digest)

        let fallbackJSON = """
        {
          "tag_name": "0.2.0",
          "html_url": "https://api.github.com/repos/lijigang/supervim/releases/1",
          "assets": [
            {
              "name": "Supervim.dmg",
              "browser_download_url": "https://githubusercontent.com/Supervim.dmg",
              "digest": "   "
            }
          ]
        }
        """
        let fallback = try GitHubReleaseParser.decodeLatestRelease(from: Data(fallbackJSON.utf8))
        XCTAssertEqual(fallback.version.rawValue, "0.2.0")
        XCTAssertEqual(fallback.asset.name, "Supervim.dmg")
        XCTAssertNil(fallback.asset.sha256Hex)
    }

    func testGitHubReleaseParserRejectsUnsafeOrIncompletePayloads() {
        XCTAssertThrowsError(try GitHubReleaseParser.decodeLatestRelease(from: Data("not-json".utf8))) {
            XCTAssertEqual($0 as? AppUpdateError, .malformedReleasePayload)
        }

        let draft = """
        {"tag_name":"v0.1.7","html_url":"https://github.com/o/r","draft":true,"assets":[]}
        """
        XCTAssertThrowsError(try GitHubReleaseParser.decodeLatestRelease(from: Data(draft.utf8))) {
            XCTAssertEqual($0 as? AppUpdateError, .draftOrPrerelease)
        }

        let prerelease = """
        {"tag_name":"v0.1.7","html_url":"https://github.com/o/r","prerelease":true,"assets":[]}
        """
        XCTAssertThrowsError(try GitHubReleaseParser.decodeLatestRelease(from: Data(prerelease.utf8))) {
            XCTAssertEqual($0 as? AppUpdateError, .draftOrPrerelease)
        }

        let badTag = """
        {"tag_name":"nightly","html_url":"https://github.com/o/r","assets":[]}
        """
        XCTAssertThrowsError(try GitHubReleaseParser.decodeLatestRelease(from: Data(badTag.utf8))) {
            XCTAssertEqual($0 as? AppUpdateError, .invalidReleaseVersion("nightly"))
        }

        let badPage = """
        {"tag_name":"v0.1.7","html_url":"http://github.com/o/r","assets":[]}
        """
        XCTAssertThrowsError(try GitHubReleaseParser.decodeLatestRelease(from: Data(badPage.utf8))) {
            XCTAssertEqual($0 as? AppUpdateError, .untrustedDownloadURL("http://github.com/o/r"))
        }

        let noDMG = """
        {"tag_name":"v0.1.7","html_url":"https://github.com/o/r","assets":[{"name":"src.zip","browser_download_url":"https://github.com/o/r/src.zip"}]}
        """
        XCTAssertThrowsError(try GitHubReleaseParser.decodeLatestRelease(from: Data(noDMG.utf8))) {
            XCTAssertEqual($0 as? AppUpdateError, .noDiskImageAsset)
        }

        let untrustedAsset = """
        {"tag_name":"v0.1.7","html_url":"https://github.com/o/r","assets":[{"name":"Supervim.dmg","browser_download_url":"https://evil.example.com/Supervim.dmg"}]}
        """
        XCTAssertThrowsError(try GitHubReleaseParser.decodeLatestRelease(from: Data(untrustedAsset.utf8))) {
            XCTAssertEqual($0 as? AppUpdateError, .untrustedDownloadURL("https://evil.example.com/Supervim.dmg"))
        }

        let badSchemeDigest = """
        {"tag_name":"v0.1.7","html_url":"https://github.com/o/r","assets":[{"name":"Supervim.dmg","browser_download_url":"https://github.com/o/r/Supervim.dmg","digest":"md5:1234"}]}
        """
        XCTAssertThrowsError(try GitHubReleaseParser.decodeLatestRelease(from: Data(badSchemeDigest.utf8))) {
            XCTAssertEqual($0 as? AppUpdateError, .invalidAssetDigest("md5:1234"))
        }

        let shortDigest = """
        {"tag_name":"v0.1.7","html_url":"https://github.com/o/r","assets":[{"name":"Supervim.dmg","browser_download_url":"https://github.com/o/r/Supervim.dmg","digest":"sha256:abcd"}]}
        """
        XCTAssertThrowsError(try GitHubReleaseParser.decodeLatestRelease(from: Data(shortDigest.utf8))) {
            XCTAssertEqual($0 as? AppUpdateError, .invalidAssetDigest("sha256:abcd"))
        }

        XCTAssertFalse(GitHubReleaseParser.isTrustedGitHubHTTPS(URL(string: "https:///path-only")!))
    }

    func testInstallTargetValidationRejectsNonBundleDiskImageTranslocationAndReadOnlyParent() throws {
        try InstallTargetValidation.validate(
            bundleURL: URL(fileURLWithPath: "/Applications/Supervim.app"),
            isParentWritable: true
        )

        XCTAssertThrowsError(
            try InstallTargetValidation.validate(
                bundleURL: URL(fileURLWithPath: "/usr/local/bin/Supervim"),
                isParentWritable: true
            )
        ) {
            XCTAssertEqual($0 as? AppUpdateError, .notInstalledInAppBundle)
        }

        XCTAssertThrowsError(
            try InstallTargetValidation.validate(
                bundleURL: URL(fileURLWithPath: "/Volumes/Supervim/Supervim.app"),
                isParentWritable: true
            )
        ) {
            XCTAssertEqual($0 as? AppUpdateError, .runningFromDiskImage)
        }

        XCTAssertThrowsError(
            try InstallTargetValidation.validate(
                bundleURL: URL(fileURLWithPath: "/private/var/folders/xx/yy/T/AppTranslocation/ABC/d/Supervim.app"),
                isParentWritable: true
            )
        ) {
            XCTAssertEqual($0 as? AppUpdateError, .runningFromTranslocatedPath)
        }

        XCTAssertThrowsError(
            try InstallTargetValidation.validate(
                bundleURL: URL(fileURLWithPath: "/Applications/Supervim.app"),
                isParentWritable: false
            )
        ) {
            XCTAssertEqual($0 as? AppUpdateError, .installLocationNotWritable("/Applications"))
        }
    }

    func testDesignatedRequirementPreservesStableCertificateAndAllowsUpgradeFromAdHoc() throws {
        let stableOutput = """
        Executable=/Applications/Supervim.app/Contents/MacOS/Supervim
        designated => identifier "com.lijigang.supervim" and certificate leaf = H"0123456789abcdef0123456789ABCDEF01234567"
        """
        let stable = DesignatedRequirement.parse(stableOutput)
        XCTAssertEqual(stable.identifier, "com.lijigang.supervim")
        XCTAssertEqual(stable.certificateLeafSHA1, "0123456789ABCDEF0123456789ABCDEF01234567")
        XCTAssertFalse(stable.hasCDHash)

        let adHocOutput = """
        Executable=/Applications/Supervim.app/Contents/MacOS/Supervim
        Identifier=com.lijigang.supervim
        designated => cdhash H"deadbeef"
        """
        let adHoc = DesignatedRequirement.parse(adHocOutput)
        XCTAssertEqual(adHoc.identifier, "com.lijigang.supervim")
        XCTAssertNil(adHoc.certificateLeafSHA1)
        XCTAssertTrue(adHoc.hasCDHash)

        let mismatchedHeader = DesignatedRequirement.parse("""
        Identifier=com.other.app
        designated => identifier "com.lijigang.supervim" and certificate leaf = H"0123456789abcdef"
        """)
        XCTAssertNil(mismatchedHeader.identifier)

        let badLeaf = DesignatedRequirement.parse(
            "designated => identifier \"com.lijigang.supervim\" and certificate leaf = H\"not-hex\""
        )
        XCTAssertNil(badLeaf.certificateLeafSHA1)

        let unclosed = DesignatedRequirement.parse("designated => identifier \"com.lijigang.supervim")
        XCTAssertNil(unclosed.identifier)

        try DesignatedRequirement.verifyUpgrade(
            installed: stable,
            candidate: stable,
            expectedBundleIdentifier: "com.lijigang.supervim"
        )
        try DesignatedRequirement.verifyUpgrade(
            installed: adHoc,
            candidate: stable,
            expectedBundleIdentifier: "com.lijigang.supervim"
        )
        try DesignatedRequirement.verifyUpgrade(
            installed: nil,
            candidate: adHoc,
            expectedBundleIdentifier: "com.lijigang.supervim"
        )

        let otherCert = DesignatedRequirement(
            identifier: "com.lijigang.supervim",
            certificateLeafSHA1: "FFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF",
            hasCDHash: false
        )
        XCTAssertThrowsError(
            try DesignatedRequirement.verifyUpgrade(
                installed: stable,
                candidate: otherCert,
                expectedBundleIdentifier: "com.lijigang.supervim"
            )
        ) {
            XCTAssertEqual($0 as? AppUpdateError, .signingIdentityChanged)
        }

        XCTAssertThrowsError(
            try DesignatedRequirement.verifyUpgrade(
                installed: stable,
                candidate: adHoc,
                expectedBundleIdentifier: "com.lijigang.supervim"
            )
        ) {
            XCTAssertEqual($0 as? AppUpdateError, .signingIdentityChanged)
        }

        let wrongBundle = DesignatedRequirement(
            identifier: "com.example.other",
            certificateLeafSHA1: stable.certificateLeafSHA1,
            hasCDHash: false
        )
        XCTAssertThrowsError(
            try DesignatedRequirement.verifyUpgrade(
                installed: stable,
                candidate: wrongBundle,
                expectedBundleIdentifier: "com.lijigang.supervim"
            )
        ) {
            XCTAssertEqual(
                $0 as? AppUpdateError,
                .bundleIdentifierMismatch(expected: "com.lijigang.supervim", actual: "com.example.other")
            )
        }
    }

    func testCheckOutcomeAlertsAndErrorMessagesCoverAllCases() throws {
        let v016 = try XCTUnwrap(ReleaseVersion(parsing: "0.1.6"))
        let v017 = try XCTUnwrap(ReleaseVersion(parsing: "0.1.7"))
        let release = AvailableRelease(
            version: v017,
            tagName: "v0.1.7",
            releasePageURL: URL(string: "https://github.com/lijigang/supervim/releases/tag/v0.1.7")!,
            asset: ReleaseAsset(
                name: "Supervim-0.1.7.dmg",
                downloadURL: URL(string: "https://github.com/lijigang/supervim/releases/download/v0.1.7/Supervim-0.1.7.dmg")!,
                sha256Hex: nil
            )
        )

        XCTAssertEqual(AppUpdateCheckOutcome.evaluate(currentVersion: v017, latest: release), .upToDate(current: v017))
        XCTAssertEqual(
            AppUpdateCheckOutcome.evaluate(currentVersion: v016, latest: release),
            .updateAvailable(current: v016, release: release)
        )

        let upToDate = AppUpdateAlert.upToDate(current: v016)
        XCTAssertTrue(upToDate.message.contains("0.1.6"))
        XCTAssertNil(upToDate.cancelButtonTitle)

        let available = AppUpdateAlert.updateAvailable(current: v016, release: release)
        XCTAssertTrue(available.title.contains("0.1.7"))
        XCTAssertTrue(available.message.contains("0.1.6"))
        XCTAssertEqual(available.cancelButtonTitle, "Cancel")

        let errors: [AppUpdateError] = [
            .notInstalledInAppBundle,
            .runningFromDiskImage,
            .runningFromTranslocatedPath,
            .installLocationNotWritable("/Applications"),
            .invalidCurrentVersion("bad"),
            .networkFailure("offline"),
            .httpStatus(503),
            .malformedReleasePayload,
            .draftOrPrerelease,
            .invalidReleaseVersion("nightly"),
            .noDiskImageAsset,
            .untrustedDownloadURL("http://example.com"),
            .invalidAssetDigest("bad"),
            .checksumMismatch(expected: "a", actual: "b"),
            .mountFailed("corrupt"),
            .missingAppInDiskImage,
            .bundleIdentifierMismatch(expected: "com.lijigang.supervim", actual: "com.other"),
            .bundledVersionMismatch(expected: "0.1.7", actual: "0.1.6"),
            .invalidCodeSignature("unsigned"),
            .signingIdentityChanged,
            .stagingFailed("disk full"),
            .relaunchFailed("spawn failed"),
        ]
        for error in errors {
            let alert = AppUpdateAlert.failed(error)
            XCTAssertEqual(alert.title, "Update Failed")
            XCTAssertFalse(alert.message.isEmpty)
            XCTAssertEqual(error.localizedDescription, error.userMessage)
        }
    }

    func testAppUpdateCoreSourceHasNoSystemUIOrNetworkFramework() throws {
        let url = repoRoot().appendingPathComponent("Sources/SupervimCore/AppUpdate.swift")
        let text = try String(contentsOf: url, encoding: .utf8)
        for token in ["URLSession", "import AppKit", "import CoreGraphics", "AXUIElement", "CGEvent", "print("] {
            XCTAssertFalse(text.contains(token), token)
        }
    }
}
