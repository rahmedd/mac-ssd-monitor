# mac-ssd-monitor

A macOS menu bar app that tracks how much is written to your Mac's internal SSD and alerts you when something looks wrong.

- Alerts on high write rates, high 24-hour totals, new media errors and critical drive warnings
- Shows which apps are writing the most (no admin rights needed)
- Shows lifetime writes, temperature, wear and spare capacity

Built for Apple silicon Macs. External drives are not monitored.

## Build

Requires macOS 27.3 and Xcode 27.3 or later.

1. Open `mac-ssd-monitor.xcodeproj` in Xcode.
2. Press ⌘R.

## Use

1. Allow notifications when asked.
2. Click the drive icon in the menu bar to see current readings. It turns into a warning triangle when something needs attention.
3. Open **Settings…** to change alert thresholds or turn on **Launch at Login**.

The app checks the drive every 5 minutes by default.

## Good to know

- **System & other** in Top Writers covers system processes, which macOS doesn't let the app read, and processes that exit quickly.
- Per-app numbers include writes to any disk, and reset when you quit.
- Readings are logged to `~/Library/Logs/mac-ssd-monitor.noindex/writes.log`. Nothing leaves your Mac.
