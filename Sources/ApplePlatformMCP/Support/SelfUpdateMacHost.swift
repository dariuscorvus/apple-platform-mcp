import CryptoKit
import Darwin
import Foundation
import Security

/// Updates the app bundle this executable runs from. The bundle keeps its path
/// and must keep satisfying its own designated requirement, because macOS ties
/// Automation, Calendar, Contacts, Reminders and Full Disk Access to it.
public final class SelfUpdateMacHost: SelfUpdateHost {
  private static let bundleIdentifier = "com.dariuscorvus.apple-platform-mcp"
  private static let appName = "apple-platform-mcp.app"

  private let installedApp: URL
  private let bundlePaths: Set<String>
  private let lockDescriptor: Int32

  public init(bundle: Bundle = .main) throws {
    let app = bundle.bundleURL.resolvingSymlinksInPath().standardizedFileURL
    guard app.pathExtension == "app", bundle.bundleIdentifier == Self.bundleIdentifier else {
      throw SelfUpdateError.unsupportedInstallation(
        "run the executable inside the installed \(Self.appName).")
    }
    guard geteuid() != 0 else {
      throw SelfUpdateError.unsupportedInstallation(
        "run the update as the user who owns the services, not as root.")
    }
    installedApp = app
    bundlePaths = [app.path, bundle.bundleURL.standardizedFileURL.path]

    let lock = FileManager.default.temporaryDirectory
      .appendingPathComponent("apple-platform-mcp-update.lock")
    lockDescriptor = open(lock.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard lockDescriptor >= 0, flock(lockDescriptor, LOCK_EX | LOCK_NB) == 0 else {
      if lockDescriptor >= 0 { close(lockDescriptor) }
      throw SelfUpdateError.alreadyRunning
    }
  }

  deinit { close(lockDescriptor) }

  public func installedVersion() throws -> SelfUpdateVersion {
    guard let version = Self.version(of: installedApp) else {
      throw SelfUpdateError.unsupportedInstallation("its version cannot be read.")
    }
    return version
  }

  // MARK: Release

  public func latestRelease() async throws -> SelfUpdateRelease {
    let address =
      "https://api.github.com/repos/\(SelfUpdateRelease.repository)/releases/latest"
    guard let url = URL(string: address) else {
      throw SelfUpdateError.releaseLookupFailed("the release address is invalid.")
    }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await URLSession.shared.data(for: request)
    } catch {
      throw SelfUpdateError.releaseLookupFailed("\(error.localizedDescription)")
    }
    switch (response as? HTTPURLResponse)?.statusCode {
    case 200: return try SelfUpdateRelease(gitHubResponse: data)
    case 404: throw SelfUpdateError.noPublishedRelease
    case let status:
      throw SelfUpdateError.releaseLookupFailed("GitHub answered with status \(status ?? 0).")
    }
  }

