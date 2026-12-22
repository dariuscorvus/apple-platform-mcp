import Foundation

public enum SelfUpdateError: Error, Equatable, LocalizedError, Sendable {
  case noPublishedRelease
  case releaseLookupFailed(String)
  case invalidRelease(String)
  case unsupportedInstallation(String)
  case alreadyRunning
  case downloadFailed(String)
  case checksumMismatch
  case untrustedCandidate(String)
  case installFailed(String)
  case restartFailed(String)
  case rolledBack(reason: String, servicesRestarted: Bool)
  case rollbackFailed(reason: String, previousVersionPath: String)

  public var errorDescription: String? {
    switch self {
    case .noPublishedRelease:
      return "No published release is available yet. Nothing was changed."
    case .releaseLookupFailed(let detail):
      return "The latest release could not be determined: \(detail) Nothing was changed."
    case .invalidRelease(let detail):
      return "The latest release cannot be used: \(detail) Nothing was changed."
    case .unsupportedInstallation(let detail):
      return "This installation cannot update itself: \(detail)"
    case .alreadyRunning:
      return "Another update is already running."
    case .downloadFailed(let detail):
      return "The release could not be downloaded: \(detail) Nothing was changed."
    case .checksumMismatch:
      return "The downloaded release does not match its published checksum. Nothing was changed."
    case .untrustedCandidate(let detail):
      return "The downloaded app was rejected: \(detail) Nothing was changed."
    case .installFailed(let detail):
      return "The new version could not be installed: \(detail) The installed app was kept."
    case .restartFailed(let detail):
      return detail
    case .rolledBack(let reason, let servicesRestarted):
      return "The update was rolled back to the previous version: \(reason)"
        + (servicesRestarted
          ? " The previous version is running again."
          : " The previous version is installed, but its services did not restart.")
    case .rollbackFailed(let reason, let path):
      return "The update failed (\(reason)) and the previous version could not be restored."
        + " It is preserved at \(path)."
    }
  }
}

/// A release version such as `0.2.0`. Prerelease suffixes are not accepted:
/// `CFBundleShortVersionString` cannot represent them, so they could not be
/// compared with the installed app.
public struct SelfUpdateVersion: Comparable, CustomStringConvertible, Sendable {
  private let components: [Int]

  public init?(_ value: String) {
    let parts = value.split(separator: ".", omittingEmptySubsequences: false)
    guard parts.count == 3 else { return nil }
    var components: [Int] = []
    for part in parts {
      guard !part.isEmpty, part.allSatisfy({ $0.isASCII && $0.isNumber }), let number = Int(part)
      else { return nil }
      components.append(number)
    }
    self.components = components
  }

  public var description: String { components.map(String.init).joined(separator: ".") }

  public static func < (left: Self, right: Self) -> Bool {
    left.components.lexicographicallyPrecedes(right.components)
  }
}

public struct SelfUpdateRelease: Equatable, Sendable {
  public static let repository = "dariuscorvus/apple-platform-mcp"
  public static let diskImageName = "apple-platform-mcp.dmg"
  public static let checksumName = "apple-platform-mcp.dmg.sha256"

  public let version: SelfUpdateVersion
  public let diskImageURL: URL
  public let checksumURL: URL

  public init(version: SelfUpdateVersion, diskImageURL: URL, checksumURL: URL) {
    self.version = version
    self.diskImageURL = diskImageURL
    self.checksumURL = checksumURL
  }

  /// Decodes GitHub's "latest release" response.
  public init(gitHubResponse data: Data) throws {
    struct Response: Decodable {
      struct Asset: Decodable {
        let name: String
        let browser_download_url: String
      }
      let tag_name: String
      let assets: [Asset]
    }
    guard let response = try? JSONDecoder().decode(Response.self, from: data) else {
      throw SelfUpdateError.invalidRelease("GitHub returned an unexpected response.")
    }
    guard response.tag_name.hasPrefix("v"),
      let version = SelfUpdateVersion(String(response.tag_name.dropFirst()))
    else {
      throw SelfUpdateError.invalidRelease("its tag is not a version such as v1.2.3.")
    }
    func assetURL(_ name: String) throws -> URL {
      guard let asset = response.assets.first(where: { $0.name == name }) else {
        throw SelfUpdateError.invalidRelease("\(name) is missing.")
      }
      let prefix = "https://github.com/\(Self.repository)/releases/download/"
      guard asset.browser_download_url.hasPrefix(prefix),
        let url = URL(string: asset.browser_download_url)
      else {
        throw SelfUpdateError.invalidRelease("\(name) has an unexpected download address.")
      }
      return url
    }
    self.init(
      version: version,
      diskImageURL: try assetURL(Self.diskImageName),
      checksumURL: try assetURL(Self.checksumName))
  }

  /// Reads the digest from `shasum -a 256` output.
  public static func checksum(from contents: String) throws -> String {
    guard let digest = contents.split(whereSeparator: \.isWhitespace).first,
      digest.count == 64, digest.allSatisfy(\.isHexDigit)
    else {
      throw SelfUpdateError.invalidRelease("its checksum file is malformed.")
    }
    return digest.lowercased()
  }
}

/// A per-user LaunchAgent that runs the remote gateway against one app bundle.
public struct SelfUpdateGateway: Equatable, Sendable {
  public let label: String
  /// The loopback port of the app the gateway launches through Launch
  /// Services, or nil when the gateway owns the app as a stdio child.
  public let backendPort: Int?

