import Foundation
import MCP
import SQLite3
import Testing

#if !XCODE_COMBINED_TEST_TARGET
  @testable import ApplePlatformMCPKit
#endif

private func atom(_ type: String, _ body: Data) -> Data {
  var size = UInt32(8 + body.count).bigEndian
  var out = Data(bytes: &size, count: 4)
  out.append(Data(type.utf8))
  out.append(body)
  return out
}

private func transcriptJSON(_ runs: String, locale: String = "de_DE") -> Data {
  Data(
    """
    {"attributedString":{"attributeTable":[{"timeRange":[0,1.5]},{"timeRange":[1.5,3.25]}],\
    "runs":\(runs)},"locale":{"identifier":"\(locale)","current":0}}
    """.utf8)
}

private func audioFile(transcript: Data?, viaMdia: Bool = false) -> Data {
  var udta = Data()
  if let transcript { udta = atom("udta", atom("tsrp", transcript)) }
  let trakBody =
    atom("tkhd", Data(count: 12)) + (viaMdia ? atom("mdia", udta) : udta)
  return atom("ftyp", Data("M4A ".utf8)) + atom("mdat", Data(count: 4096))
    + atom("moov", atom("mvhd", Data(count: 16)) + atom("trak", trakBody))
}

private struct VoiceMemosLibrary {
  let directory: URL

  init() throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(
      "voicememos-test-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    var db: OpaquePointer?
    #expect(
      sqlite3_open(directory.appendingPathComponent("CloudRecordings.db").path, &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    let sql = """
      CREATE TABLE ZFOLDER (Z_PK INTEGER PRIMARY KEY, ZENCRYPTEDNAME VARCHAR);
      CREATE TABLE ZCLOUDRECORDING (Z_PK INTEGER PRIMARY KEY, ZUNIQUEID VARCHAR,
        ZENCRYPTEDTITLE VARCHAR, ZCUSTOMLABEL VARCHAR, ZDATE TIMESTAMP, ZDURATION FLOAT,
        ZPATH VARCHAR, ZEVICTIONDATE TIMESTAMP, ZFOLDER INTEGER);
      INSERT INTO ZFOLDER VALUES (1, 'Ideen');
      INSERT INTO ZCLOUDRECORDING VALUES
        (1, 'u-old', 'Einkauf', NULL, 700000000, 12.04, '20230101 120000.m4a', NULL, NULL),
        (2, 'u-new', NULL, 'Projekt Idee', 788000000, 61.5, '20251221 090000.m4a', NULL, 1),
        (3, 'u-gone', 'Gelöscht', NULL, 788000001, 3, 'deleted.m4a', 788000100, NULL),
        (4, 'u-cloud', 'Nur iCloud', NULL, 750000000, 8, 'missing.m4a', NULL, NULL),
        (5, 'u-escape', 'Pfad', NULL, 740000000, 8, '../escape.m4a', NULL, NULL);
      """
    #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    try audioFile(transcript: nil).write(
      to: directory.appendingPathComponent("20230101 120000.m4a"))
    try audioFile(
      transcript: transcriptJSON(#"["Hallo Welt, ",0,"Müller anrufen.",1]"#), viaMdia: true
    ).write(to: directory.appendingPathComponent("20251221 090000.m4a"))
    try audioFile(transcript: nil).write(
      to: directory.deletingLastPathComponent().appendingPathComponent("escape.m4a"))
  }

  var service: VoiceMemosToolService {
    .init(repository: SQLiteVoiceMemosRepository(recordingsDirectory: directory))
  }
}

@Suite("Voice Memos parsing and references")
struct VoiceMemosParsingTests {
  @Test func referencesAreCanonicalAndTamperEvident() throws {
    let id = try VoiceMemosReferenceCodec.encode("u-new")
    #expect(try VoiceMemosReferenceCodec.decode(id) == "u-new")
    for bad in ["", "u-new", "voicememos_v1_", "voicememos_v1_!!", id + "A", "contacts_v1_" + id] {
      #expect(throws: VoiceMemosError("voiceMemosInvalidReference")) {
        try VoiceMemosReferenceCodec.decode(bad)
      }
    }
  }

  @Test func findsTranscriptAtomInEitherLayout() throws {
    let json = transcriptJSON(#"["a",0]"#)
    for viaMdia in [false, true] {
      let file = audioFile(transcript: json, viaMdia: viaMdia)
      #expect(VoiceMemosAtomReader.transcriptPayload(in: file) == json)
    }
    #expect(VoiceMemosAtomReader.transcriptPayload(in: audioFile(transcript: nil)) == nil)
    #expect(VoiceMemosAtomReader.transcriptPayload(in: Data([0, 0, 0, 99, 0x6D])) == nil)
  }

  @Test func parsesTextSegmentsLocaleAndBounds() throws {
    let json = transcriptJSON(#"["Hallo Welt, ",0,"Müller anrufen.",1]"#)
    let t = try VoiceMemosTranscriptParser.parse(json, maxBytes: 1000, includeSegments: true)
    #expect(t.text == "Hallo Welt, Müller anrufen.")
    #expect(t.locale == "de_DE")
    #expect(t.segments?.count == 2)
    #expect(
      t.segments?.last
        == VoiceMemosSegment(text: "Müller anrufen.", start_seconds: 1.5, end_seconds: 3.25))
    #expect(t.truncated == false)
    let short = try VoiceMemosTranscriptParser.parse(json, maxBytes: 14, includeSegments: false)
    #expect(short.text == "Hallo Welt, M")
    #expect(short.truncated)
    #expect(short.segments == nil)
    #expect(throws: VoiceMemosError("voiceMemosLibraryUnsupported")) {
      try VoiceMemosTranscriptParser.parse(
        Data("tsrp{}".utf8), maxBytes: 10, includeSegments: false)
    }
  }
}