  public func prepare(_ release: SelfUpdateRelease) async throws -> SelfUpdateCandidate {
    // Check the installed identity first: without a stable one there is
    // nothing a candidate could be verified against.
    let requirement = try installedRequirement()

    // Staging beside the app keeps both on one volume for the atomic exchange.
    let work = installedApp.deletingLastPathComponent()
      .appendingPathComponent(".apple-platform-mcp-update-\(UUID().uuidString)")
    do {
      try FileManager.default.createDirectory(
        at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    } catch {
      throw SelfUpdateError.installFailed(
        "\(work.deletingLastPathComponent().path) is not writable.")
    }
    let candidate = SelfUpdateCandidate(
      app: work.appendingPathComponent(Self.appName), workDirectory: work)
    do {
      let image = work.appendingPathComponent(SelfUpdateRelease.diskImageName)
      let checksum = work.appendingPathComponent(SelfUpdateRelease.checksumName)
      try await download(release.checksumURL, to: checksum)
      try await download(release.diskImageURL, to: image)
      let expected = try SelfUpdateRelease.checksum(
        from: String(contentsOf: checksum, encoding: .utf8))
      guard try Self.sha256(of: image) == expected else {
        throw SelfUpdateError.checksumMismatch
      }
      try copyApp(from: image, to: candidate)
      try verify(candidate.app, version: release.version, requirement: requirement)
      return candidate
    } catch {
      discard(candidate)
      throw error
    }
  }

  private func download(_ url: URL, to destination: URL) async throws {
    do {
      let (file, response) = try await URLSession.shared.download(from: url)
      defer { try? FileManager.default.removeItem(at: file) }
      let status = (response as? HTTPURLResponse)?.statusCode ?? 0
      guard status == 200 else {
        throw SelfUpdateError.downloadFailed("GitHub answered with status \(status).")
      }
      try FileManager.default.moveItem(at: file, to: destination)
    } catch let error as SelfUpdateError {
      throw error
    } catch {
      throw SelfUpdateError.downloadFailed(error.localizedDescription)
    }
  }

  private func copyApp(from image: URL, to candidate: SelfUpdateCandidate) throws {
    let mount = candidate.workDirectory.appendingPathComponent("mount")
    try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: false)
    let attach = try Self.run(
      "/usr/bin/hdiutil",
      [
        "attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount.path, image.path,
      ])
    guard attach.status == 0 else {
      throw SelfUpdateError.untrustedCandidate("its disk image could not be opened.")
    }
    defer {
      if (try? Self.run("/usr/bin/hdiutil", ["detach", mount.path]))?.status != 0 {
        _ = try? Self.run("/usr/bin/hdiutil", ["detach", "-force", mount.path])
      }
    }
    let source = mount.appendingPathComponent(Self.appName)
    guard try Self.run("/usr/bin/ditto", [source.path, candidate.app.path]).status == 0 else {
      throw SelfUpdateError.untrustedCandidate("the app could not be copied from its disk image.")
    }
  }

  // MARK: Verification

