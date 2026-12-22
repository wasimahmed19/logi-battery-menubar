# Logi Battery (menu bar)

A tiny macOS menu bar app that shows the battery level of your Logitech keyboard and mouse, for example:

```
⌨ 100%   🖱 50%
```

- Shows each connected Logitech device with its battery percentage
- Turns orange at 30% and red at 15%; shows ⚡︎ while charging
- Click it for a per-device list, **Refresh Now** (⌘R), **Open at Login** and **Quit**
- Battery-friendly: never wakes a sleeping mouse or keyboard just to read its battery
- **Show Battery History** shows a CSV log in Finder of every level change, with the hours the device was used in between.
  It stays on your Mac, in `~/Library/Application Support/Logi Battery`
- No Dock icon, no network access, a few hundred lines of Swift

Tested with an **MX Keys S** and **MX Master 3S** on a **Logi Bolt** receiver. It should work with most
recent Logitech devices that support HID++ 2.0, over a Bolt or Unifying receiver or Bluetooth.

## How it works

Logi Options+ doesn't save live battery levels anywhere other apps can read, and its background
service doesn't accept outside connections. So this app asks the devices directly, using
Logitech's HID++ 2.0 protocol over the receiver (the same messages Options+ sends):

1. Keeps the Logitech HID++ interface open (vendor ID `0x046D`, usage page `0xFF00`) with IOKit
2. Learns each paired device once at startup: name, type and battery feature
3. After that, every 15 minutes it reads only devices you used in the last minute (they're awake
   anyway), plus any device right after it reconnects. **Refresh Now** reads them all
4. Picks up the battery events devices send on their own, at no cost to the device
5. Reads `UNIFIED_BATTERY` (`0x1004`), falling back to `BATTERY_STATUS` (`0x1000`), and accepts a
   value only when two reads agree

Earlier versions (1.0 and 1.1) contacted every device every 2 minutes, even when idle. Version 1.2
stopped that unnecessary traffic. Its effect on battery life hasn't been measured.

It runs fine alongside Logi Options+; you don't need Options+ installed at all.

## Install

### Download

1. Download `Logi-Battery.zip` from the [latest release](../../releases/latest) and unzip it
2. Move **Logi Battery.app** to your Applications folder
3. The app isn't notarized by Apple, so the first time, **right-click it → Open → Open**
   (or run `xattr -dr com.apple.quarantine "/Applications/Logi Battery.app"`)
4. It turns on **Open at Login** automatically the first time it runs (you can switch it off in its menu).
   If macOS asks, allow it under **System Settings → General → Login Items & Extensions**

### Build from source

Requires macOS 13 or later and the Xcode Command Line Tools (`xcode-select --install`).

```bash
git clone https://github.com/wasimahmed19/logi-battery-menubar.git
cd logi-battery-menubar
./build.sh
open "Logi Battery.app"
```

## Troubleshooting

- **Shows "Logi –"**: no device answered. Move the mouse or press a key to wake it, then choose **Refresh Now**.
- **A device is missing**: it may not support HID++ 2.0 battery reporting, or it's connected in a way
  the app doesn't scan yet. Run with debug output and open an issue with the log:
  ```bash
  LOGI_DEBUG=1 "/Applications/Logi Battery.app/Contents/MacOS/LogiBattery"
  ```

## Files

- `HIDPP.swift`: HID++ communication and device scanning
- `History.swift`: the battery history log
- `main.swift`: the menu bar app
- `build.sh`: compiles and packages `Logi Battery.app`

## License

[MIT](LICENSE). Not affiliated with or endorsed by Logitech. Logitech, Logi, MX Keys and MX Master
are trademarks of Logitech.
