import Foundation

/// Numeric dot-separated release version (1 to 4 parts), with an optional leading `v` stripped.
public struct ReleaseVersion: Comparable, Sendable, CustomStringConvertible {
    public let components: [Int]
    public let rawValue: String

    public init?(parsing string: String) {
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return nil
        }
        let body: Substring
        if trimmed.first == "v" || trimmed.first == "V" {
            body = trimmed.dropFirst()
        } else {
            body = trimmed[...]
        }
        let parts = body.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...4).contains(parts.count) else {
            return nil
        }
        var parsed: [Int] = []
        parsed.reserveCapacity(parts.count)
        for part in parts {
            guard !part.isEmpty,
                  part.allSatisfy({ $0 >= "0" && $0 <= "9" }),
                  let number = Int(part) else {
                return nil
            }
            parsed.append(number)
        }
        self.components = parsed
        self.rawValue = parsed.map(String.init).joined(separator: ".")
    }

    public var description: String {
        rawValue
    }

    public static func == (lhs: ReleaseVersion, rhs: ReleaseVersion) -> Bool {
        compare(lhs, rhs) == .orderedSame
    }

    public static func < (lhs: ReleaseVersion, rhs: ReleaseVersion) -> Bool {
        compare(lhs, rhs) == .orderedAscending
    }

    private static func compare(_ lhs: ReleaseVersion, _ rhs: ReleaseVersion) -> ComparisonResult {
        let count = max(lhs.components.count, rhs.components.count)
        for index in 0..<count {
            let left = index < lhs.components.count ? lhs.components[index] : 0
            let right = index < rhs.components.count ? rhs.components[index] : 0
            if left < right {
                return .orderedAscending
            }
            if left > right {
                return .orderedDescending
            }
        }
        return .orderedSame
    }
}

public struct ReleaseAsset: Equatable, Sendable {
    public var name: String
    public var downloadURL: URL
    public var sha256Hex: String?

    public init(name: String, downloadURL: URL, sha256Hex: String?) {
        self.name = name
        self.downloadURL = downloadURL
        self.sha256Hex = sha256Hex
    }
}

public struct AvailableRelease: Equatable, Sendable {
    public var version: ReleaseVersion
    public var tagName: String
    public var releasePageURL: URL
    public var asset: ReleaseAsset

    public init(version: ReleaseVersion, tagName: String, releasePageURL: URL, asset: ReleaseAsset) {
        self.version = version
        self.tagName = tagName
        self.releasePageURL = releasePageURL
        self.asset = asset
    }
}

public enum AppUpdateError: Error, LocalizedError, Equatable, Sendable {
    case notInstalledInAppBundle
    case runningFromDiskImage
    case runningFromTranslocatedPath
    case installLocationNotWritable(String)
    case invalidCurrentVersion(String)
    case networkFailure(String)
    case httpStatus(Int)
    case malformedReleasePayload
    case draftOrPrerelease
    case invalidReleaseVersion(String)
    case noDiskImageAsset
    case untrustedDownloadURL(String)
    case invalidAssetDigest(String)
    case checksumMismatch(expected: String, actual: String)
    case mountFailed(String)
    case missingAppInDiskImage
    case bundleIdentifierMismatch(expected: String, actual: String)
    case bundledVersionMismatch(expected: String, actual: String)
    case invalidCodeSignature(String)
    case signingIdentityChanged
    case stagingFailed(String)
    case relaunchFailed(String)

    public var errorDescription: String? {
        userMessage
    }

    public var userMessage: String {
        switch self {
        case .notInstalledInAppBundle:
            return "Supervim must be running from Supervim.app in Applications to update itself."
        case .runningFromDiskImage:
            return "Supervim is running from a mounted disk image. Drag Supervim.app into Applications and open it from there before updating."
        case .runningFromTranslocatedPath:
            return "macOS opened Supervim from a read-only quarantine location. Move Supervim.app into Applications in Finder and reopen it before updating."
        case .installLocationNotWritable(let directory):
            return "Supervim cannot write to \(directory). Move Supervim.app into Applications or check folder permissions."
        case .invalidCurrentVersion(let raw):
            return "The installed app version (\(raw)) could not be parsed."
        case .networkFailure(let detail):
            return "Could not reach GitHub Releases: \(detail)"
        case .httpStatus(let code):
            return "GitHub Releases returned HTTP \(code)."
        case .malformedReleasePayload:
            return "The release metadata from GitHub could not be read."
        case .draftOrPrerelease:
            return "The latest release on GitHub is marked as a draft or prerelease."
        case .invalidReleaseVersion(let tag):
            return "The latest release tag (\(tag)) is not a valid version number."
        case .noDiskImageAsset:
            return "The latest GitHub Release does not contain a DMG installer."
        case .untrustedDownloadURL(let url):
            return "Refused to download an update from an untrusted URL (\(url))."
        case .invalidAssetDigest(let digest):
            return "The release asset digest (\(digest)) is malformed."
        case .checksumMismatch:
            return "The downloaded DMG did not match the SHA-256 digest published on GitHub."
        case .mountFailed(let detail):
            return "Could not mount the downloaded DMG: \(detail)"
        case .missingAppInDiskImage:
            return "The downloaded DMG did not contain Supervim.app."
        case .bundleIdentifierMismatch(let expected, let actual):
            return "The downloaded app identifier (\(actual)) did not match \(expected)."
        case .bundledVersionMismatch(let expected, let actual):
            return "The downloaded app version (\(actual)) did not match release \(expected)."
        case .invalidCodeSignature(let detail):
            return "The downloaded app failed code-signature verification: \(detail)"
        case .signingIdentityChanged:
            return "The downloaded app is not signed with the same certificate as this copy. Updating was stopped so your Accessibility and Input Monitoring permissions are preserved."
        case .stagingFailed(let detail):
            return "Could not stage the updated app bundle: \(detail)"
        case .relaunchFailed(let detail):
            return "Could not launch the replacement installer: \(detail)"
        }
    }
}

