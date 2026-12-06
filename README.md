<img src="docs/icon.png" width="128" alt="Thermo Log icon" align="right">

# Thermo Log

A small macOS menu bar app for the **Xiaomi Mi Temperature and Humidity Monitor 2** (model
LYWSD03MMC, stock firmware). It reads the sensor over Bluetooth, keeps everything on your Mac,
and shows live readings and history in a dashboard.

No account, no cloud, no pairing, no custom firmware.

## What it does

- **Live readings.** The menu bar shows the current temperature and humidity. With the dashboard
  open, the sensor stays connected and updates every few seconds.
- **History.** The sensor keeps its own hourly minimum and maximum for months (yours had 5).
  Thermo Log downloads them about once an hour, so you also get the hours the Mac was asleep.
  The first download takes a while (about 8 minutes for 5 months of records); later ones fetch
  only the new hours.
- **Readings log.** Every few minutes (1, 5, 10, 30 or 60, set in the menu) it connects briefly,
  logs one reading, and disconnects to save the coin cell.
- **Dashboard.** Temperature and humidity charts (sensor min–max band plus your readings), dew
  point, battery estimate, ranges over 24 h / 7 d / 30 d / 1 y / all, and a daily summary.
- **Lowest and highest temperature** of the period, with the date and time they happened. Click
  one to open that day.
- **Any single day.** Pick a date, or step through days with ‹ ›. Clicking a row in the daily
  summary also opens that day.
- **Compare two days.** Lowest, highest and average temperature and humidity side by side, with
  the difference, and both days drawn over the same 24 hours.
- **Live switch.** Turn off live updates to spare the battery while the dashboard is open. The
  app then reads on its normal schedule.
- **Several sensors.** The first one in range is adopted. Add or remove others under
  **Sensors** in the menu, and rename them in the dashboard.
- °C or °F.

The app icon is drawn by `tools/make_icon.swift` (`swift tools/make_icon.swift` rewrites
`app/AppIcon.icns` and `docs/icon.png`).

## Requirements

- macOS 14 (Sonoma) or later, on Apple silicon or Intel, with Bluetooth.
- The Xcode Command Line Tools to build it: `xcode-select --install`.

## Install

With [Homebrew](https://brew.sh):

```bash
brew install timu/tap/thermo-log
thermo-log
```

If Homebrew says the tap isn't trusted, run `brew trust --tap timu/tap` and install again.

Homebrew downloads the source and compiles the app on your Mac (about a minute), so macOS opens it
without security warnings. `thermo-log` starts the app; allow Bluetooth when macOS asks, then turn
on **Launch at Login** in its menu. Update with `brew upgrade thermo-log`.

Or build it yourself:

```bash
git clone https://github.com/timu/thermo-log.git
cd thermo-log
./app/build.sh
open ~/Applications/"Thermo Log.app"
```

`build.sh` compiles one app for both Apple silicon and Intel, signs it for your Mac only (ad hoc),
and installs it to `~/Applications`.

## Data

Everything is in `~/Library/Application Support/ThermoLog` (**Open Data Folder** in the menu):

| File | Contents |
|---|---|
| `readings.csv` | `time, sensor, temp, humidity, voltage`: the readings this Mac took |
| `history.csv` | `time, sensor, idx, min_temp, min_hum, max_temp, max_hum`: the sensor's hourly records; `time` is the end of the hour on the sensor's own clock, so it may be e.g. 14:34 rather than 15:00 |
| `config.json` | sensor names, reading interval, unit |

## Protocol

GATT, no key needed (service `EBE0CCB0-7A0A-4B0C-8A1A-6FF2997DA3A6`):

| Characteristic | Use | Format (little-endian) |
|---|---|---|
| `EBE0CCC1-…` | notify, live | int16 °C×100, uint8 %RH, uint16 battery mV |
| `EBE0CCB7-…` | read, clock | uint32 seconds, optional int8 time-zone hours |
| `EBE0CCBA-…` | write, first history index | uint32 |
| `EBE0CCBC-…` | notify, history | uint32 index, uint32 device seconds, int16 max °C×10, uint8 max %RH, int16 min °C×10, uint8 min %RH |

The device clock usually counts from when the battery went in, so record times are converted with
`now − (clock − tz·3600) + record seconds`. Based on the
[lywsd03mmc](https://github.com/uduncanu/lywsd03mmc) Python library.

Test the decoders without a sensor:

```bash
"app/build/Thermo Log.app/Contents/MacOS/ThermoLog" --decode c5082d860b 05000000201c0000e70032f1ff28
```

Check the dashboard the way the app loads it (script errors, Sync now and the progress panel), on a
copy of your data:

```bash
THERMOLOG_DIR=/tmp/thermo-copy "app/build/Thermo Log.app/Contents/MacOS/ThermoLog" --webtest
```
