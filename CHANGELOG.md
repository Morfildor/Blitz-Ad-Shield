# Changelog

All notable changes to Blitz Ad Shield are documented here.

## [0.8.0] - 2026-12-14

### Changed
- Ad requests are now blocked by intercepting only the URLs on the block list (`Fetch.enable` with patterns) instead of asking Blitz to report every network request. In a test session this cut the traffic between Blitz and Shield from about 2,400 messages (3.7 MB) to about 50 in the first 35 seconds, with the same requests blocked. If interception is refused, Shield falls back to the previous method by itself; `-LegacyBlocking` forces it.
- Faster start: the launcher no longer waits for an update check before opening Blitz. A downloaded update is still installed first; the check for new versions now runs in the background about 20 seconds after start. With nothing to install, the launcher opens the tray directly.
- Shield's compiled helpers are cached in `%LOCALAPPDATA%\BlitzAdShield\Cache`, saving a compile on every start.
- New tray menu in Blitz's colours with a status header (Protected, Ready, Reconnecting, Not protected, ...), the number of blocked ad requests, and a status badge on the tray icon. Left-click opens the menu too. Follows the Windows light or dark app theme.
- Clearer prompts: plain dialogs with named buttons instead of Yes/No message boxes, and worker log lines with timestamps and plain wording.
- If Blitz is already running without Shield, Shield now offers to restart it with ad blocking instead of failing with an error. Shield still never closes Blitz unless you choose that.
- Starting Shield a second time no longer does nothing: it shows the running status, or starts Blitz if Shield was idle.
- When Blitz quits, Shield notices within about five seconds instead of up to thirty.

### Fixed
- When Blitz kept running after Shield lost its connection, the tray reported a clean stop. It now shows **Not protected** and offers a restart.
- The log folder grew without limit. Shield keeps the 15 most recent sessions (30 days at most) and the three most recent update backups.
- `updater.log` was written as UTF-16 and unreadable in some editors. It is now UTF-8 with timestamps.

### Added
- `-Mode Install` for the updater: installs an already downloaded update without using the network.
- `tests/Test-Tray.ps1`: checks that the tray still understands every status line the worker prints, plus log clean-up, run in CI.

## [0.7.2] - 2026-11-28

### Fixed
- Ads returned on the first launch after Blitz installed one of its own updates. Blitz restarts itself as `Blitz.exe --updated`, and that process does not inherit the private pipe. Shield now detects this restart in the first minutes after it launched Blitz, closes only that unprotected Blitz, and launches it again through the pipe, once per launch.

## [0.7.1] - 2026-11-09

### Changed
- New logo with a transparent background: a shield-shaped tray icon (16-256 px) that reads on light and dark taskbars, plus the README and website.

## [0.7.0] - 2026-11-09