public enum GitHubReleaseParser {
    public static let defaultLatestReleaseURL = URL(
        string: "https://api.github.com/repos/lijigang/supervim/releases/latest"
    )!

    public static func decodeLatestRelease(
        from data: Data,
        expectedAssetPrefix: String = "Supervim"
    ) throws -> AvailableRelease {
        let payload: WireRelease
        do {
            payload = try JSONDecoder().decode(WireRelease.self, from: data)
        } catch {
            throw AppUpdateError.malformedReleasePayload
        }
        if payload.draft == true || payload.prerelease == true {
            throw AppUpdateError.draftOrPrerelease
        }
        guard let version = ReleaseVersion(parsing: payload.tagName) else {
            throw AppUpdateError.invalidReleaseVersion(payload.tagName)
        }
        guard let pageURL = URL(string: payload.htmlURL), isTrustedGitHubHTTPS(pageURL) else {
            throw AppUpdateError.untrustedDownloadURL(payload.htmlURL)
        }
        let dmgAssets = payload.assets.filter { $0.name.lowercased().hasSuffix(".dmg") }
        let preferredName = "\(expectedAssetPrefix)-\(version.rawValue).dmg".lowercased()
        guard let chosen = dmgAssets.first(where: { $0.name.lowercased() == preferredName }) ?? dmgAssets.first else {
            throw AppUpdateError.noDiskImageAsset
        }
        guard let downloadURL = URL(string: chosen.browserDownloadURL), isTrustedGitHubHTTPS(downloadURL) else {
            throw AppUpdateError.untrustedDownloadURL(chosen.browserDownloadURL)
        }
        let sha256 = try parseSHA256Digest(chosen.digest)
        return AvailableRelease(
            version: version,
            tagName: payload.tagName,
            releasePageURL: pageURL,
            asset: ReleaseAsset(name: chosen.name, downloadURL: downloadURL, sha256Hex: sha256)
        )
    }

    public static func isTrustedGitHubHTTPS(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        return host == "github.com"
            || host.hasSuffix(".github.com")
            || host == "githubusercontent.com"
            || host.hasSuffix(".githubusercontent.com")
    }

    public static func parseSHA256Digest(_ raw: String?) throws -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("sha256:") else {
            throw AppUpdateError.invalidAssetDigest(trimmed)
        }
        let hex = String(lower.dropFirst("sha256:".count))
        guard hex.count == 64,
              hex.allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") }) else {
            throw AppUpdateError.invalidAssetDigest(trimmed)
        }
        return hex
    }
}

private struct WireRelease: Decodable {
    var tagName: String
    var htmlURL: String
    var draft: Bool?
    var prerelease: Bool?
    var assets: [WireAsset]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case htmlURL = "html_url"
        case draft
        case prerelease
        case assets
    }
}

private struct WireAsset: Decodable {
    var name: String
    var browserDownloadURL: String
    var digest: String?

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadURL = "browser_download_url"
        case digest
    }
}

public enum InstallTargetValidation {
    public static func validate(bundleURL: URL, isParentWritable: Bool) throws {
        let path = bundleURL.standardizedFileURL.path
        guard bundleURL.pathExtension.lowercased() == "app" else {
            throw AppUpdateError.notInstalledInAppBundle
        }
        if path.hasPrefix("/Volumes/") {
            throw AppUpdateError.runningFromDiskImage
        }
        if path.contains("/AppTranslocation/") {
            throw AppUpdateError.runningFromTranslocatedPath
        }
        let parent = bundleURL.standardizedFileURL.deletingLastPathComponent().path
        guard isParentWritable else {
            throw AppUpdateError.installLocationNotWritable(parent)
        }
    }
}

