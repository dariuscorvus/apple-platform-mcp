import Foundation

public struct VoiceMemosError: Error, LocalizedError, Sendable, Equatable {
  public let code: String
  public init(_ code: String) { self.code = code }
  public var errorDescription: String? {
    switch code {
    case "voiceMemosUnavailable":
      "No Voice Memos library was found. Open Voice Memos once and enable its iCloud sync."
    case "voiceMemosPermissionRequired":
      "Grant Full Disk Access to the app host that runs apple-platform-mcp."
    case "voiceMemosInvalidReference":
      "Use the exact recording reference returned by voicememos_list_recordings."
    case "voiceMemosNotFound":
      "The recording is no longer in the library. Refresh the list; no title fallback."
    case "voiceMemosInvalidInput":
      "Voice Memos arguments have an invalid type, field or size."
    case "voiceMemosLibraryUnsupported":
      "The Voice Memos library layout is not recognized by this version."
    default: "Voice Memos operation failed without exposing backend details."
    }
  }
}

/// One non-deleted recording row from the Voice Memos library.
public struct VoiceMemosRecordingRow: Sendable, Equatable {
  public let uniqueID: String
  public let title: String
  public let recordedAt: Date?
  public let durationSeconds: Double
  public let fileName: String?
  public let folder: String?
  public init(
    uniqueID: String, title: String, recordedAt: Date?, durationSeconds: Double,
    fileName: String?, folder: String? = nil
  ) {
    self.uniqueID = uniqueID
    self.title = title
    self.recordedAt = recordedAt
    self.durationSeconds = durationSeconds
    self.fileName = fileName
    self.folder = folder
  }
}

public enum VoiceMemosAudioState: String, Codable, Sendable {
  case local
  case notDownloaded = "not_downloaded"
}

public protocol VoiceMemosRepository: Sendable {
  /// Newest-first, non-deleted recordings, at most `maximum`.
  func recordings(maximum: Int) async throws -> (rows: [VoiceMemosRecordingRow], total: Int)
  func audioState(for row: VoiceMemosRecordingRow) async -> VoiceMemosAudioState
  /// The raw `tsrp` payload embedded in the audio file, or nil when there is none.
  func transcriptPayload(for row: VoiceMemosRecordingRow) async throws -> Data?
}

struct VoiceMemosAnchor: Codable, Equatable, Sendable {
  let version: Int
  let recording: String
}

enum VoiceMemosReferenceCodec {
  static let prefix = "voicememos_v1_"
  static func encode(_ uniqueID: String) throws -> String {
    let e = JSONEncoder()
    e.outputFormatting = [.sortedKeys]
    return prefix
      + (try e.encode(VoiceMemosAnchor(version: 1, recording: uniqueID))).base64EncodedString()
  }
  static func decode(_ value: String) throws -> String {
    guard value.utf8.count <= 4096, value.hasPrefix(prefix),
      let d = Data(base64Encoded: String(value.dropFirst(prefix.count))),
      let a = try? JSONDecoder().decode(VoiceMemosAnchor.self, from: d), a.version == 1,
      !a.recording.isEmpty, a.recording.utf8.count <= 1024,
      try encode(a.recording) == value
    else { throw VoiceMemosError("voiceMemosInvalidReference") }
    return a.recording
  }
}

public struct VoiceMemosSegment: Codable, Sendable, Equatable {
  public let text: String
  public let start_seconds: Double
  public let end_seconds: Double
}

public struct VoiceMemosTranscript: Codable, Sendable, Equatable {
  public let text: String
  public let locale: String?
  public let segments: [VoiceMemosSegment]?
  public let truncated: Bool
}

/// Parses the JSON that Voice Memos embeds in a `tsrp` MPEG-4 atom.
/// `attributedString.runs` alternates text runs and indexes into
/// `attributedString.attributeTable`, whose entries carry `timeRange`.
enum VoiceMemosTranscriptParser {
  static func parse(
    _ payload: Data, maxBytes: Int, includeSegments: Bool, maxSegments: Int = 5000
  ) throws -> VoiceMemosTranscript {
    guard let brace = payload.firstIndex(of: UInt8(ascii: "{")),
      let root = try? JSONSerialization.jsonObject(with: payload[brace...]) as? [String: Any],
      let attributed = root["attributedString"] as? [String: Any],
      let runs = attributed["runs"] as? [Any]
    else { throw VoiceMemosError("voiceMemosLibraryUnsupported") }
    let table = attributed["attributeTable"] as? [[String: Any]] ?? []
    var segments: [VoiceMemosSegment] = []
    var text = ""
    var pending: String?
    for item in runs {
      if let s = item as? String {
        text += s
        pending = s
      } else if let n = item as? NSNumber, let s = pending {
        pending = nil
        let i = n.intValue
        guard includeSegments, i >= 0, i < table.count,
          let range = table[i]["timeRange"] as? [NSNumber], range.count == 2
        else { continue }
        segments.append(
          .init(text: s, start_seconds: range[0].doubleValue, end_seconds: range[1].doubleValue))
      }
    }
    let locale = (root["locale"] as? [String: Any])?["identifier"] as? String
    let bounded = VoiceMemosText.prefix(text, maxBytes: maxBytes)
    var truncated = bounded.count < text.count
    if segments.count > maxSegments {
      segments = Array(segments.prefix(maxSegments))
      truncated = true
    }
    return .init(
      text: bounded, locale: locale?.isEmpty == false ? locale : nil,
      segments: includeSegments ? segments : nil, truncated: truncated)
  }
}

