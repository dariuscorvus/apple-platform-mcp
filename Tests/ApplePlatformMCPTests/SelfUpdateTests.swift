import Foundation
import Testing

#if !XCODE_COMBINED_TEST_TARGET
  import ApplePlatformMCPKit
#endif

@Suite("Self-update")
struct SelfUpdateTests {
  private static let prefix =
    "https://github.com/dariuscorvus/apple-platform-mcp/releases/download/v0.10.0/"
  private static let bundle = "/Users/me/Applications/apple-platform-mcp.app"

  private static func response(tag: String = "v0.10.0", prefix: String = prefix) -> Data {
    Data(
      """
      {"tag_name": "\(tag)", "assets": [
        {"name": "apple-platform-mcp.dmg",
         "browser_download_url": "\(prefix)apple-platform-mcp.dmg"},
        {"name": "apple-platform-mcp.dmg.sha256",
         "browser_download_url": "\(prefix)apple-platform-mcp.dmg.sha256"}]}
      """.utf8)
  }

  @Test("parses the update and version commands")
  func parsesCommands() throws {
    #expect(try ApplePlatformMCPCommand.parse(["--update"]) == .update(checkOnly: false))
    #expect(try ApplePlatformMCPCommand.parse(["--update", "--check"]) == .update(checkOnly: true))
    #expect(try ApplePlatformMCPCommand.parse(["--version"]) == .version)
    #expect(throws: MailError.self) {
      try ApplePlatformMCPCommand.parse(["--update", "--force"])
    }
    #expect(throws: MailError.self) { try ApplePlatformMCPCommand.parse(["--version", "x"]) }
  }

  @Test("compares versions numerically and rejects anything else")
  func comparesVersions() throws {
    let older = try #require(SelfUpdateVersion("0.9.12"))
    let newer = try #require(SelfUpdateVersion("0.10.0"))
    #expect(older < newer)
    #expect(newer.description == "0.10.0")
    for invalid in ["", "1", "1.2", "1.2.3.4", "1.2.3-rc.1", "1..3", "-1.2.3", "1.2.x"] {
      #expect(SelfUpdateVersion(invalid) == nil)
    }
  }

  @Test("accepts only complete releases of this repository")
  func decodesRelease() throws {
    let release = try SelfUpdateRelease(gitHubResponse: Self.response())
    #expect(release.version.description == "0.10.0")
    #expect(release.diskImageURL.absoluteString == Self.prefix + "apple-platform-mcp.dmg")

    let rejected = [
      Data("{}".utf8),
      Data(#"{"tag_name": "v0.10.0", "assets": []}"#.utf8),
      Self.response(tag: "v0.10.0-rc.1"),
      Self.response(prefix: "https://example.com/"),
      Self.response(prefix: "https://github.com/someone/else/releases/download/v0.10.0/"),
    ]
    for data in rejected {
      #expect(throws: SelfUpdateError.self) { try SelfUpdateRelease(gitHubResponse: data) }
    }
  }

  @Test("reads the checksum sidecar")
  func readsChecksum() throws {
    let digest = String(repeating: "Ab", count: 32)
    #expect(
      try SelfUpdateRelease.checksum(from: digest + "  /tmp/apple-platform-mcp.dmg\n")
        == digest.lowercased())
    #expect(throws: SelfUpdateError.self) { try SelfUpdateRelease.checksum(from: "abc  file") }
    #expect(throws: SelfUpdateError.self) { try SelfUpdateRelease.checksum(from: "") }
  }

  @Test("finds only gateways that use the updated bundle")
  func matchesGateways() throws {
    func gateway(_ environment: [String: String]) throws -> SelfUpdateGateway? {
      let data = try PropertyListSerialization.data(
        fromPropertyList: ["Label": "gateway", "EnvironmentVariables": environment],
        format: .xml, options: 0)
      return SelfUpdateGateway(launchAgent: data, bundlePaths: [Self.bundle])
    }
    #expect(
      try gateway(["APPLE_PLATFORM_MCP_APP_BUNDLE": Self.bundle + "/"])
        == SelfUpdateGateway(label: "gateway", backendPort: 8_765))
    #expect(
      try gateway([
        "APPLE_PLATFORM_MCP_APP_BUNDLE": Self.bundle,
        "APPLE_PLATFORM_MCP_LOCAL_HTTP_URL": "http://127.0.0.1:9000/mcp",
      ]) == SelfUpdateGateway(label: "gateway", backendPort: 9_000))
    #expect(
      try gateway([
        "APPLE_PLATFORM_MCP_EXECUTABLE": Self.bundle + "/Contents/MacOS/apple-platform-mcp"
      ]) == SelfUpdateGateway(label: "gateway", backendPort: nil))
    #expect(try gateway(["APPLE_PLATFORM_MCP_APP_BUNDLE": "/tmp/other.app"]) == nil)
    #expect(try gateway([:]) == nil)
  }

  @Test("stops only this installation's HTTP backend on the gateway port")
  func matchesBackends() {
    let executable = Self.bundle + "/Contents/MacOS/apple-platform-mcp"
    let output = """
        11 \(executable) serve --transport streamable-http --host 127.0.0.1 --port 8765
        12 \(executable) serve --transport streamable-http
        13 \(executable) serve --transport streamable-http --host 127.0.0.1 --port 9000
        14 \(executable) serve --transport stdio
        15 \(executable)
        16 \(executable) --update
        17 /tmp/other.app/Contents/MacOS/apple-platform-mcp serve --transport streamable-http
      18 grep \(executable) serve --transport streamable-http
      """
    #expect(
      SelfUpdateProcessList.backendIdentifiers(
        in: output, executablePaths: [executable], port: 8_765) == [11, 12])
  }

  @Test("does nothing without a newer release")
  func skipsCurrentVersion() async throws {
    for installed in ["0.10.0", "0.11.0"] {
      let host = FakeUpdateHost(installed: installed)
      #expect(try await SelfUpdater(host: host) { _ in }.run(checkOnly: false) == .upToDate)
      #expect(host.events == [])
    }
  }

  @Test("check mode never downloads")
  func checksOnly() async throws {
    let host = FakeUpdateHost()
    #expect(try await SelfUpdater(host: host) { _ in }.run(checkOnly: true) == .available)
    #expect(host.events == [])
  }

  @Test("installs, restarts and cleans up")
  func updates() async throws {
    let host = FakeUpdateHost()
    #expect(try await SelfUpdater(host: host) { _ in }.run(checkOnly: false) == .updated)
    #expect(host.events == ["prepare", "exchange", "restart", "discard"])
  }

  @Test("restores the previous version when services do not come back")
  func rollsBack() async {
    let host = FakeUpdateHost(failingRestarts: 1)
    await #expect(
      throws: SelfUpdateError.rolledBack(reason: "not ready", servicesRestarted: true)
    ) {
      try await SelfUpdater(host: host) { _ in }.run(checkOnly: false)
    }
    #expect(host.events == ["prepare", "exchange", "restart", "exchange", "discard", "restart"])
  }

  @Test("keeps the previous version when it cannot be restored")
  func preservesPreviousVersion() async {
    let host = FakeUpdateHost(failingRestarts: 1, failingExchange: 2)
    await #expect(
      throws: SelfUpdateError.rollbackFailed(
        reason: "not ready", previousVersionPath: "/work/new.app")
    ) {
      try await SelfUpdater(host: host) { _ in }.run(checkOnly: false)
    }
    #expect(host.events == ["prepare", "exchange", "restart", "exchange"])
  }

  @Test("removes the candidate when the exchange fails")
  func cleansUpFailedExchange() async {
    let host = FakeUpdateHost(failingExchange: 1)
    await #expect(throws: SelfUpdateError.installFailed("denied")) {
      try await SelfUpdater(host: host) { _ in }.run(checkOnly: false)
    }
    #expect(host.events == ["prepare", "exchange", "discard"])
  }
}

