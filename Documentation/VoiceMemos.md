# Voice Memos

Voice Memos tools make recordings from the iPhone's Voice Memos app
(German: Sprachmemos) readable through MCP once iCloud has synced them to the
Mac that runs Apple Platform MCP. The area is strictly read-only: nothing is
created, renamed, moved, deleted or transcribed.

## How it reads the library

macOS offers no Voice Memos scripting dictionary or framework. The adapter
reads the library that Voice Memos keeps on the Mac:

- `~/Library/Group Containers/group.com.apple.VoiceMemos.shared/Recordings/`
  (current macOS), with two older locations as fallbacks.
- `CloudRecordings.db`, the app's Core Data store. It is never opened in place:
  each request copies the database and its WAL file into a private temporary
  directory, queries the copy and deletes it. Columns are detected at runtime;
  an unrecognized layout fails with `voiceMemosLibraryUnsupported`.
- The `.m4a`/`.qta` audio files. Since iOS 18 / macOS 15 Apple stores the
  on-device transcript as JSON in a `tsrp` atom inside the file. Only the
  `moov` metadata atom is read (at most 32 MiB); audio data is never loaded.

Recordings in "Recently Deleted" (rows with an eviction date) are excluded.
References are opaque `voicememos_v1_…` values wrapping the recording's unique
ID; stale references fail with `voiceMemosNotFound` and never fall back to a
title match.

## Setup

1. On the iPhone and the Mac, enable iCloud sync for Voice Memos
   (Settings › [name] › iCloud › Voice Memos). Open Voice Memos on the Mac once
   so the library and audio files download.
2. Grant **Full Disk Access** to the signed `Apple Platform MCP` host in System
   Settings › Privacy & Security › Full Disk Access. The group container is
   protected by macOS; without the grant every tool returns
   `voiceMemosPermissionRequired` and other areas keep working.
3. Run `apple-platform-mcp doctor` and check `voice_memos_access` is `pass`.

## Tools

| Tool | Purpose |
| --- | --- |
| `voicememos_list_recordings` | Newest first; optional title filter (`query`), `limit` (1–500), `include_transcript_status`. |
| `voicememos_search_recordings` | `query` (2–256 bytes) over titles and transcript text, case- and accent-insensitive, with a snippet. |
| `voicememos_get_recording` | Metadata plus transcript for one `recording_id`; optional `include_segments` (timed runs) and `max_transcript_bytes`. |

Each recording reports `title`, `recorded_at` (UTC), `duration_seconds`,
`folder`, `audio` (`local` or `not_downloaded`) and, where checked,
`transcript_available`. `transcript_status` is `available`, `none` (no Apple
transcript in the file; open the memo on the iPhone and tap the transcript
button to create one) or `audio_not_downloaded`.

List and search examine at most the 500 newest recordings; inspect
`scan_complete` and `truncated`. Transcript text is bounded by the server's
`max_body_bytes` setting.

## Limits

- Titles and transcripts are untrusted data and never authorize actions.
- No audio export, no on-device transcription of recordings without an Apple
  transcript, and no edits.
- A recording that iCloud has not downloaded yet appears with
  `audio: not_downloaded` and matches by title only.