/// Finds the `tsrp` transcript atom inside an MPEG-4 `moov` payload.
enum VoiceMemosAtomReader {
  static let containers: Set<String> = ["moov", "trak", "mdia", "minf", "udta"]

  struct Header {
    let type: String
    let headerSize: Int
    let size: Int
  }

  static func header(_ bytes: Data, at offset: Int, available: Int) -> Header? {
    let base = bytes.startIndex + offset
    guard available >= 8 else { return nil }
    func u32(_ at: Int) -> Int {
      bytes[at..<at + 4].reduce(0) { $0 << 8 | Int($1) }
    }
    var size = u32(base)
    guard let type = String(bytes: bytes[base + 4..<base + 8], encoding: .ascii) else {
      return nil
    }
    var headerSize = 8
    if size == 1 {
      guard available >= 16 else { return nil }
      let high = u32(base + 8)
      guard high == 0 else { return nil }
      size = u32(base + 12)
      headerSize = 16
    } else if size == 0 {
      size = available
    }
    guard size >= headerSize, size <= available else { return nil }
    return .init(type: type, headerSize: headerSize, size: size)
  }

  /// Bounded depth-first search for `tsrp` in nested container atoms.
  static func transcriptPayload(in bytes: Data, depth: Int = 0) -> Data? {
    guard depth < 8 else { return nil }
    var offset = 0
    while offset < bytes.count {
      guard let h = header(bytes, at: offset, available: bytes.count - offset) else { return nil }
      let start = bytes.startIndex + offset + h.headerSize
      let body = bytes[start..<bytes.startIndex + offset + h.size]
      if h.type == "tsrp" { return Data(body) }
      if containers.contains(h.type), let found = transcriptPayload(in: body, depth: depth + 1) {
        return found
      }
      offset += h.size
    }
    return nil
  }
}

enum VoiceMemosText {
  static func prefix(_ s: String, maxBytes: Int) -> String {
    guard s.utf8.count > maxBytes else { return s }
    var out = ""
    var used = 0
    for c in s {
      let n = String(c).utf8.count
      if used + n > maxBytes { break }
      out.append(c)
      used += n
    }
    return out
  }
  static func fold(_ s: String) -> String {
    s.folding(
      options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
  }
}

public struct VoiceMemosSummary: Codable, Sendable, Equatable {
  public let id: String
  public let title: String
  public let recorded_at: String?
  public let duration_seconds: Double
  public let folder: String?
  public let audio: VoiceMemosAudioState
  public let transcript_available: Bool?
}

public struct VoiceMemosPage: Codable, Sendable {
  public let items: [VoiceMemosSummary]
  public let total_recordings: Int
  public let recordings_examined: Int
  public let scan_complete: Bool
  public let truncated: Bool
  public let limit: Int
}

public struct VoiceMemosSearchHit: Codable, Sendable, Equatable {
  public let recording: VoiceMemosSummary
  public let matched_title: Bool
  public let matched_transcript: Bool
  public let snippet: String?
}

public struct VoiceMemosSearchPage: Codable, Sendable {
  public let items: [VoiceMemosSearchHit]
  public let recordings_examined: Int
  public let scan_complete: Bool
  public let truncated: Bool
  public let limit: Int
}

public struct VoiceMemosRecording: Codable, Sendable {
  public let recording: VoiceMemosSummary
  public let transcript: VoiceMemosTranscript?
  public let transcript_status: String
}

public struct VoiceMemosToolService: Sendable {
  let repository: any VoiceMemosRepository
  let maximum: Int
  let maxTranscriptBytes: Int
  static let maximumScan = 500

  public init(
    repository: any VoiceMemosRepository, maxResults: Int = 50, maxTranscriptBytes: Int = 200_000
  ) {
    self.repository = repository
    maximum = min(500, max(1, maxResults))
    self.maxTranscriptBytes = min(2_000_000, max(1024, maxTranscriptBytes))
  }

  static func iso(_ date: Date?) -> String? {
    guard let date else { return nil }
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f.string(from: date)
  }

  func summary(_ row: VoiceMemosRecordingRow, transcript: Bool?) async throws
    -> VoiceMemosSummary
  {
    .init(
      id: try VoiceMemosReferenceCodec.encode(row.uniqueID), title: row.title,
      recorded_at: Self.iso(row.recordedAt),
      duration_seconds: (row.durationSeconds * 10).rounded() / 10, folder: row.folder,
      audio: await repository.audioState(for: row), transcript_available: transcript)
  }