### Security
- Shield now connects to Blitz over a private pipe (`--remote-debugging-pipe`) by default. No localhost debugging port is opened, so other programs can no longer reach Blitz through Shield.
- If the pipe cannot start, the worker falls back to the localhost port and says so in the log. `"connectionMode": "port"` in `settings.json` (or the worker's `-UsePort` switch) forces the old behavior.

### Changed
- Stopping or exiting Shield while Blitz is open now asks first: Blitz closes its window to the tray and runs unfiltered until restarted through Shield.
- A message that fails to process can no longer end the worker.
- Saving the restart preference now keeps the connection mode setting.
- Fixed the tray reporting a clean disconnect as 'The blocker stopped': Windows PowerShell returned a blank exit code unless the worker's process handle was cached.

### Added
- `tests/Test-Pipe.ps1`: handle inheritance, message framing and pipe closing, run in CI.

## [0.6.0] - 2026-11-09

### Changed
- Pages and frames are now configured before they load (`waitForDebuggerOnStart`), so early ad requests and layout flashes no longer slip through. Every paused target is always resumed, even if setup fails.
- Frames nested inside other frames are now covered.
- Much lower CPU use while Blitz is open: network events are classified from their first characters and only the few that matter are parsed. Blocked requests are counted without parsing.
- Cosmetic script observes only the `<html>` element's children instead of the whole document tree.
- Tray polls update state every 15 seconds and re-reads the worker log only when it has grown, instead of every 1.3 seconds.
- Worker banner reads the installed `VERSION`.

### Added
- `-LegacyAttach` switch on the worker as a kill switch for the new early-attach behavior.
- Offline test suite (`tests/Test-Worker.ps1`), run by CI before packaging.

### Notes
- The package file list is unchanged on purpose: older updaters reject ZIPs that contain unexpected files.

## [0.5.2] - 2026-10-29

### Added
- Optional automatic Blitz relaunch immediately after a successfully installed background update.
- A persistent **Restart Blitz after updates** checkbox in the system-tray menu, enabled by default.
- One-time update verification prevents relaunching Blitz following a failed update or unrelated tray restart.
- Windows tests for successful relaunch, disabled preference, stale update markers, and mismatched versions.

### Notes
- Updates still wait for Blitz to exit naturally. Shield never force-closes the game.
- The first update from v0.5.1 also supports relaunch using the existing handoff marker.

## [0.5.1] - 2026-10-29

### Improved
- Tray menu now displays the result and local time of the last GitHub update check.
- Clear status messages for up to date, downloaded updates, and failed checks.
- A failed update check does not interrupt ad blocking or hide a previously downloaded update.

### Notes
- No changes to ad filtering or game integration.

## [0.5.0] - 2026-10-29

### Changed
- Downloaded updates now install automatically once Blitz has exited naturally, without requiring the user to restart Shield.
- Shield safely hands off the update to a helper, closes its previous tray process, then reopens the updated tray without launching Blitz unexpectedly.
- Failed automatic installation attempts have a six-hour cooldown, preventing repeated restart loops.
- The in-game session remains uninterrupted; downloads continue in the background.

### Upgrade note
- v0.4 and v0.4.1 users receive this version through their existing updater at the next regular launch with Blitz closed. The new hands-free installation behavior is active after that upgrade.

## [0.4.1] - 2026-10-29

### Added
- Installed version shown in the system-tray menu, making it easy to verify successful automatic updates.
- Windows integration test of a v0.4.0 staged download and installation after restarting.

### Notes
- No changes to ad filtering in this release.

## [0.4.0] - 2026-10-29

### Added
- Automatic GitHub update checks before each launch and every six hours while running.
- Download and staging of updates without interrupting an active Blitz session.
- Safe application of pending updates the next time Shield starts with Blitz closed.
- SHA-256 integrity verification, restricted download URLs, archive file allowlisting, and backups for recovery.
- "Check for updates" and pending-version information in the system-tray menu.
- A published `dist/latest.json` manifest generated alongside each versioned Windows ZIP.

### Upgrade note
- v0.3 users need to install v0.4 once. Future versions will update through the built-in updater.

## [0.3] - 2026-10-29

### Fixed
- Reconnect to the local Chromium WebSocket after temporary disconnects or Blitz startup changes.
- Add a restricted localhost Origin to the CDP WebSocket handshake and matching Chromium launch flag for newer browser builds.
- Keep Blitz running while the blocker retries a failed connection.
- Limit repeated connection attempts and include the failing CDP operation and underlying exception in diagnostic logs.
- Show a reconnecting status in the system tray rather than immediately exiting.

### Notes
- Blitz versions changed repeatedly in late October 2026. This release improves recovery from connection failures, but compatibility with every updated Blitz build has not been verified.
- The application does not change Blitz or Riot game files.

## [0.2] - 2026-10-20

### Added
- Windows system-tray controller with Start protection, Stop protection, Open logs folder, and Exit Shield actions.
- Hidden PowerShell worker process and local diagnostic logs.
- VBScript launcher and CMD fallback launcher.
- Single-instance tray mutex and worker disconnection reporting.

### Existing functionality
- Chromium DevTools Protocol connection to locally launched Blitz.
- Selected ad network request blocking and cosmetic ad-slot hiding.
- Console diagnostics and hostname inspection.