private final class FakeUpdateHost: SelfUpdateHost, @unchecked Sendable {
  private let installed: String
  private let failingRestarts: Int
  private let failingExchange: Int?
  // Only touched sequentially by one SelfUpdater run.
  private(set) var events: [String] = []

  init(installed: String = "0.9.0", failingRestarts: Int = 0, failingExchange: Int? = nil) {
    self.installed = installed
    self.failingRestarts = failingRestarts
    self.failingExchange = failingExchange
  }

  func installedVersion() throws -> SelfUpdateVersion {
    try #require(SelfUpdateVersion(installed))
  }

  func latestRelease() async throws -> SelfUpdateRelease {
    SelfUpdateRelease(
      version: try #require(SelfUpdateVersion("0.10.0")),
      diskImageURL: URL(fileURLWithPath: "/dmg"), checksumURL: URL(fileURLWithPath: "/sha"))
  }

  func prepare(_ release: SelfUpdateRelease) async throws -> SelfUpdateCandidate {
    events.append("prepare")
    return SelfUpdateCandidate(
      app: URL(fileURLWithPath: "/work/new.app"), workDirectory: URL(fileURLWithPath: "/work"))
  }

  func exchange(_ candidate: SelfUpdateCandidate) throws {
    events.append("exchange")
    if events.filter({ $0 == "exchange" }).count == failingExchange {
      throw SelfUpdateError.installFailed("denied")
    }
  }

  func restartServices() async throws -> [String] {
    events.append("restart")
    if events.filter({ $0 == "restart" }).count <= failingRestarts {
      throw SelfUpdateError.restartFailed("not ready")
    }
    return ["gateway"]
  }

  func discard(_ candidate: SelfUpdateCandidate) { events.append("discard") }
}