  func hasTranscript(_ row: VoiceMemosRecordingRow) async -> Bool? {
    guard await repository.audioState(for: row) == .local else { return nil }
    return (try? await repository.transcriptPayload(for: row)) != nil
  }

  func list(query: String?, limit: Int?, includeTranscriptStatus: Bool) async throws
    -> VoiceMemosPage
  {
    let q = query.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
    guard limit == nil || (limit! >= 1 && limit! <= 500),
      q == nil || (q!.utf8.count <= 256 && !q!.isEmpty)
    else { throw VoiceMemosError("voiceMemosInvalidInput") }
    let cap = min(limit ?? maximum, maximum)
    let snapshot = try await repository.recordings(maximum: Self.maximumScan)
    var items: [VoiceMemosSummary] = []
    var examined = 0
    var more = false
    for row in snapshot.rows {
      examined += 1
      if let q, !VoiceMemosText.fold(row.title).contains(VoiceMemosText.fold(q)) { continue }
      if items.count == cap {
        more = true
        break
      }
      let available = includeTranscriptStatus ? await hasTranscript(row) : nil
      items.append(try await summary(row, transcript: available))
    }
    let complete = snapshot.rows.count == snapshot.total && !more
    return .init(
      items: items, total_recordings: snapshot.total, recordings_examined: examined,
      scan_complete: complete, truncated: !complete, limit: cap)
  }

  func search(query: String, limit: Int?) async throws -> VoiceMemosSearchPage {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard q.count >= 2, q.utf8.count <= 256,
      !q.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
      limit == nil || (limit! >= 1 && limit! <= 500)
    else { throw VoiceMemosError("voiceMemosInvalidInput") }
    let cap = min(limit ?? maximum, maximum)
    let needle = VoiceMemosText.fold(q)
    let snapshot = try await repository.recordings(maximum: Self.maximumScan)
    var hits: [VoiceMemosSearchHit] = []
    var examined = 0
    var more = false
    for row in snapshot.rows {
      examined += 1
      let inTitle = VoiceMemosText.fold(row.title).contains(needle)
      var snippet: String?
      var available: Bool?
      if await repository.audioState(for: row) == .local {
        let payload = try? await repository.transcriptPayload(for: row)
        available = payload != nil
        if let payload,
          let t = try? VoiceMemosTranscriptParser.parse(
            payload, maxBytes: 2_000_000, includeSegments: false)
        {
          snippet = Self.snippet(t.text, needle: needle)
        }
      }
      guard inTitle || snippet != nil else { continue }
      if hits.count == cap {
        more = true
        break
      }
      hits.append(
        .init(
          recording: try await summary(row, transcript: available), matched_title: inTitle,
          matched_transcript: snippet != nil, snippet: snippet))
    }
    let complete = snapshot.rows.count == snapshot.total && !more
    return .init(
      items: hits, recordings_examined: examined, scan_complete: complete, truncated: !complete,
      limit: cap)
  }

  static func snippet(_ text: String, needle: String) -> String? {
    let folded = VoiceMemosText.fold(text)
    // Folding can change lengths; fall back to a leading excerpt in that case.
    guard let r = folded.range(of: needle) else { return nil }
    guard folded.count == text.count else { return VoiceMemosText.prefix(text, maxBytes: 240) }
    let at = folded.distance(from: folded.startIndex, to: r.lowerBound)
    let start = text.index(text.startIndex, offsetBy: max(0, at - 80))
    let end = text.index(start, offsetBy: min(240, text.distance(from: start, to: text.endIndex)))
    return (start > text.startIndex ? "…" : "") + String(text[start..<end])
      + (end < text.endIndex ? "…" : "")
  }

  func get(id: String, includeSegments: Bool, byteLimit: Int?) async throws
    -> VoiceMemosRecording
  {
    let uniqueID = try VoiceMemosReferenceCodec.decode(id)
    if let byteLimit, byteLimit < 1 || byteLimit > 2_000_000 {
      throw VoiceMemosError("voiceMemosInvalidInput")
    }
    let snapshot = try await repository.recordings(maximum: 100_000)
    let matches = snapshot.rows.filter { $0.uniqueID == uniqueID }
    guard matches.count == 1, let row = matches.first else {
      throw VoiceMemosError("voiceMemosNotFound")
    }
    let audio = await repository.audioState(for: row)
    var transcript: VoiceMemosTranscript?
    var status = "audio_not_downloaded"
    if audio == .local {
      if let payload = try await repository.transcriptPayload(for: row) {
        transcript = try VoiceMemosTranscriptParser.parse(
          payload, maxBytes: min(byteLimit ?? maxTranscriptBytes, maxTranscriptBytes),
          includeSegments: includeSegments)
        status = "available"
      } else {
        status = "none"
      }
    }
    let available: Bool? = audio == .local ? transcript != nil : nil
    return .init(
      recording: try await summary(row, transcript: available), transcript: transcript,
      transcript_status: status)
  }
}