  private func installedRequirement() throws -> SecRequirement {
    var information: CFDictionary?
    var requirement: SecRequirement?
    guard let code = Self.staticCode(at: installedApp),
      SecStaticCodeCheckValidity(code, Self.validationFlags, nil) == errSecSuccess,
      SecCodeCopySigningInformation(
        code, SecCSFlags(rawValue: kSecCSSigningInformation), &information) == errSecSuccess,
      let team = (information as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String,
      !team.isEmpty,
      SecCodeCopyDesignatedRequirement(code, [], &requirement) == errSecSuccess,
      let requirement
    else {
      throw SelfUpdateError.unsupportedInstallation(
        "it has no valid Developer ID signature, so macOS permissions could not be kept."
          + " Install a signed release once by hand.")
    }
    return requirement
  }

  private func verify(
    _ app: URL, version: SelfUpdateVersion, requirement: SecRequirement
  ) throws {
    guard (try? app.resourceValues(forKeys: [.isSymbolicLinkKey]))?.isSymbolicLink == false else {
      throw SelfUpdateError.untrustedCandidate("it is not an app bundle.")
    }
    guard let code = Self.staticCode(at: app),
      SecStaticCodeCheckValidity(code, Self.validationFlags, requirement) == errSecSuccess
    else {
      throw SelfUpdateError.untrustedCandidate(
        "its signature does not match the installed app, so macOS would drop its permissions.")
    }
    // The signature seals Info.plist, so this also rejects an older signed
    // build that was republished under a newer tag.
    guard Self.version(of: app) == version else {
      throw SelfUpdateError.untrustedCandidate("its version does not match the release.")
    }
    let executable = app.appendingPathComponent("Contents/MacOS/apple-platform-mcp")
    let launch = try Self.run(executable.path, ["--version"])
    guard launch.status == 0,
      launch.output.trimmingCharacters(in: .whitespacesAndNewlines) == version.description
    else {
      throw SelfUpdateError.untrustedCandidate("it does not start on this Mac.")
    }
  }

  private static var validationFlags: SecCSFlags {
    SecCSFlags(
      rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
  }

  private static func staticCode(at url: URL) -> SecStaticCode? {
    var code: SecStaticCode?
    return SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess ? code : nil
  }

  // MARK: Installation

  public func exchange(_ candidate: SelfUpdateCandidate) throws {
    // A dropped terminal must not interrupt the exchange, restart or rollback.
    for interruption in [SIGINT, SIGTERM, SIGHUP, SIGPIPE] { signal(interruption, SIG_IGN) }
    guard renamex_np(candidate.app.path, installedApp.path, UInt32(RENAME_SWAP)) == 0 else {
      throw SelfUpdateError.installFailed(String(cString: strerror(errno)) + ".")
    }
  }

  public func discard(_ candidate: SelfUpdateCandidate) {
    try? FileManager.default.removeItem(at: candidate.workDirectory)
  }

  // MARK: Services

  public func restartServices() async throws -> [String] {
    let domain = "gui/\(getuid())"
    let gateways = try managedGateways().filter {
      try Self.run("/bin/launchctl", ["print", "\(domain)/\($0.label)"]).status == 0
    }
    for gateway in gateways {
      if let port = gateway.backendPort { try await stopBackends(port: port) }
      guard
        try Self.run("/bin/launchctl", ["kickstart", "-k", "\(domain)/\(gateway.label)"]).status
          == 0
      else {
        throw SelfUpdateError.restartFailed("\(gateway.label) could not be restarted.")
      }
      if let port = gateway.backendPort {
        try await waitUntilLive(port: port, label: gateway.label)
      }
    }
    return gateways.map(\.label)
  }

  private func managedGateways() throws -> [SelfUpdateGateway] {
    let directory = FileManager.default.homeDirectoryForCurrentUser
      .appendingPathComponent("Library/LaunchAgents")
    let files =
      (try? FileManager.default.contentsOfDirectory(
        at: directory, includingPropertiesForKeys: nil)) ?? []
    return files.filter { $0.pathExtension == "plist" }
      .sorted { $0.path < $1.path }
      .compactMap { file in
        (try? Data(contentsOf: file)).flatMap {
          SelfUpdateGateway(launchAgent: $0, bundlePaths: bundlePaths)
        }
      }
  }

  private func stopBackends(port: Int) async throws {
    func running() throws -> [Int32] {
      SelfUpdateProcessList.backendIdentifiers(
        in: try Self.run("/bin/ps", ["-xww", "-o", "pid=,command="]).output,
        executablePaths: Set(bundlePaths.map { $0 + "/Contents/MacOS/apple-platform-mcp" }),
        port: port)
    }
    for identifier in try running() { kill(identifier, SIGTERM) }
    let deadline = Date().addingTimeInterval(20)
    while try !running().isEmpty {
      guard Date() < deadline else {
        throw SelfUpdateError.restartFailed("the running server did not stop.")
      }
      try await Task.sleep(nanoseconds: 250_000_000)
    }
  }

  private func waitUntilLive(port: Int, label: String) async throws {
    guard let url = URL(string: "http://127.0.0.1:\(port)/health/live") else { return }
    let request = URLRequest(
      url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
    let deadline = Date().addingTimeInterval(45)
    while Date() < deadline {
      if let (_, response) = try? await URLSession.shared.data(for: request),
        (response as? HTTPURLResponse)?.statusCode == 200
      {
        return
      }
      try await Task.sleep(nanoseconds: 500_000_000)
    }
    throw SelfUpdateError.restartFailed("the server behind \(label) did not become ready.")
  }

  // MARK: Helpers

  private static func version(of app: URL) -> SelfUpdateVersion? {
    guard let data = try? Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
      let plist = try? PropertyListSerialization.propertyList(from: data, format: nil)
        as? [String: Any],
      let value = plist["CFBundleShortVersionString"] as? String
    else { return nil }
    return SelfUpdateVersion(value)
  }

  private static func sha256(of file: URL) throws -> String {
    let handle = try FileHandle(forReadingFrom: file)
    defer { try? handle.close() }
    var hasher = SHA256()
    while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
      hasher.update(data: chunk)
    }
    return hasher.finalize().map { String(format: "%02x", $0) }.joined()
  }

  private static func run(
    _ executable: String, _ arguments: [String]
  ) throws -> (status: Int32, output: String) {
    let process = Process()
    let output = Pipe()
    process.executableURL = URL(fileURLWithPath: executable)
    process.arguments = arguments
    process.standardInput = FileHandle.nullDevice
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    return (process.terminationStatus, String(decoding: data, as: UTF8.self))
  }
}
