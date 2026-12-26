# mac-ssd-monitor

A macOS menu bar app that tracks how much is written to your Mac's internal SSD and alerts you when something looks wrong.

- Alerts on high write rates, high 24-hour totals, new media errors and critical drive warnings
- Shows which apps are writing the most (no admin rights needed)
- Shows lifetime writes, temperature, wear and spare capacity

Built for Apple silicon Macs. External drives are not monitored.

## Build

Requires macOS 27.3 and Xcode 27.3 or later.

For development:

1. Open `mac-ssd-monitor.xcodeproj` in Xcode.
2. Press ⌘R.

## Package a release

### For this Mac

```sh
./scripts/package.sh
```

This creates an ad-hoc signed build in `dist/local/`: the app, a drag-to-install DMG and a zip. The DMG and zip names end in `-local`. Don't share these files: Gatekeeper blocks them on other Macs.

Copy the app to `/Applications` before turning on **Launch at Login**.

### For other Macs

This needs an Apple Developer Program membership and a **Developer ID Application** certificate. Create a notary profile once with `xcrun notarytool store-credentials`, then run:

```sh
DEVELOPER_ID_APPLICATION="Developer ID Application: Your Name (TEAMID)" \
NOTARY_PROFILE="your-notary-profile" \
./scripts/package.sh
```

This signs, notarizes and staples both the app and the DMG, and puts them in `dist/release/` with a zip. Files are moved there only if every step succeeds.

It also saves each release's `.xcarchive` in `dist/archives/`. Back these up: they contain the debug symbols needed to read crash reports. `dist/` is not in Git.

You can also package from Xcode: choose **Product → Archive**, then in the Organizer use **Distribute App → Copy App** for local use or **Developer ID** for distribution.

mac-ssd-monitor is a menu bar app (`LSUIElement`). Launching it adds the drive icon to the menu bar; it does not appear in the Dock or open a window on launch.

## Use

1. Allow notifications when asked.
2. Click the drive icon in the menu bar to see current readings. It turns into a warning triangle when something needs attention.
3. Open **Settings…** to change alert thresholds or turn on **Launch at Login**.

The app checks the drive every 5 minutes by default.

## Good to know

- **System & other** in Top Writers covers system processes, which macOS doesn't let the app read, and processes that exit quickly.
- Per-app numbers include writes to any disk, and reset when you quit.
- Readings are logged to `~/Library/Logs/mac-ssd-monitor.noindex/writes.log`. Nothing leaves your Mac.

## Memory use

The app uses 10 to 11 MB while it runs in the background. Two things keep it there:

- **The panel and Settings run in their own process**, which exits when you close them. SwiftUI takes 10 MB or more once used and doesn't give it back, so the background process must not create SwiftUI views.
- **`MallocSpaceEfficient`** in `mac-ssd-monitor-Info.plist` saves about 4 MB. macOS applies it when it opens the app, but not when the executable is started directly, so measure a packaged build opened from Finder.