  public init(label: String, backendPort: Int?) {
    self.label = label
    self.backendPort = backendPort
  }

  public init?(launchAgent data: Data, bundlePaths: Set<String>) {
    guard
      let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
        as? [String: Any],
      let label = plist["Label"] as? String,
      let environment = plist["EnvironmentVariables"] as? [String: String]
    else { return nil }

    func normalized(_ path: String) -> String {
      URL(fileURLWithPath: path).standardizedFileURL.path
    }
    if let bundle = environment["APPLE_PLATFORM_MCP_APP_BUNDLE"], !bundle.isEmpty {
      guard bundlePaths.contains(normalized(bundle)) else { return nil }
      let url = environment["APPLE_PLATFORM_MCP_LOCAL_HTTP_URL"] ?? "http://127.0.0.1:8765/mcp"
      guard let port = URLComponents(string: url)?.port else { return nil }
      self.init(label: label, backendPort: port)
    } else if let executable = environment["APPLE_PLATFORM_MCP_EXECUTABLE"],
      bundlePaths.contains(where: { normalized(executable).hasPrefix($0 + "/") })
    {
      self.init(label: label, backendPort: nil)
    } else {
      return nil
    }
  }
}

public enum SelfUpdateProcessList {
  /// Finds HTTP backends of this installation in `ps -o pid=,command=` output.
  /// Stdio servers belong to their MCP clients and are never matched.
  public static func backendIdentifiers(
    in output: String, executablePaths: Set<String>, port: Int
  ) -> [Int32] {
    output.split(separator: "\n").compactMap { line in
      let fields = line.drop(while: { $0 == " " })
        .split(separator: " ", maxSplits: 1, omittingEmptySubsequences: true)
      guard fields.count == 2, let identifier = Int32(fields[0]) else { return nil }
      let command = String(fields[1])
      let serve = " serve --transport streamable-http"
      guard let path = executablePaths.first(where: { command.hasPrefix($0 + serve) }) else {
        return nil
      }
      let arguments = command.dropFirst(path.count).split(separator: " ")
      let commandPort: Int?
      if let index = arguments.firstIndex(of: "--port") {
        commandPort = index + 1 < arguments.endIndex ? Int(arguments[index + 1]) : nil
      } else {
        commandPort = 8_765
      }
      return commandPort == port ? identifier : nil
    }
  }
}

/// A verified candidate next to the installed app. After `exchange` the same
/// location holds the previous version.
public struct SelfUpdateCandidate: Equatable, Sendable {
  public let app: URL
  public let workDirectory: URL

  public init(app: URL, workDirectory: URL) {
    self.app = app
    self.workDirectory = workDirectory
  }
}

public protocol SelfUpdateHost: Sendable {
  func installedVersion() throws -> SelfUpdateVersion
  func latestRelease() async throws -> SelfUpdateRelease
  /// Downloads and fully verifies a release without touching the installed app.
  func prepare(_ release: SelfUpdateRelease) async throws -> SelfUpdateCandidate
  /// Atomically exchanges the installed app and the candidate.
  func exchange(_ candidate: SelfUpdateCandidate) throws
  /// Restarts managed gateways and returns their labels once they are live.
  func restartServices() async throws -> [String]
  func discard(_ candidate: SelfUpdateCandidate)
}

public struct SelfUpdater: Sendable {
  public enum Outcome: Equatable, Sendable {
    case upToDate
    case available
    case updated
  }

  private let host: any SelfUpdateHost
  private let report: @Sendable (String) -> Void

  public init(host: any SelfUpdateHost, report: @escaping @Sendable (String) -> Void) {
    self.host = host
    self.report = report
  }

  @discardableResult
  public func run(checkOnly: Bool) async throws -> Outcome {
    let installed = try host.installedVersion()
    let release = try await host.latestRelease()
    guard release.version > installed else {
      report("Apple Platform MCP \(installed) is up to date (latest release: \(release.version)).")
      return .upToDate
    }
    if checkOnly {
      report("Apple Platform MCP \(release.version) is available (installed: \(installed)).")
      return .available
    }

    report("Downloading and verifying Apple Platform MCP \(release.version)...")
    let candidate = try await host.prepare(release)
    do {
      try host.exchange(candidate)
    } catch {
      host.discard(candidate)
      throw error
    }

    report("Installed \(release.version). Restarting services...")
    let services: [String]
    do {
      services = try await host.restartServices()
    } catch {
      try await rollBack(candidate, reason: error.localizedDescription)
    }
    host.discard(candidate)

    report("Updated Apple Platform MCP from \(installed) to \(release.version).")
    if services.isEmpty {
      report("No managed gateway was found.")
    } else {
      report("Restarted: \(services.joined(separator: ", ")).")
    }
    report("MCP clients that started the app themselves use the new version after a restart.")
    return .updated
  }

  private func rollBack(_ candidate: SelfUpdateCandidate, reason: String) async throws -> Never {
    do {
      try host.exchange(candidate)
    } catch {
      // The candidate location now holds the only copy of the previous version.
      throw SelfUpdateError.rollbackFailed(
        reason: reason, previousVersionPath: candidate.app.path)
    }
    host.discard(candidate)
    let restarted = (try? await host.restartServices()) != nil
    throw SelfUpdateError.rolledBack(reason: reason, servicesRestarted: restarted)
  }
}
