# Thermo Log

macOS menu bar app for the Xiaomi LYWSD03MMC thermometer (stock firmware). It reads live
readings and the sensor's hourly history over Bluetooth and shows them in a dashboard. It is a
sibling of Scale Log (`../scale-log`) and follows the same structure. Look there first for how
something is usually done.

## Layout

- `app/main.swift`: the whole app (CoreBluetooth, menu, CSV storage, WKWebView window, test modes).
- `app/dashboard_template.html`: the dashboard. The app swaps the `__READINGS__`, `__HISTORY__`,
  `__SENSORS__` and `__SETTINGS__` placeholders for JSON.
- `tools/make_icon.swift`: draws the app icon (`swift tools/make_icon.swift` writes `app/AppIcon.icns`).
- `app/build.sh`: compiles with `swiftc` (no Xcode project, no dependencies) and installs to
  `~/Applications/Thermo Log.app`.
- User data lives in `~/Library/Application Support/ThermoLog`, or `THERMOLOG_DIR` if set. Never
  commit it.

## Build and check

```bash
ARCHS=arm64 ./app/build.sh --no-install   # compile check / dev build in app/build/
pkill -x ThermoLog; open "app/build/Thermo Log.app"   # try the dev build
pkill -x ThermoLog; thermo-log                        # back to the installed app
```

The user runs the Homebrew copy (`brew install timu/tap/thermo-log`, formula in
`../homebrew-tap/Formula/thermo-log.rb`). Don't install to `~/Applications` (plain `./app/build.sh`):
two copies share one bundle id and confuse Launch at Login. To release, bump `VERSION` in
`app/build.sh`, tag `vX.Y.Z`, then update the formula's `url` and `sha256`, but only with the user's OK
to push.

Test modes of the built binary (`app/build/Thermo Log.app/Contents/MacOS/ThermoLog`):

- `--decode HEX…`: decode live, clock or history packets.
- `--store-history START_EPOCH HEX…`: write history records to `history.csv` (set `THERMOLOG_DIR`).
- `--webtest`: load the dashboard exactly as the app does, click Sync now, and print the page state
  and any script errors (set `THERMOLOG_DIR` to a copy of real data). Run it after every dashboard
  change. A normal browser does not catch problems that only happen inside the app.

There are no unit tests. Verify Bluetooth changes against the real sensor. Its data is in
`readings.csv` and `history.csv`, and its `last_idx` / `last_sync` are in `config.json`.

## Things learned the hard way

- The app loads the dashboard with `loadHTMLString(baseURL: nil)`, which gives it no origin, so
  `localStorage` **throws**. Use the page's `store` wrapper. One uncaught error stops the whole page
  script. Page errors are sent to the app as `jsError` messages and logged with `NSLog`.
- `NSLog` text shows as `<private>` in `log show`. To debug Bluetooth, write to a temporary file in
  the data dir instead, and remove that code afterwards.
- History records are stamped at the end of each hour on the **sensor's own clock**. That clock
  counts from when the battery went in, so hours end at an odd minute (e.g. :34). Keep record
  times to the minute and do not round them to whole hours.
- The first history download sends every stored record: about 8 records a second, about 8 minutes
  for 5 months. Writing `last_idx + 1` to `EBE0CCBA` before subscribing makes later syncs send
  only new records (verified on the real sensor).
- History has no end marker: the download ends when the sensor goes quiet (idle timer) or when the
  newest record arrives.
- With the dashboard open and the Live switch on (`config.json` `live`, default on), the sensor stays connected. Code that acts on a connected sensor must
  not wait for `tick()` to reconnect: Sync now once did nothing for this reason.
- The stock firmware's advertisements are encrypted (MiBeacon), so the app has to connect to read
  anything. Keep connections short when the dashboard is closed, to spare the coin cell.
- New `Config` fields must be optionals. Synthesised `Decodable` ignores default values, so a
  missing key would fail the whole decode and `loadConfig()` would return an empty config, losing
  the sensors.

## Conventions

- Keep it to a single Swift file and a single HTML file with no dependencies, like Scale Log.
- Data files are CSV with a header row. Add columns at the end.
- Commit only when asked. End commit messages with the Co-Authored-By line the session gives.
