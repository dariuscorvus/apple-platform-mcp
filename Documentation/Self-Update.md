# Self-update

The installed app can replace itself with the latest published release:

```sh
APP="$HOME/Applications/apple-platform-mcp.app/Contents/MacOS/apple-platform-mcp"
"$APP" --update --check   # only report whether a newer release exists
"$APP" --update           # download, verify, install and restart
"$APP" --version
```

Run it on the Mac that hosts the app, as the user who owns the services. It
refuses to run as root and allows one update at a time.

## What an update does

1. Reads GitHub's latest release. Prereleases and drafts are ignored, and a
   release is only installed when its version is higher than the installed one.
2. Downloads the DMG next to the installed app and checks its SHA-256 sidecar.
3. Requires the new app to satisfy the **installed app's designated
   requirement** (same bundle identifier and Developer ID team), to carry the
   released version and to start on this Mac.
4. Exchanges both apps atomically. The installation path does not change.
5. Stops the running loopback backend and restarts each loaded LaunchAgent in
   `~/Library/LaunchAgents` whose `APPLE_PLATFORM_MCP_APP_BUNDLE` or
   `APPLE_PLATFORM_MCP_EXECUTABLE` refers to this app.
6. Waits for the loopback backend's `/health/live`. If a service does not come
   back, the previous app is restored and the services are restarted with it.

Configuration, policies, journals and LaunchAgents are never changed. Stdio
servers started by an MCP client keep running until that client restarts them.

## macOS permissions

macOS ties Automation, Calendar, Contacts, Reminders and Full Disk Access to
the app's designated requirement. Step 3 checks exactly that, and the path stays
the same, so existing grants are expected to survive. Unsigned and ad-hoc builds
cannot update themselves, because no later build could match their identity.

If macOS blocks the exchange, allow the terminal application under **System
Settings -> Privacy & Security -> App Management** and run the update again.

## Limits

- **Published releases are required.** The [release workflow](../.github/workflows/release.yml)
  needs its signing and notarization secrets, using the same Developer ID team
  as the installed app. A release must increase `CFBundleShortVersionString` and
  `ApplePlatformMCPBuildProvenance.serverVersion` together; CI compares them.
- A build that predates `--update` has to be replaced by hand once.
- **The gateway code is not updated.** `Remote/dist/main.js` runs from its own
  checkout. When a release changes `Remote/`, update and rebuild it there as
  described in [Remote deployment](Remote-Deployment.md).
- Updating is deliberately not an MCP tool. The gateway is reachable remotely,
  and its tools must not be able to replace the code that enforces policy.
