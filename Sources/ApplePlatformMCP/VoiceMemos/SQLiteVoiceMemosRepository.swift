import Darwin
import Foundation
import SQLite3

/// Read-only adapter for the Voice Memos library that iCloud syncs to the Mac.
///
/// Voice Memos has no scripting interface. Its Core Data store
/// (`CloudRecordings.db`) and audio files live in a group container that
/// macOS protects; the host process needs Full Disk Access. The store is
/// never opened in place: the database and its WAL file are copied into a
/// private temporary directory and the copy is queried, so the live library is
/// never locked or written.
public struct SQLiteVoiceMemosRepository: VoiceMemosRepository {
  public static let databaseName = "CloudRecordings.db"
  /// Core Data stores dates as seconds since 2001-01-01T00:00:00Z.
  static let coreDataEpoch = Date(timeIntervalSinceReferenceDate: 0)
  static let maximumMoovBytes = 32 * 1024 * 1024

  public static var defaultCandidates: [URL] {
    let home = FileManager.default.homeDirectoryForCurrentUser
    return [
      "Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings",
      "Library/Application Support/com.apple.voicememos/Recordings",
      "Library/Containers/com.apple.VoiceMemos/Data/Library/Application Support/Recordings",
    ].map { home.appendingPathComponent($0, isDirectory: true) }
  }

  let candidates: [URL]

  public init(recordingsDirectory: URL? = nil) {
    candidates = recordingsDirectory.map { [$0] } ?? Self.defaultCandidates
  }

  func directory() throws -> URL {
    var sawDenied = false
    for url in candidates {
      if access(url.appendingPathComponent(Self.databaseName).path, R_OK) == 0 { return url }
      // Protected group containers fail with EPERM until Full Disk Access is granted.
      if errno == EACCES || errno == EPERM { sawDenied = true }
    }
    throw VoiceMemosError(sawDenied ? "voiceMemosPermissionRequired" : "voiceMemosUnavailable")
  }

  public static func accessStatus(recordingsDirectory: URL? = nil) -> String {
    do {
      _ = try Self(recordingsDirectory: recordingsDirectory).directory()
      return "readable"
    } catch let error as VoiceMemosError {
      return error.code == "voiceMemosPermissionRequired" ? "permission_required" : "unavailable"
    } catch {
      return "unavailable"
    }
  }