/// Parsed fields from `codesign -dv -r-` signature and designated requirement output.
public struct DesignatedRequirement: Equatable, Sendable {
    public var identifier: String?
    public var certificateLeafSHA1: String?
    public var hasCDHash: Bool

    public init(identifier: String?, certificateLeafSHA1: String?, hasCDHash: Bool) {
        self.identifier = identifier
        self.certificateLeafSHA1 = certificateLeafSHA1
        self.hasCDHash = hasCDHash
    }

    public static func parse(_ codesignOutput: String) -> DesignatedRequirement {
        let lines = codesignOutput.split(whereSeparator: \.isNewline).map(String.init)
        let designatedLine = lines.first(where: { $0.contains("designated =>") }) ?? codesignOutput
        let requirementIdentifier = extractQuotedToken(after: "identifier \"", in: designatedLine)
        let headerIdentifier = lines
            .first(where: { $0.hasPrefix("Identifier=") })
            .map { String($0.dropFirst("Identifier=".count)).trimmingCharacters(in: .whitespaces) }
            .flatMap { $0.isEmpty ? nil : $0 }

        let identifier: String?
        if let requirementIdentifier, let headerIdentifier, requirementIdentifier != headerIdentifier {
            identifier = nil
        } else {
            identifier = requirementIdentifier ?? headerIdentifier
        }

        let rawLeaf = extractQuotedToken(after: "certificate leaf = H\"", in: designatedLine)
        let leaf: String?
        if let rawLeaf,
           !rawLeaf.isEmpty,
           rawLeaf.allSatisfy({ ($0 >= "0" && $0 <= "9") || ($0 >= "a" && $0 <= "f") || ($0 >= "A" && $0 <= "F") }) {
            leaf = rawLeaf.uppercased()
        } else {
            leaf = nil
        }
        return DesignatedRequirement(
            identifier: identifier,
            certificateLeafSHA1: leaf,
            hasCDHash: designatedLine.contains("cdhash")
        )
    }

    public static func verifyUpgrade(
        installed: DesignatedRequirement?,
        candidate: DesignatedRequirement,
        expectedBundleIdentifier: String
    ) throws {
        guard candidate.identifier == expectedBundleIdentifier else {
            throw AppUpdateError.bundleIdentifierMismatch(
                expected: expectedBundleIdentifier,
                actual: candidate.identifier ?? ""
            )
        }
        if let installed,
           let installedLeaf = installed.certificateLeafSHA1,
           !installed.hasCDHash {
            guard candidate.certificateLeafSHA1 == installedLeaf, !candidate.hasCDHash else {
                throw AppUpdateError.signingIdentityChanged
            }
        }
    }

    private static func extractQuotedToken(after marker: String, in text: String) -> String? {
        guard let start = text.range(of: marker)?.upperBound else {
            return nil
        }
        let remainder = text[start...]
        guard let quote = remainder.firstIndex(of: "\"") else {
            return nil
        }
        return String(remainder[..<quote])
    }
}

public enum AppUpdateCheckOutcome: Equatable, Sendable {
    case upToDate(current: ReleaseVersion)
    case updateAvailable(current: ReleaseVersion, release: AvailableRelease)

    public static func evaluate(currentVersion current: ReleaseVersion, latest: AvailableRelease) -> AppUpdateCheckOutcome {
        if latest.version > current {
            return .updateAvailable(current: current, release: latest)
        }
        return .upToDate(current: current)
    }
}

public struct AppUpdateAlert: Equatable, Sendable {
    public var title: String
    public var message: String
    public var primaryButtonTitle: String
    public var cancelButtonTitle: String?

    public init(
        title: String,
        message: String,
        primaryButtonTitle: String,
        cancelButtonTitle: String? = nil
    ) {
        self.title = title
        self.message = message
        self.primaryButtonTitle = primaryButtonTitle
        self.cancelButtonTitle = cancelButtonTitle
    }

    public static func upToDate(current: ReleaseVersion) -> AppUpdateAlert {
        AppUpdateAlert(
            title: "You’re up to date",
            message: "Supervim \(current.rawValue) is currently the newest version available.",
            primaryButtonTitle: "OK"
        )
    }

    public static func updateAvailable(current: ReleaseVersion, release: AvailableRelease) -> AppUpdateAlert {
        AppUpdateAlert(
            title: "Supervim \(release.version.rawValue) is available",
            message: "You currently have Supervim \(current.rawValue). Download, verify signature, and relaunch now?",
            primaryButtonTitle: "Install and Relaunch",
            cancelButtonTitle: "Cancel"
        )
    }

    public static func failed(_ error: AppUpdateError) -> AppUpdateAlert {
        AppUpdateAlert(
            title: "Update Failed",
            message: error.userMessage,
            primaryButtonTitle: "OK"
        )
    }
}

public protocol AppUpdating: Sendable {
    func checkForUpdates() async throws -> AppUpdateCheckOutcome
    func installAndScheduleRelaunch(_ release: AvailableRelease) async throws
}