@Suite("Voice Memos library adapter")
struct VoiceMemosLibraryTests {
  @Test func listsLiveRecordingsNewestFirstWithFolderAndAudioState() async throws {
    let library = try VoiceMemosLibrary()
    let page = try await library.service.list(
      query: nil, limit: nil, includeTranscriptStatus: true)
    #expect(page.total_recordings == 4)
    #expect(page.items.map(\.title) == ["Projekt Idee", "Nur iCloud", "Pfad", "Einkauf"])
    #expect(page.items[0].folder == "Ideen")
    #expect(page.items[0].transcript_available == true)
    #expect(page.items[0].recorded_at == "2025-12-21T08:53:20Z")
    #expect(page.items[1].audio == .notDownloaded)
    #expect(page.items[2].audio == .notDownloaded)
    #expect(page.items[3].transcript_available == false)
    #expect(page.scan_complete)
    let filtered = try await library.service.list(
      query: "IDEE", limit: 1, includeTranscriptStatus: false)
    #expect(filtered.items.map(\.title) == ["Projekt Idee"])
    #expect(filtered.items[0].transcript_available == nil)
  }

  @Test func readsTranscriptByExactReference() async throws {
    let library = try VoiceMemosLibrary()
    let id = try VoiceMemosReferenceCodec.encode("u-new")
    let r = try await library.service.get(id: id, includeSegments: true, byteLimit: nil)
    #expect(r.transcript_status == "available")
    #expect(r.transcript?.text == "Hallo Welt, Müller anrufen.")
    #expect(r.transcript?.segments?.count == 2)
    let none = try await library.service.get(
      id: try VoiceMemosReferenceCodec.encode("u-old"), includeSegments: false, byteLimit: nil)
    #expect(none.transcript_status == "none")
    let cloud = try await library.service.get(
      id: try VoiceMemosReferenceCodec.encode("u-cloud"), includeSegments: false, byteLimit: nil)
    #expect(cloud.transcript_status == "audio_not_downloaded")
    for gone in ["u-gone", "missing"] {
      await #expect(throws: VoiceMemosError("voiceMemosNotFound")) {
        try await library.service.get(
          id: try VoiceMemosReferenceCodec.encode(gone), includeSegments: false, byteLimit: nil)
      }
    }
  }

  @Test func searchesTitlesAndTranscriptsAccentInsensitively() async throws {
    let library = try VoiceMemosLibrary()
    let page = try await library.service.search(query: "muller", limit: nil)
    #expect(page.items.count == 1)
    #expect(page.items[0].matched_transcript)
    #expect(page.items[0].matched_title == false)
    #expect(page.items[0].snippet == "Hallo Welt, Müller anrufen.")
    let title = try await library.service.search(query: "einkauf", limit: nil)
    #expect(title.items.map(\.recording.title) == ["Einkauf"])
    await #expect(throws: VoiceMemosError("voiceMemosInvalidInput")) {
      try await library.service.search(query: "x", limit: nil)
    }
  }

  @Test func missingLibraryIsUnavailable() async throws {
    let service = VoiceMemosToolService(
      repository: SQLiteVoiceMemosRepository(
        recordingsDirectory: URL(fileURLWithPath: "/nonexistent-" + UUID().uuidString)))
    await #expect(throws: VoiceMemosError("voiceMemosUnavailable")) {
      try await service.list(query: nil, limit: nil, includeTranscriptStatus: false)
    }
  }

  @Test func catalogIsStrictAndReadOnly() {
    #expect(VoiceMemosMCPTools.tools.count == 3)
    for tool in VoiceMemosMCPTools.tools {
      #expect(tool.name.hasPrefix("voicememos_"))
      #expect(tool.annotations.readOnlyHint == true)
      #expect(tool.annotations.destructiveHint == false)
      #expect(tool.inputSchema.objectValue?["additionalProperties"]?.boolValue == false)
    }
  }

  @Test func inMemoryProtocolRoutesReadsAndRejectsUnknownArguments() async throws {
    let library = try VoiceMemosLibrary()
    let server = await ApplePlatformMCPServer(
      service: MailToolService(repository: ContactsEmptyMailRepository()),
      voiceMemosService: library.service
    ).makeServer()
    let (ct, st) = await InMemoryTransport.createConnectedPair()
    let task = Task { try await server.start(transport: st) }
    let client = Client(name: "voicememos-test", version: "1")
    _ = try await client.connect(transport: ct)
    #expect(
      try await client.listTools().tools.filter { $0.name.hasPrefix("voicememos_") }.count == 3)
    #expect(try await client.callTool(name: "voicememos_list_recordings").isError != true)
    #expect(
      try await client.callTool(
        name: "voicememos_search_recordings", arguments: ["query": .string("welt")]
      ).isError != true)
    #expect(
      try await client.callTool(
        name: "voicememos_get_recording",
        arguments: [
          "recording_id": .string(try VoiceMemosReferenceCodec.encode("u-new")),
          "include_segments": .bool(true),
        ]
      ).isError != true)
    #expect(
      try await client.callTool(
        name: "voicememos_list_recordings", arguments: ["extra": .bool(true)]
      ).isError == true)
    #expect(
      try await client.callTool(name: "voicememos_delete_recording", arguments: [:]).isError
        == true)
    await client.disconnect()
    await server.stop()
    _ = try await task.value
  }
}