  public func recordings(maximum: Int) async throws -> (
    rows: [VoiceMemosRecordingRow], total: Int
  ) {
    let dir = try directory()
    let fm = FileManager.default
    let snapshot = fm.temporaryDirectory.appendingPathComponent(
      "apple-platform-mcp-voicememos-" + UUID().uuidString, isDirectory: true)
    try fm.createDirectory(
      at: snapshot, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: snapshot) }
    // The shared-memory index is rebuilt by SQLite from the WAL; never copy it.
    for suffix in ["", "-wal"] {
      let source = dir.appendingPathComponent(Self.databaseName + suffix)
      guard fm.fileExists(atPath: source.path) else { continue }
      do {
        try fm.copyItem(at: source, to: snapshot.appendingPathComponent(Self.databaseName + suffix))
      } catch {
        throw VoiceMemosError(
          suffix.isEmpty ? "voiceMemosPermissionRequired" : "voiceMemosLibraryUnsupported")
      }
    }
    return try Self.query(
      database: snapshot.appendingPathComponent(Self.databaseName), maximum: maximum)
  }

  static func query(database: URL, maximum: Int) throws -> (
    rows: [VoiceMemosRecordingRow], total: Int
  ) {
    var connection: OpaquePointer?
    let status = sqlite3_open_v2(
      database.path, &connection, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
    guard let db = connection else { throw VoiceMemosError("voiceMemosUnavailable") }
    defer { sqlite3_close(db) }
    guard status == SQLITE_OK else { throw VoiceMemosError("voiceMemosLibraryUnsupported") }

    func columns(_ table: String) throws -> Set<String> {
      var names: Set<String> = []
      var statement: OpaquePointer?
      guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table))", -1, &statement, nil) == SQLITE_OK
      else { throw VoiceMemosError("voiceMemosLibraryUnsupported") }
      defer { sqlite3_finalize(statement) }
      while sqlite3_step(statement) == SQLITE_ROW {
        if let c = sqlite3_column_text(statement, 1) { names.insert(String(cString: c)) }
      }
      return names
    }

    let recording = try columns("ZCLOUDRECORDING")
    guard recording.contains("Z_PK"), recording.contains("ZDATE"), recording.contains("ZPATH")
    else { throw VoiceMemosError("voiceMemosLibraryUnsupported") }
    let folder = try columns("ZFOLDER")
    let titleColumns = ["ZENCRYPTEDTITLE", "ZCUSTOMLABEL"].filter(recording.contains)
    let title =
      titleColumns.isEmpty
      ? "NULL" : "COALESCE(" + titleColumns.map { "NULLIF(r.\($0), '')" }.joined(separator: ", ")
        + ")"
    let unique =
      recording.contains("ZUNIQUEID")
      ? "COALESCE(NULLIF(r.ZUNIQUEID, ''), 'pk:' || r.Z_PK)" : "'pk:' || r.Z_PK"
    let duration = recording.contains("ZDURATION") ? "r.ZDURATION" : "0"
    let joinFolder =
      recording.contains("ZFOLDER") && folder.contains("Z_PK")
      && folder.contains("ZENCRYPTEDNAME")
    let folderName = joinFolder ? "f.ZENCRYPTEDNAME" : "NULL"
    let join = joinFolder ? " LEFT JOIN ZFOLDER f ON f.Z_PK = r.ZFOLDER" : ""
    // Recordings in "Recently Deleted" carry an eviction date.
    let live = recording.contains("ZEVICTIONDATE") ? " WHERE r.ZEVICTIONDATE IS NULL" : ""

    var total = 0
    var countStatement: OpaquePointer?
    guard
      sqlite3_prepare_v2(
        db, "SELECT COUNT(*) FROM ZCLOUDRECORDING r" + live, -1, &countStatement, nil) == SQLITE_OK
    else { throw VoiceMemosError("voiceMemosLibraryUnsupported") }
    if sqlite3_step(countStatement) == SQLITE_ROW {
      total = Int(sqlite3_column_int64(countStatement, 0))
    }
    sqlite3_finalize(countStatement)

    let sql =
      "SELECT \(unique), \(title), r.ZDATE, \(duration), r.ZPATH, \(folderName)"
      + " FROM ZCLOUDRECORDING r" + join + live + " ORDER BY r.ZDATE DESC, r.Z_PK DESC LIMIT ?"
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else {
      throw VoiceMemosError("voiceMemosLibraryUnsupported")
    }
    defer { sqlite3_finalize(statement) }
    sqlite3_bind_int64(statement, 1, Int64(max(0, maximum)))
    func text(_ i: Int32) -> String? {
      guard sqlite3_column_type(statement, i) != SQLITE_NULL,
        let c = sqlite3_column_text(statement, i)
      else { return nil }
      return String(cString: c)
    }
    var rows: [VoiceMemosRecordingRow] = []
    while sqlite3_step(statement) == SQLITE_ROW {
      guard let id = text(0) else { continue }
      let date =
        sqlite3_column_type(statement, 2) == SQLITE_NULL
        ? nil
        : Date(timeIntervalSinceReferenceDate: sqlite3_column_double(statement, 2))
      let path = text(4)
      let fallback = path.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent }
      rows.append(
        .init(
          uniqueID: id, title: text(1) ?? fallback ?? "Untitled", recordedAt: date,
          durationSeconds: sqlite3_column_double(statement, 3), fileName: path,
          folder: text(5)))
    }
    return (rows, total)
  }

  /// Resolves a database path to a regular file inside the recordings folder.
  func audioURL(for row: VoiceMemosRecordingRow) -> URL? {
    guard let raw = row.fileName, !raw.isEmpty, let dir = try? directory() else { return nil }
    let name = URL(fileURLWithPath: raw).lastPathComponent
    guard !name.isEmpty, name != ".", name != "..", !name.hasPrefix(".") else { return nil }
    let url = dir.appendingPathComponent(name)
    var info = stat()
    guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
    return url
  }

  public func audioState(for row: VoiceMemosRecordingRow) async -> VoiceMemosAudioState {
    audioURL(for: row) == nil ? .notDownloaded : .local
  }

  public func transcriptPayload(for row: VoiceMemosRecordingRow) async throws -> Data? {
    guard let url = audioURL(for: row) else { return nil }
    guard let handle = try? FileHandle(forReadingFrom: url) else {
      throw VoiceMemosError("voiceMemosPermissionRequired")
    }
    defer { try? handle.close() }
    let size = Int((try? handle.seekToEnd()) ?? 0)
    var offset = 0
    // Walk top-level atoms by header only so large audio payloads are never read.
    while offset + 8 <= size {
      try handle.seek(toOffset: UInt64(offset))
      guard let head = try handle.read(upToCount: 16), head.count >= 8,
        let h = Self.fileHeader(head, available: size - offset)
      else { return nil }
      if h.type == "moov" {
        guard h.size <= Self.maximumMoovBytes else { return nil }
        try handle.seek(toOffset: UInt64(offset))
        guard let moov = try handle.read(upToCount: h.size), moov.count == h.size else {
          return nil
        }
        return VoiceMemosAtomReader.transcriptPayload(in: moov)
      }
      offset += h.size
    }
    return nil
  }

  /// Parses a top-level atom header when only its first 16 bytes are in memory,
  /// validating the declared size against the remaining file length.
  static func fileHeader(_ head: Data, available: Int) -> VoiceMemosAtomReader.Header? {
    var padded = head
    guard padded.count >= 8 else { return nil }
    padded.append(contentsOf: [UInt8](repeating: 0, count: max(0, 16 - padded.count)))
    let size32 = padded[0..<4].reduce(0) { $0 << 8 | Int($1) }
    guard let type = String(bytes: padded[4..<8], encoding: .ascii) else { return nil }
    var size = size32
    var headerSize = 8
    if size32 == 1 {
      guard head.count >= 16 else { return nil }
      size = padded[8..<16].reduce(0) { $0 << 8 | Int($1) }
      headerSize = 16
    } else if size32 == 0 {
      size = available
    }
    guard size >= headerSize, size <= available else { return nil }
    return .init(type: type, headerSize: headerSize, size: size)
  }
}
