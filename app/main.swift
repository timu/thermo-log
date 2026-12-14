// Thermo Log — menu bar app for the Xiaomi Mi Temperature and Humidity Monitor 2 (LYWSD03MMC).
// Connects to the sensor over Bluetooth now and then, logs the current reading and downloads the
// hourly min/max history the sensor keeps, and shows a dashboard.
// Data: ~/Library/Application Support/ThermoLog (override with THERMOLOG_DIR).
// MIT License — see LICENSE.
//
// Protocol (stock firmware, no pairing or key needed for a GATT connection), all in service EBE0CCB0-…:
//   EBE0CCC1  notify  live reading: int16 °C×100, uint8 %RH, uint16 battery mV   (little-endian, every ~6 s)
//   EBE0CCB7  read    device clock: uint32 seconds [+ int8 hours of time-zone offset]
//   EBE0CCBA  write   uint32 index of the first history record to send
//   EBE0CCBC  notify  history, one record per hour: uint32 index, uint32 device time (end of the hour),
//                     int16 max °C×10, uint8 max %RH, int16 min °C×10, uint8 min %RH
// The device clock usually counts from when the battery went in, so record times are mapped to
// wall-clock time through it: start = now − (clock − tz·3600), record time = start + record seconds.
import AppKit
import CoreBluetooth
import ServiceManagement
import WebKit

let dataDir = ProcessInfo.processInfo.environment["THERMOLOG_DIR"].map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/ThermoLog")
let configURL = dataDir.appendingPathComponent("config.json")
let readingsURL = dataDir.appendingPathComponent("readings.csv")   // one live reading per poll
let historyURL = dataDir.appendingPathComponent("history.csv")     // the sensor's own hourly min/max
let dashURL = dataDir.appendingPathComponent("dashboard.html")
let RFIELDS = ["time", "sensor", "temp", "humidity", "voltage"]
let HFIELDS = ["time", "sensor", "idx", "min_temp", "min_hum", "max_temp", "max_hum"]

func uuid(_ s: String) -> CBUUID { CBUUID(string: "EBE0CC\(s)-7A0A-4B0C-8A1A-6FF2997DA3A6") }
let C_DATA = uuid("C1"), C_TIME = uuid("B7"), C_IDX = uuid("BA"), C_HIST = uuid("BC")

// MARK: - Config

struct SensorCfg: Codable {
    var id: String; var name: String
    var last_idx: UInt32?; var last_sync: Date?
    var fill_lo: UInt32?; var fill_hi: UInt32?   // older records still to download (a newest-first sync was cut short)
}

struct HeatPumpCfg: Codable {
    var client_id: String?; var client_secret: String?; var redirect_uri: String?   // the Daikin developer app
    var access_token: String?; var refresh_token: String?; var expires: Date?
    var last_try: Date?; var last_ok: Date?; var blocked_until: Date?
    var remaining: Int?; var error: String?
}

struct Config: Codable {
    var sensors: [SensorCfg] = []
    var interval_min: Int = 10
    var unit: String = "C"
    var live: Bool?   // keep sensors connected while the dashboard is open (default on); optional so older files still load
    var heatpump: HeatPumpCfg?   // Daikin Onecta sign-in; holds a secret and tokens, so config.json is kept private (0600)
}

func loadConfig() -> Config {
    let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
    return (try? Data(contentsOf: configURL)).flatMap { try? d.decode(Config.self, from: $0) } ?? Config()
}

func saveConfig(_ c: Config) {
    let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys]
    try? e.encode(c).write(to: configURL, options: .atomic)
    try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
}

// MARK: - Packets

struct Live { var temp: Double; var hum: Int; var volt: Double? }
struct Record { var idx: UInt32; var secs: UInt32; var maxT: Double; var maxH: Int; var minT: Double; var minH: Int }

extension Data {
    func u8(_ i: Int) -> UInt8 { self[startIndex + i] }
    func u16(_ i: Int) -> UInt16 { UInt16(u8(i)) | UInt16(u8(i + 1)) << 8 }
    func i16(_ i: Int) -> Int16 { Int16(bitPattern: u16(i)) }
    func u32(_ i: Int) -> UInt32 { UInt32(u16(i)) | UInt32(u16(i + 2)) << 16 }
    var hex: String { map { String(format: "%02x", $0) }.joined() }
    init?(hex: String) {
        var d = Data(), s = Substring(hex.filter { !$0.isWhitespace })
        while s.count >= 2 { guard let b = UInt8(s.prefix(2), radix: 16) else { return nil }; d.append(b); s = s.dropFirst(2) }
        self = d
    }
}

func decodeLive(_ d: Data) -> Live? {
    guard d.count >= 3 else { return nil }
    return Live(temp: Double(d.i16(0)) / 100, hum: Int(d.u8(2)), volt: d.count >= 5 ? Double(d.u16(3)) / 1000 : nil)
}

func decodeRecord(_ d: Data) -> Record? {
    guard d.count >= 14 else { return nil }
    return Record(idx: d.u32(0), secs: d.u32(4), maxT: Double(d.i16(8)) / 10, maxH: Int(d.u8(10)),
                  minT: Double(d.i16(11)) / 10, minH: Int(d.u8(13)))
}

/// Wall-clock time the device clock started from, given its clock characteristic.
func deviceStart(_ d: Data, now: Date = Date()) -> Date? {
    guard d.count >= 4 else { return nil }
    let tz = d.count >= 5 ? Int(Int8(bitPattern: d.u8(4))) : 0
    return now.addingTimeInterval(-(Double(d.u32(0)) - Double(tz * 3600)))
}

/// CR2032: 3.0 V and up is full, 2.1 V is empty.
func batteryPct(_ v: Double) -> Int { max(0, min(100, Int(((v - 2.1) / 0.9 * 100).rounded()))) }

// MARK: - CSV

let isoFmt: DateFormatter = {
    let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"; return f
}()

func readCSV(_ url: URL) -> [[String: String]] {
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
    var lines = text.split(whereSeparator: \.isNewline).map(String.init)
    guard !lines.isEmpty else { return [] }
    let head = lines.removeFirst().components(separatedBy: ",")
    return lines.map { line in
        let v = line.components(separatedBy: ",")
        return Dictionary(uniqueKeysWithValues: head.enumerated().map { ($1, $0 < v.count ? v[$0] : "") })
    }
}

func appendCSV(_ url: URL, _ fields: [String], _ rows: [[String: String]]) {
    guard !rows.isEmpty else { return }
    let isNew = !FileManager.default.fileExists(atPath: url.path)
    let text = (isNew ? fields.joined(separator: ",") + "\n" : "")
        + rows.map { r in fields.map { r[$0] ?? "" }.joined(separator: ",") + "\n" }.joined()
    if isNew { try? text.write(to: url, atomically: true, encoding: .utf8) }
    else if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(Data(text.utf8)); try? h.close() }
}

/// Adds history records not already stored. Returns how many were new.
/// A record's time is the end of its hour on the device's own clock, so hours end at whatever minute
/// the clock started (e.g. 14:34–15:34); times are kept to the minute, not rounded to wall-clock hours.
/// The same record is recognised by its index and time; after a battery change indexes start again
/// at 0, so an index only counts as already stored when its time also matches (within 30 minutes).
func storeHistory(_ sensor: String, _ recs: [Record], start: Date) -> Int {
    var have: [String: [Date]] = [:]
    for h in readCSV(historyURL) where h["sensor"] == sensor {
        if let i = h["idx"], let t = isoFmt.date(from: h["time"] ?? "") { have[i, default: []].append(t) }
    }
    var rows: [[String: String]] = []
    for r in recs.sorted(by: { $0.idx < $1.idx }) {
        let t0 = start.addingTimeInterval(Double(r.secs))
        let t = Date(timeIntervalSince1970: (t0.timeIntervalSince1970 / 60).rounded() * 60)
        let key = String(r.idx)
        guard t <= Date().addingTimeInterval(120),
              !(have[key] ?? []).contains(where: { abs($0.timeIntervalSince(t)) < 1800 }) else { continue }
        have[key, default: []].append(t)
        let iso = isoFmt.string(from: t)
        rows.append(["time": iso, "sensor": sensor, "idx": String(r.idx),
                     "min_temp": String(format: "%.1f", r.minT), "min_hum": String(r.minH),
                     "max_temp": String(format: "%.1f", r.maxT), "max_hum": String(r.maxH)])
    }
    appendCSV(historyURL, HFIELDS, rows)
    return rows.count
}

/// Rewrites a CSV with rows replaced or added by their key column, sorted by key.
func upsertCSV(_ url: URL, _ fields: [String], key: String, _ rows: [[String: String]]) {
    guard !rows.isEmpty else { return }
    var all = Dictionary(readCSV(url).map { ($0[key] ?? "", $0) }, uniquingKeysWith: { _, b in b })
    for r in rows { all[r[key] ?? ""] = r }
    let text = ([fields] + all.keys.sorted().map { k in fields.map { all[k]![$0] ?? "" } })
        .map { $0.joined(separator: ",") }.joined(separator: "\n") + "\n"
    try? text.write(to: url, atomically: true, encoding: .utf8)
}

// MARK: - Heat pump (Daikin Onecta cloud, read-only)
//
// The BRP069A78 gateway has no local API, so readings come from Daikin's cloud: OAuth2 authorization code
// sign-in with the user's own developer app (developer.cloud.daikineurope.com), then GET /v1/gateway-devices.
// The API allows 200 requests a day per app, so it is read every 15 minutes (96 a day).
// consumptionData.value.electrical.<heating|cooling>: kWh, whole numbers, null for slots still to come.
//   d: 24 two-hour slots, 0–11 yesterday and 12–23 today, from midnight
//   w: 14 days, 0–6 last week and 7–13 this week, from Monday
//   m: 24 months, 0–11 last year and 12–23 this year, from January
// (checked on the real heat pump: the d slots add up to the w days, and the m month so far covers the w days)
let heatpumpURL = dataDir.appendingPathComponent("heatpump.csv")          // one row per cloud read
let hpSlotsURL = dataDir.appendingPathComponent("heatpump_energy.csv")    // kWh per two-hour slot
let hpDailyURL = dataDir.appendingPathComponent("heatpump_daily.csv")     // kWh per day
let hpMonthlyURL = dataDir.appendingPathComponent("heatpump_monthly.csv") // kWh per month
let hpRawURL = dataDir.appendingPathComponent("heatpump_last.json")       // the last cloud reply, for reference
let PFIELDS = ["time", "on", "mode", "outdoor", "leaving_water", "room", "room_setpoint", "lw_offset", "lw_setpoint",
               "tank", "tank_on", "tank_setpoint", "control_mode", "error"]
let EFIELDS = ["time", "heating_kwh", "cooling_kwh", "dhw_kwh"]
let DFIELDS = ["date", "heating_kwh", "cooling_kwh", "dhw_kwh"]
let MFIELDS = ["month", "heating_kwh", "cooling_kwh", "dhw_kwh"]
let ONECTA_AUTH = "https://idp.onecta.daikineurope.com/v1/oidc/authorize"
let ONECTA_TOKEN = "https://idp.onecta.daikineurope.com/v1/oidc/token"
let ONECTA_API = "https://api.onecta.daikineurope.com/v1"
// Never loaded: the sign-in window catches the redirect before it leaves the app. It only has to be https,
// not localhost, and match the redirect URI registered for the developer app.
let ONECTA_REDIRECT = "https://timu.github.io/thermo-log/onecta"

let ymdFmt: DateFormatter = {
    let f = DateFormatter(); f.locale = Locale(identifier: "en_US_POSIX"); f.dateFormat = "yyyy-MM-dd"; return f
}()

/// Reads a value at a dotted path, e.g. "sensoryData.value.outdoorTemperature.value".
func dig(_ o: Any?, _ path: String) -> Any? {
    path.split(separator: ".").reduce(o) { ($0 as? [String: Any])?[String($1)] }
}

/// The heat pump's current state and energy use, from a /gateway-devices reply.
func heatRecords(_ devs: [[String: Any]], now: Date = Date())
    -> (row: [String: String], slots: [[String: String]], days: [[String: String]], months: [[String: String]])? {
    let type = { (m: [String: Any]) in m["managementPointType"] as? String ?? "" }
    let isHP = { (d: [String: Any]) in (d["managementPoints"] as? [[String: Any]] ?? []).contains { ["domesticHotWaterTank", "indoorUnitHydro"].contains(type($0)) } }
    guard let dev = devs.first(where: isHP) ?? devs.first(where: { ($0["managementPoints"] as? [[String: Any]] ?? []).contains { type($0) == "climateControl" } }),
          let pts = dev["managementPoints"] as? [[String: Any]],
          let zone = pts.first(where: { type($0) == "climateControl" }) else { return nil }
    let tank = pts.first { type($0) == "domesticHotWaterTank" }
    let num = { (o: Any?, p: String) -> String in (dig(o, p) as? NSNumber).map { String(format: "%g", $0.doubleValue) } ?? "" }
    let str = { (o: Any?, p: String) -> String in dig(o, p) as? String ?? "" }
    let mode = str(zone, "operationMode.value")
    let sp = "temperatureControl.value.operationModes.\(mode.isEmpty ? "heating" : mode).setpoints."
    let row = ["time": isoFmt.string(from: now), "on": str(zone, "onOffMode.value"), "mode": mode,
               "outdoor": num(zone, "sensoryData.value.outdoorTemperature.value"),
               "leaving_water": num(zone, "sensoryData.value.leavingWaterTemperature.value"),
               "room": num(zone, "sensoryData.value.roomTemperature.value"),
               "room_setpoint": num(zone, sp + "roomTemperature.value"),
               "lw_offset": num(zone, sp + "leavingWaterOffset.value"),
               "lw_setpoint": num(zone, sp + "leavingWaterTemperature.value"),
               "tank": num(tank, "sensoryData.value.tankTemperature.value"), "tank_on": str(tank, "onOffMode.value"),
               "tank_setpoint": num(tank, "temperatureControl.value.operationModes.heating.setpoints.domesticHotWaterTemperature.value"),
               "control_mode": str(zone, "controlMode.value"),
               "error": [zone, tank].contains { dig($0, "isInErrorState.value") as? Bool == true } ? "yes" : ""]

    // Energy. Skipped near midnight, when the cloud may not have moved on to the new day yet.
    let cal = Calendar.current, mins = cal.component(.hour, from: now) * 60 + cal.component(.minute, from: now)
    guard mins >= 15 && mins < 23 * 60 + 45 else { return (row, [], [], []) }
    let series = { (kind: String, o: Any?, a: String, i: Int) -> String in
        let arr = dig(o, "consumptionData.value.electrical.\(kind).\(a)") as? [Any] ?? []
        return i < arr.count ? (arr[i] as? NSNumber).map { String(format: "%g", $0.doubleValue) } ?? "" : ""
    }
    let energy = { (a: String, i: Int) in
        ["heating_kwh": series("heating", zone, a, i), "cooling_kwh": series("cooling", zone, a, i), "dhw_kwh": series("heating", tank, a, i)] }
    let today = cal.startOfDay(for: now)
    var slots: [[String: String]] = [], days: [[String: String]] = []
    for i in 0..<24 {
        let t = cal.date(byAdding: .hour, value: (i - 12) * 2, to: today)!   // i = 12 is today 00:00
        var e = energy("d", i)
        guard t <= now, e.values.contains(where: { !$0.isEmpty }) else { continue }
        e["time"] = isoFmt.string(from: t); slots.append(e)
    }
    let monday = cal.date(byAdding: .day, value: -((cal.component(.weekday, from: today) + 5) % 7), to: today)!
    for i in 0..<14 {
        let d = cal.date(byAdding: .day, value: i - 7, to: monday)!
        var e = energy("w", i)
        guard d <= today, e.values.contains(where: { !$0.isEmpty }) else { continue }
        e["date"] = ymdFmt.string(from: d); days.append(e)
    }
    let year = cal.component(.year, from: now), month = cal.component(.month, from: now)
    var months: [[String: String]] = []
    for i in 0..<24 {
        let y = year - 1 + i / 12, mo = i % 12 + 1
        var e = energy("m", i)
        guard y < year || mo <= month, e.values.contains(where: { !$0.isEmpty }) else { continue }
        e["month"] = String(format: "%04d-%02d", y, mo); months.append(e)
    }
    return (row, slots, days, months)
}

func formBody(_ p: [String: String]) -> Data {
    var ok = CharacterSet.alphanumerics; ok.insert(charactersIn: "-._~")
    return Data(p.map { "\($0)=\($1.addingPercentEncoding(withAllowedCharacters: ok)!)" }.joined(separator: "&").utf8)
}

/// Signs in to the Daikin cloud and reads the heat pump every 15 minutes. Changes nothing on the heat pump.
final class HeatPump: NSObject, WKNavigationDelegate {
    static let interval: TimeInterval = 15 * 60
    var busy = false
    var onChange: () -> Void = {}
    var loginWindow: NSWindow?
    var loginState = ""

    var cfg: HeatPumpCfg { loadConfig().heatpump ?? HeatPumpCfg() }
    var redirect: String { cfg.redirect_uri ?? ONECTA_REDIRECT }
    func update(_ f: (inout HeatPumpCfg) -> Void) {
        var c = loadConfig(); var h = c.heatpump ?? HeatPumpCfg(); f(&h); c.heatpump = h; saveConfig(c)
    }
    func fail(_ msg: String) { update { $0.error = msg }; onChange() }

    func tick() {
        let h = cfg
        guard h.refresh_token != nil, !busy, (h.blocked_until ?? .distantPast) < Date(),
              Date().timeIntervalSince(h.last_try ?? .distantPast) >= HeatPump.interval - 5 else { return }
        poll()
    }

    /// Read now, unless a read is running or the last one was under a minute ago.
    func readNow() {
        guard !busy, Date().timeIntervalSince(cfg.last_try ?? .distantPast) > 60 else { onChange(); return }
        poll()
    }

    func signIn(id: String, secret: String, redirect r: String) {
        update { $0.client_id = id; $0.client_secret = secret; $0.redirect_uri = r == ONECTA_REDIRECT ? nil : r; $0.error = nil }
        loginState = UUID().uuidString
        var u = URLComponents(string: ONECTA_AUTH)!
        u.queryItems = [.init(name: "response_type", value: "code"), .init(name: "client_id", value: id),
                        .init(name: "redirect_uri", value: redirect), .init(name: "scope", value: "openid onecta:basic.integration"),
                        .init(name: "state", value: loginState)]
        if loginWindow == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 720),
                             styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            w.title = "Sign in to Daikin"; w.isReleasedWhenClosed = false
            let v = WKWebView(frame: w.contentView!.bounds); v.autoresizingMask = [.width, .height]; v.navigationDelegate = self
            w.contentView = v; w.center(); loginWindow = w
        }
        (loginWindow?.contentView as? WKWebView)?.load(URLRequest(url: u.url!))
        loginWindow?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
    }

    func signOut() {
        update { $0.access_token = nil; $0.refresh_token = nil; $0.expires = nil; $0.error = nil; $0.last_ok = nil }
        onChange()
    }

    // The sign-in page ends by sending the browser to the redirect URI with a code: catch it there.
    func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = a.request.url, url.absoluteString.hasPrefix(redirect) else { decisionHandler(.allow); return }
        decisionHandler(.cancel)
        loginWindow?.close()
        let q = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let get = { (n: String) in q.first { $0.name == n }?.value }
        guard let code = get("code"), get("state") == loginState else {
            fail("Daikin sign-in failed: " + (get("error_description") ?? get("error") ?? "no code came back")); return }
        busy = true
        token(["grant_type": "authorization_code", "code": code, "redirect_uri": redirect]) { ok in
            self.busy = false
            if ok { self.poll() }
        }
    }

    func webView(_ w: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError e: Error) {
        if (e as NSError).code != NSURLErrorCancelled { fail("Daikin sign-in page: \(e.localizedDescription)") }
    }

    func send(_ r: URLRequest, _ done: @escaping (Int, HTTPURLResponse?, Data?) -> Void) {
        var r = r; r.timeoutInterval = 30
        URLSession.shared.dataTask(with: r) { d, resp, _ in
            let h = resp as? HTTPURLResponse
            DispatchQueue.main.async { done(h?.statusCode ?? 0, h, d) }
        }.resume()
    }

    func token(_ p: [String: String], _ done: @escaping (Bool) -> Void) {
        let h = cfg
        guard let id = h.client_id, let secret = h.client_secret else { fail("Enter the client ID and secret first."); done(false); return }
        var r = URLRequest(url: URL(string: ONECTA_TOKEN)!); r.httpMethod = "POST"
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        r.httpBody = formBody(p.merging(["client_id": id, "client_secret": secret]) { a, _ in a })
        send(r) { code, _, data in
            let j = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            guard code == 200, let at = j?["access_token"] as? String else {
                let why = (j?["error_description"] ?? j?["error"]).map { "\($0)" } ?? (code == 0 ? "couldn't reach Daikin" : "HTTP \(code)")
                let expired = p["grant_type"] == "refresh_token" && (400...401).contains(code)
                self.update {
                    if expired { $0.access_token = nil; $0.refresh_token = nil }   // revoked or too old: sign in again
                    $0.error = expired ? "The Daikin sign-in has expired. Sign in again." : "Daikin sign-in: \(why)"
                }
                self.onChange(); done(false); return
            }
            self.update {
                $0.access_token = at; $0.refresh_token = j?["refresh_token"] as? String ?? $0.refresh_token
                $0.expires = Date().addingTimeInterval(j?["expires_in"] as? Double ?? 3600); $0.error = nil
            }
            done(true)
        }
    }

    func poll(retried: Bool = false) {
        let h = cfg
        guard let refresh = h.refresh_token else { return }
        busy = true
        update { $0.last_try = Date() }
        guard let at = h.access_token, (h.expires ?? .distantPast) > Date().addingTimeInterval(60) else {
            token(["grant_type": "refresh_token", "refresh_token": refresh]) { ok in
                self.busy = false
                if ok { self.poll(retried: retried) }
            }
            return
        }
        var r = URLRequest(url: URL(string: ONECTA_API + "/gateway-devices")!)
        r.setValue("Bearer " + at, forHTTPHeaderField: "Authorization")
        send(r) { code, resp, data in
            self.busy = false
            let left = resp?.value(forHTTPHeaderField: "x-ratelimit-remaining-day").flatMap { Int($0) }
            switch code {
            case 200:
                guard let data, let devs = (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]] else {
                    self.fail("The Daikin cloud sent something unexpected."); return }
                try? data.write(to: hpRawURL, options: .atomic)
                guard let rec = heatRecords(devs) else { self.fail("No heat pump found on this Daikin account."); return }
                appendCSV(heatpumpURL, PFIELDS, [rec.row])
                upsertCSV(hpSlotsURL, EFIELDS, key: "time", rec.slots)
                upsertCSV(hpDailyURL, DFIELDS, key: "date", rec.days)
                upsertCSV(hpMonthlyURL, MFIELDS, key: "month", rec.months)
                self.update { $0.last_ok = Date(); $0.remaining = left; $0.error = nil }
            case 401 where !retried:
                self.update { $0.access_token = nil }
                self.poll(retried: true); return
            case 429:
                let wait = min(86400, Double(resp?.value(forHTTPHeaderField: "retry-after") ?? "") ?? 3600)
                let until = Date().addingTimeInterval(wait)
                self.update { $0.blocked_until = until; $0.remaining = 0
                    $0.error = "Daikin's limit of 200 reads a day was reached. Reading again from \(DateFormatter.localizedString(from: until, dateStyle: .none, timeStyle: .short))." }
            default:
                self.update { $0.remaining = left ?? $0.remaining
                    $0.error = code == 0 ? "Couldn't reach the Daikin cloud." : "The Daikin cloud answered HTTP \(code)." }
            }
            self.onChange()
        }
    }
}

/// Heat pump data for the dashboard. Values that are numbers become numbers.
func heatData() -> [String: Any] {
    let h = loadConfig().heatpump
    let rows = { (url: URL) in readCSV(url).map { r in r.mapValues { v -> Any in v.isEmpty ? NSNull() : Double(v).map { $0 as Any } ?? v } } }
    return ["configured": h?.client_id != nil, "signed_in": h?.refresh_token != nil,
            "client_id": h?.client_id ?? "", "redirect": h?.redirect_uri ?? ONECTA_REDIRECT,
            "last_ok": h?.last_ok.map { isoFmt.string(from: $0) } ?? NSNull(), "error": h?.error ?? NSNull(),
            "remaining": h?.remaining ?? NSNull(),
            "rows": rows(heatpumpURL), "slots": rows(hpSlotsURL), "daily": rows(hpDailyURL),
            "monthly": rows(hpMonthlyURL)]
}

/// JSON for inlining in the page's script.
func jsJSON(_ o: Any) -> String {
    String(data: try! JSONSerialization.data(withJSONObject: o), encoding: .utf8)!.replacingOccurrences(of: "</", with: "<\\/")
}

// MARK: - Dashboard

func buildDashboard() -> String {
    let cfg = loadConfig()
    let num = { (s: String?) -> Any in Double(s ?? "") ?? NSNull() }
    let readings: [[String: Any]] = readCSV(readingsURL).map {
        ["t": $0["time"] ?? "", "s": $0["sensor"] ?? "", "temp": num($0["temp"]), "hum": num($0["humidity"]), "v": num($0["voltage"])] }
    let history: [[String: Any]] = readCSV(historyURL).map {
        ["t": $0["time"] ?? "", "s": $0["sensor"] ?? "", "tmin": num($0["min_temp"]), "tmax": num($0["max_temp"]),
         "hmin": num($0["min_hum"]), "hmax": num($0["max_hum"])] }
    let sensors: [[String: Any]] = cfg.sensors.map {
        ["id": $0.id, "name": $0.name, "last_sync": $0.last_sync.map { isoFmt.string(from: $0) } ?? NSNull()] }
    let settings: [String: Any] = ["unit": cfg.unit, "interval": cfg.interval_min, "live": cfg.live ?? true]
    let js = jsJSON
    let tplURL = Bundle.main.url(forResource: "dashboard_template", withExtension: "html")
        ?? URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("dashboard_template.html")
    let html = ((try? String(contentsOf: tplURL, encoding: .utf8)) ?? "dashboard_template.html missing")
        .replacingOccurrences(of: "__READINGS__", with: js(readings))
        .replacingOccurrences(of: "__HISTORY__", with: js(history))
        .replacingOccurrences(of: "__SENSORS__", with: js(sensors))
        .replacingOccurrences(of: "__SETTINGS__", with: js(settings))
        .replacingOccurrences(of: "__HEATPUMP__", with: js(heatData()))
    try? html.write(to: dashURL, atomically: true, encoding: .utf8)
    return html
}

// Menu bar icon: a thermometer. Template image, so macOS tints it.
func menuIcon() -> NSImage {
    let img = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
        NSColor.black.set()
        let tube = NSBezierPath(roundedRect: NSRect(x: 7, y: 6, width: 4, height: 10.5), xRadius: 2, yRadius: 2)
        tube.lineWidth = 1.3; tube.stroke()
        NSBezierPath(ovalIn: NSRect(x: 5, y: 1, width: 8, height: 8)).fill()
        NSBezierPath(rect: NSRect(x: 8.3, y: 7, width: 1.4, height: 5)).fill()
        for y in [10.0, 12.5, 15.0] { NSBezierPath(rect: NSRect(x: 12.5, y: y, width: 2.5, height: 1)).fill() }
        return true
    }
    img.isTemplate = true
    img.accessibilityDescription = "Thermo Log"
    return img
}

// MARK: - One sensor's connection

final class Sensor {
    let id: UUID
    var p: CBPeripheral?
    var chars: [CBUUID: CBCharacteristic] = [:]
    var pendingServices = 0
    var start: Date?
    var wantHistory = false, historyDone = true, gotLive = false
    var wroteIdx = false
    var records: [Record] = []
    var idleTimer: Timer?
    var connectStarted: Date?
    var lastPoll: Date = .distantPast
    var lastLogged: Date = .distantPast
    var live: Live?, liveAt: Date?
    var error: String?
    var sync: [String: Any]?        // progress of the current history download, sent to the page
    var syncSent: Date = .distantPast
    var manualSync = false          // started from Sync Now: also report "nothing new"
    // Newest-first download (see startHistory)
    var probing = false             // waiting for the first record, which tells how far behind we are
    var segStart: UInt32?, segEnd: UInt32?   // the older chunk being downloaded; segEnd nil: up to the newest record
    var backTo: Date?               // time of the oldest chunk's first record, for the progress text
    var hole: (lo: UInt32, hi: UInt32)?   // older records still to fetch after this chunk
    var expected = 0                // records this sync should bring, for the progress bar
    var stored = 0, added = 0       // records already written to history.csv in this sync, and how many were new
    init(id: UUID) { self.id = id }
    func reset() {
        chars = [:]; pendingServices = 0; start = nil; wantHistory = false; historyDone = true; gotLive = false
        wroteIdx = false; records = []; idleTimer?.invalidate(); idleTimer = nil; connectStarted = nil
        probing = false; segStart = nil; segEnd = nil; backTo = nil; hole = nil; expected = 0; stored = 0; added = 0
    }
}

// MARK: - App

final class App: NSObject, NSApplicationDelegate, CBCentralManagerDelegate, CBPeripheralDelegate,
                 NSWindowDelegate, WKNavigationDelegate, WKScriptMessageHandler, NSMenuDelegate {
    var central: CBCentralManager!
    var sensors: [UUID: Sensor] = [:]
    var nearby: [UUID: (CBPeripheral, Int)] = [:]  // LYWSD03MMC seen while scanning, with RSSI
    var forceHistory = Set<UUID>()
    var status: NSStatusItem!
    let menu = NSMenu()
    var window: NSWindow?
    var web: WKWebView?
    var pageReady = false
    var jsQueue: [String] = []
    let hp = HeatPump()

    var liveEnabled = loadConfig().live ?? true
    var liveMode: Bool { window?.isVisible == true && liveEnabled }

    func applicationDidFinishLaunching(_ n: Notification) {
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        status.button?.image = menuIcon()
        status.button?.imagePosition = .imageLeading
        menu.delegate = self
        status.menu = menu
        for s in loadConfig().sensors { if let u = UUID(uuidString: s.id) { sensors[u] = Sensor(id: u) } }
        // show the last logged reading until the first poll
        for r in readCSV(readingsURL).suffix(50) {
            guard let u = UUID(uuidString: r["sensor"] ?? ""), let s = sensors[u], let t = Double(r["temp"] ?? ""),
                  let h = Int(r["humidity"] ?? "") else { continue }
            s.live = Live(temp: t, hum: h, volt: Double(r["voltage"] ?? "")); s.liveAt = isoFmt.date(from: r["time"] ?? "")
        }
        updateTitle()
        hp.onChange = { [weak self] in self?.js("window.thermoHeat && thermoHeat(\(jsJSON(heatData())))") }
        central = CBCentralManager(delegate: self, queue: .main)
        Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in self?.tick() }
        if sensors.isEmpty { openDashboard() }
    }

    // MARK: Menu

    func menuNeedsUpdate(_ m: NSMenu) {
        m.removeAllItems()
        let cfg = loadConfig()
        func info(_ t: String) { let i = NSMenuItem(title: t, action: nil, keyEquivalent: ""); i.isEnabled = false; m.addItem(i) }
        if cfg.sensors.isEmpty { info(central?.state == .poweredOn ? "Looking for a sensor…" : btText()) }
        for sc in cfg.sensors {
            guard let u = UUID(uuidString: sc.id), let s = sensors[u] else { continue }
            var line = sc.name + ": "
            if let l = s.live {
                line += "\(fmtTemp(l.temp, cfg.unit)) · \(l.hum) %"
                if let v = l.volt { line += " · battery \(batteryPct(v)) %" }
                if let t = s.liveAt { line += " · " + ago(t) }
            } else { line += "no reading yet" }
            info(line)
            if s.sync != nil {
                let i = NSMenuItem(title: "    " + syncText(s), action: nil, keyEquivalent: "")
                i.isEnabled = false; i.representedObject = "sync-" + s.id.uuidString; m.addItem(i)
            } else if let e = s.error { info("    " + e) }
        }
        if central?.state != .poweredOn && !cfg.sensors.isEmpty { info(btText()) }
        m.addItem(.separator())
        m.addItem(withTitle: "Open Dashboard", action: #selector(openDashboard), keyEquivalent: "d").target = self
        m.addItem(withTitle: "Sync Now", action: #selector(syncNow), keyEquivalent: "r").target = self

        let every = NSMenuItem(title: "Read Every", action: nil, keyEquivalent: ""); let em = NSMenu()
        for v in [1, 5, 10, 30, 60] {
            let i = em.addItem(withTitle: v == 60 ? "1 hour" : "\(v) min", action: #selector(setInterval(_:)), keyEquivalent: "")
            i.target = self; i.tag = v; i.state = cfg.interval_min == v ? .on : .off
        }
        every.submenu = em; m.addItem(every)

        let near = NSMenuItem(title: "Sensors", action: nil, keyEquivalent: ""); let nm = NSMenu()
        let ids = Set(cfg.sensors.map(\.id)).union(nearby.keys.map(\.uuidString))
        for id in ids.sorted() {
            let name = cfg.sensors.first { $0.id == id }?.name ?? "LYWSD03MMC " + id.prefix(4)
            let rssi = UUID(uuidString: id).flatMap { nearby[$0]?.1 }.map { "  (signal \($0) dBm)" } ?? ""
            let i = nm.addItem(withTitle: name + rssi, action: #selector(toggleSensor(_:)), keyEquivalent: "")
            i.target = self; i.representedObject = id; i.state = cfg.sensors.contains { $0.id == id } ? .on : .off
        }
        if ids.isEmpty { nm.addItem(withTitle: "None nearby", action: nil, keyEquivalent: "").isEnabled = false }
        near.submenu = nm; m.addItem(near)

        let unit = NSMenuItem(title: "Show in °F", action: #selector(toggleUnit), keyEquivalent: "")
        unit.target = self; unit.state = cfg.unit == "F" ? .on : .off; m.addItem(unit)
        m.addItem(withTitle: "Open Data Folder", action: #selector(openFolder), keyEquivalent: "").target = self
        let login = m.addItem(withTitle: "Launch at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self; login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        m.addItem(.separator())
        m.addItem(withTitle: "Quit Thermo Log", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    func btText() -> String {
        switch central?.state {
        case .poweredOn?: return "Bluetooth on"
        case .unauthorized?: return "Bluetooth: not allowed (System Settings → Privacy)"
        case .poweredOff?: return "Bluetooth is off"
        case nil, .unknown?, .resetting?: return "Bluetooth: starting…"
        default: return "Bluetooth unavailable"
        }
    }

    func fmtTemp(_ c: Double, _ unit: String) -> String {
        unit == "F" ? String(format: "%.1f °F", c * 9 / 5 + 32) : String(format: "%.1f °C", c)
    }

    func ago(_ t: Date) -> String {
        let s = Int(Date().timeIntervalSince(t))
        return s < 90 ? "just now" : s < 5400 ? "\(s / 60) min ago" : s < 172_800 ? "\(s / 3600) h ago" : "\(s / 86400) days ago"
    }

    func updateTitle() {
        let cfg = loadConfig()
        guard let first = cfg.sensors.first, let u = UUID(uuidString: first.id), let l = sensors[u]?.live else {
            status.button?.title = ""; return }
        let t = cfg.unit == "F" ? l.temp * 9 / 5 + 32 : l.temp
        status.button?.title = String(format: " %.1f° %d%%", t, l.hum)
    }

    @objc func setInterval(_ i: NSMenuItem) { var c = loadConfig(); c.interval_min = i.tag; saveConfig(c) }
    @objc func toggleUnit() { var c = loadConfig(); c.unit = c.unit == "F" ? "C" : "F"; saveConfig(c); updateTitle(); reloadPage() }
    @objc func openFolder() { NSWorkspace.shared.open(dataDir) }
    @objc func toggleLogin() {
        let s = SMAppService.mainApp
        do { if s.status == .enabled { try s.unregister() } else { try s.register() } }
        catch { NSAlert(error: error).runModal() }
    }
    @objc func syncNow() {
        if sensors.isEmpty {
            js("window.thermoSync && thermoSync({phase:'failed', msg:'No sensor yet. Bring your LYWSD03MMC close to the Mac.'})")
            return
        }
        for s in sensors.values {
            s.manualSync = true
            if s.p?.state == .connected && s.pendingServices == 0 && !s.chars.isEmpty {
                if s.historyDone { startHistory(s) } else { pushSync(s, force: true) }   // already downloading
            } else {
                forceHistory.insert(s.id); s.lastPoll = .distantPast
                setSync(s, ["phase": "connecting"])
            }
        }
        tick()
    }

    /// Progress of a history download, for the dashboard and the menu.
    func setSync(_ s: Sensor, _ st: [String: Any]?, force: Bool = true) {
        s.sync = st
        pushSync(s, force: force)
    }

    func pushSync(_ s: Sensor, force: Bool) {
        guard force || Date().timeIntervalSince(s.syncSent) > 0.25 else { return }
        s.syncSent = Date()
        var ev = s.sync ?? ["phase": "idle"]
        ev["s"] = s.id.uuidString
        ev["name"] = loadConfig().sensors.first { $0.id == s.id.uuidString }?.name ?? ""
        let json = String(data: try! JSONSerialization.data(withJSONObject: ev), encoding: .utf8)!
        js("window.thermoSync && thermoSync(\(json))")
        if let item = menu.items.first(where: { ($0.representedObject as? String) == "sync-" + s.id.uuidString }) {
            item.title = "    " + syncText(s)
        }
    }

    func syncText(_ s: Sensor) -> String {
        guard let st = s.sync else { return "" }
        switch st["phase"] as? String {
        case "connecting": return "Connecting…"
        case "clock": return "Starting history download…"
        case "downloading":
            let n = st["n"] as? Int ?? 0
            if let pct = st["pct"] as? Int { return "Downloading history… \(pct) % (\(n) hours)" }
            return "Downloading history… \(n) hours"
        case "done": return (st["added"] as? Int ?? 0) > 0 ? "Added \(st["added"]!) hours of history" : "History up to date"
        case "failed": return st["msg"] as? String ?? "Sync failed"
        default: return ""
        }
    }

    @objc func toggleSensor(_ i: NSMenuItem) {
        guard let id = i.representedObject as? String, let u = UUID(uuidString: id) else { return }
        var c = loadConfig()
        if c.sensors.contains(where: { $0.id == id }) {
            c.sensors.removeAll { $0.id == id }
            if let p = sensors[u]?.p { central.cancelPeripheralConnection(p) }
            sensors[u] = nil
        } else { addSensor(u, &c) }
        saveConfig(c); updateTitle(); reloadPage()
    }

    func addSensor(_ u: UUID, _ c: inout Config) {
        let n = c.sensors.count + 1
        c.sensors.append(SensorCfg(id: u.uuidString, name: n == 1 ? "Room" : "Room \(n)"))
        let s = Sensor(id: u); s.p = nearby[u]?.0; sensors[u] = s
    }

    // MARK: Polling

    /// Connects to every sensor that is due a reading. With the dashboard open, sensors stay connected
    /// and stream a reading every few seconds; otherwise each poll connects, reads, and disconnects to
    /// spare the coin cell.
    func tick() {
        hp.tick()
        guard central.state == .poweredOn else { return }
        let interval = Double(loadConfig().interval_min) * 60
        for s in sensors.values {
            if let started = s.connectStarted, Date().timeIntervalSince(started) > 45, let p = s.p {
                s.error = "Not reachable (out of range?)"
                if s.sync != nil { setSync(s, ["phase": "failed", "msg": "Couldn't reach \(sensorName(s)). Is it within range of the Mac?"]) }
                central.cancelPeripheralConnection(p); continue   // didDisconnect / didFail resets it
            }
            guard s.p?.state != .connected, s.connectStarted == nil,
                  liveMode || Date().timeIntervalSince(s.lastPoll) >= interval else { continue }
            if s.p == nil { s.p = central.retrievePeripherals(withIdentifiers: [s.id]).first }
            guard let p = s.p else { continue }   // not seen yet: the scan will find it
            s.reset(); s.connectStarted = Date(); s.lastPoll = Date()
            central.connect(p)
        }
        if sensors.isEmpty || sensors.values.contains(where: { $0.p == nil }) {
            if !central.isScanning { central.scanForPeripherals(withServices: nil) }
        }
        updateTitle()
    }

    func centralManagerDidUpdateState(_ c: CBCentralManager) {
        if c.state == .poweredOn {
            c.scanForPeripherals(withServices: nil)
            tick()
            // keep listing nearby sensors in the menu for a minute, then stop scanning
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                guard let self, !sensors.isEmpty, !sensors.values.contains(where: { $0.p == nil }) else { return }
                central.stopScan()
            }
        }
    }

    func centralManager(_ c: CBCentralManager, didDiscover p: CBPeripheral, advertisementData ad: [String: Any], rssi: NSNumber) {
        let name = ad[CBAdvertisementDataLocalNameKey] as? String ?? p.name ?? ""
        guard name.hasPrefix("LYWSD03") else { return }
        nearby[p.identifier] = (p, rssi.intValue)
        var cfg = loadConfig()
        if cfg.sensors.isEmpty && rssi.intValue > -85 {   // first sensor in range: adopt it
            addSensor(p.identifier, &cfg); saveConfig(cfg); reloadPage()
        }
        if let s = sensors[p.identifier], s.p == nil { s.p = p; tick() }
    }

    func centralManager(_ c: CBCentralManager, didConnect p: CBPeripheral) {
        guard let s = sensors[p.identifier] else { c.cancelPeripheralConnection(p); return }
        s.error = nil
        p.delegate = self
        p.discoverServices(nil)
    }

    func centralManager(_ c: CBCentralManager, didFailToConnect p: CBPeripheral, error: Error?) {
        guard let s = sensors[p.identifier] else { return }
        s.error = "Couldn't connect: \(error?.localizedDescription ?? "unknown error")"
        if s.sync != nil { setSync(s, ["phase": "failed", "msg": "Couldn't connect to \(sensorName(s)). Try again."]) }
        s.reset()
    }

    func centralManager(_ c: CBCentralManager, didDisconnectPeripheral p: CBPeripheral, error: Error?) {
        guard let s = sensors[p.identifier] else { return }
        if s.wantHistory && !s.historyDone {
            let n = s.records.count
            finishHistory(s)
            setSync(s, ["phase": "failed", "msg": "Connection to \(sensorName(s)) was lost after \(n) hours. Those are saved; Sync now continues from there."])
        } else if s.sync?["phase"] as? String == "connecting" {
            setSync(s, ["phase": "failed", "msg": "Connection to \(sensorName(s)) was lost. Try again."])
        }
        s.reset()
    }

    func peripheral(_ p: CBPeripheral, didDiscoverServices error: Error?) {
        guard let s = sensors[p.identifier], let svcs = p.services, !svcs.isEmpty else { return }
        s.pendingServices = svcs.count
        for svc in svcs { p.discoverCharacteristics(nil, for: svc) }
    }

    func peripheral(_ p: CBPeripheral, didDiscoverCharacteristicsFor svc: CBService, error: Error?) {
        guard let s = sensors[p.identifier] else { return }
        for ch in svc.characteristics ?? [] { s.chars[ch.uuid] = ch }
        s.pendingServices -= 1
        guard s.pendingServices == 0 else { return }
        guard let data = s.chars[C_DATA] else {
            s.error = "This doesn't look like an LYWSD03MMC with stock firmware"; central.cancelPeripheralConnection(p); return }
        s.connectStarted = nil
        p.setNotifyValue(true, for: data)
        let cfg = loadConfig().sensors.first { $0.id == s.id.uuidString }
        let due = cfg?.last_sync.map { Date().timeIntervalSince($0) > 3600 } ?? true
        if due || forceHistory.contains(s.id) {
            forceHistory.remove(s.id)
            startHistory(s)
        }
    }

    func sensorName(_ s: Sensor) -> String { loadConfig().sensors.first { $0.id == s.id.uuidString }?.name ?? "the sensor" }

    /// Downloads the sensor's history. The sensor sends records oldest first, from an index the app
    /// writes, up to the newest. When more than a week is missing, the newest week is fetched first
    /// and the rest in chunks going back in time, each stored as soon as it arrives:
    ///   1. subscribe from the next index we need (or from the start); the first record tells the index
    ///      and time of the oldest missing record, and so roughly the index of the newest one;
    ///   2. if that is more than a week, restart from newest − 1 week (up to the newest);
    ///   3. then fetch the rest in 30-day chunks, newest chunk first, stopping each at its last index.
    /// What is still missing when a sync is cut short is kept in fill_lo / fill_hi for the next sync.
    func startHistory(_ s: Sensor) {
        guard let p = s.p, let time = s.chars[C_TIME], s.chars[C_HIST] != nil else {
            if s.sync != nil { setSync(s, ["phase": "failed", "msg": "\(sensorName(s)) doesn't offer history."]) }
            return
        }
        s.wantHistory = true; s.historyDone = false; s.records = []; s.wroteIdx = false
        s.probing = true; s.segStart = nil; s.segEnd = nil; s.backTo = nil; s.stored = 0; s.added = 0; s.expected = 0
        let cfg = loadConfig().sensors.first { $0.id == s.id.uuidString }
        s.hole = cfg.flatMap { c in c.fill_lo.flatMap { lo in c.fill_hi.map { (lo, $0) } } }
        setSync(s, ["phase": "clock"])
        p.readValue(for: time)   // -> clock -> (index write) -> history subscription
    }

    static let FIRST_CHUNK: UInt32 = 168, CHUNK: UInt32 = 720   // one week, then 30 days at a time

    /// The first record of a sync: estimate the newest index and decide whether to fetch newest first.
    func probed(_ s: Sensor, _ r: Record, at t: Date) {
        s.probing = false
        let behind = UInt32(max(0, Date().timeIntervalSince(t)) / 3600)   // hourly records after this one
        let newest = r.idx + behind
        if behind > App.FIRST_CHUNK + 24 {
            let lo = min(r.idx, s.hole?.lo ?? r.idx), hi = newest - App.FIRST_CHUNK
            s.hole = (lo, hi)
            s.expected = Int(newest - lo) + 1
            fetch(s, from: hi + 1, to: nil)
        } else {
            s.expected = Int(behind) + 1 + (s.hole.map { Int($0.hi - $0.lo) + 1 } ?? 0)
        }
    }

    /// Restart the history stream at an index. to: last index wanted (nil: up to the newest).
    func fetch(_ s: Sensor, from a: UInt32, to e: UInt32?) {
        guard let p = s.p, let h = s.chars[C_HIST], let idxCh = s.chars[C_IDX] else { finishHistory(s); return }
        s.segStart = e == nil ? nil : a; s.segEnd = e
        p.setNotifyValue(false, for: h)
        var i = a.littleEndian
        p.writeValue(Data(bytes: &i, count: 4), for: idxCh, type: .withResponse)  // -> didWriteValueFor -> subscribe
        armIdle(s, seconds: 12)
    }

    /// The current chunk is complete (or the sensor went quiet): store it, then fetch the next older one.
    func nextChunk(_ s: Sensor) {
        guard !s.historyDone else { return }
        s.probing = false   // the first stream ended without a record: nothing new, go on with older records
        s.segStart = nil; s.segEnd = nil
        guard let h = s.hole, h.hi >= h.lo else { finishHistory(s); return }
        let a = h.hi - h.lo + 1 > App.CHUNK ? h.hi - App.CHUNK + 1 : h.lo
        s.hole = a > h.lo ? (h.lo, a - 1) : nil
        storeProgress(s, pending: (a, h.hi))
        fetch(s, from: a, to: h.hi)
    }

    /// Writes the records received so far and what is still missing. pending: a chunk about to be
    /// fetched or being fetched, which counts as missing until it is complete.
    func storeProgress(_ s: Sensor, pending: (UInt32, UInt32)? = nil) {
        var cfg = loadConfig()
        guard let i = cfg.sensors.firstIndex(where: { $0.id == s.id.uuidString }) else { return }
        if let start = s.start, s.stored < s.records.count {
            let n = storeHistory(s.id.uuidString, Array(s.records[s.stored...]), start: start)
            s.added += n; s.stored = s.records.count
            if n > 0 { reloadPage() }   // show what has arrived; sync progress is sent again once it has loaded
        }
        if let m = s.records.map(\.idx).max() { cfg.sensors[i].last_idx = max(m, cfg.sensors[i].last_idx ?? 0) }
        var lo = s.hole?.lo, hi = s.hole?.hi
        if let (a, e) = pending { lo = min(lo ?? a, a); hi = max(hi ?? e, e) }
        cfg.sensors[i].fill_lo = lo; cfg.sensors[i].fill_hi = hi
        saveConfig(cfg)
    }

    func peripheral(_ p: CBPeripheral, didUpdateValueFor ch: CBCharacteristic, error: Error?) {
        guard let s = sensors[p.identifier], let v = ch.value, error == nil else { return }
        switch ch.uuid {
        case C_DATA:
            guard let l = decodeLive(v) else { return }
            s.live = l; s.liveAt = Date(); s.gotLive = true
            if Date().timeIntervalSince(s.lastLogged) >= 55 {
                s.lastLogged = Date()
                appendCSV(readingsURL, RFIELDS, [["time": isoFmt.string(from: Date()), "sensor": s.id.uuidString,
                    "temp": String(format: "%.2f", l.temp), "humidity": String(l.hum),
                    "voltage": l.volt.map { String(format: "%.3f", $0) } ?? ""]])
            }
            updateTitle()
            sendLive(s, l)
            finishIfDone(s)
        case C_TIME:
            guard let start = deviceStart(v) else { s.historyDone = true; finishIfDone(s); return }
            s.start = start
            let last = loadConfig().sensors.first { $0.id == s.id.uuidString }?.last_idx
            if let last, let idxCh = s.chars[C_IDX] {
                var i = (last + 1).littleEndian
                s.wroteIdx = true
                p.writeValue(Data(bytes: &i, count: 4), for: idxCh, type: .withResponse)  // -> didWriteValueFor
            } else { subscribeHistory(s) }
        case C_HIST:
            guard let r = decodeRecord(v), !s.historyDone, let st = s.start else { return }
            let t = st.addingTimeInterval(Double(r.secs))
            s.records.append(r)
            armIdle(s)
            if s.probing { probed(s, r, at: t) }
            if r.idx == s.segStart { s.backTo = t }
            var ev: [String: Any] = ["phase": "downloading", "n": s.records.count]
            if s.segEnd != nil { if let b = s.backTo { ev["back"] = isoFmt.string(from: b) } }   // going back in time
            else { ev["upto"] = isoFmt.string(from: t) }
            if s.expected > 48 { ev["pct"] = max(0, min(99, s.records.count * 100 / s.expected)) }
            s.sync = ev; pushSync(s, force: false)
            if let e = s.segEnd {
                if r.idx == e { nextChunk(s) }   // records past e are left over from the previous chunk
            } else if t > Date().addingTimeInterval(-3900) {
                nextChunk(s)   // the newest record is the last full hour
            }
        default: break
        }
    }


    func peripheral(_ p: CBPeripheral, didWriteValueFor ch: CBCharacteristic, error: Error?) {
        guard let s = sensors[p.identifier], ch.uuid == C_IDX else { return }
        if error != nil { s.wroteIdx = false }
        subscribeHistory(s)
    }

    func subscribeHistory(_ s: Sensor) {
        guard let p = s.p, let h = s.chars[C_HIST] else { s.historyDone = true; return }
        if s.records.isEmpty { setSync(s, ["phase": "downloading", "n": 0]) }
        p.setNotifyValue(true, for: h)
        armIdle(s, seconds: 12)
    }

    /// History has no end marker: a chunk is over when the sensor goes quiet.
    func armIdle(_ s: Sensor, seconds: Double = 6) {
        s.idleTimer?.invalidate()
        s.idleTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in self?.nextChunk(s) }
    }

    func finishHistory(_ s: Sensor) {
        guard !s.historyDone else { return }
        s.historyDone = true; s.idleTimer?.invalidate()
        if let p = s.p, p.state == .connected, let h = s.chars[C_HIST] { p.setNotifyValue(false, for: h) }
        storeProgress(s, pending: s.segStart.flatMap { a in s.segEnd.map { (a, $0) } })   // cut short mid-chunk: fetch it again
        var cfg = loadConfig()
        guard let i = cfg.sensors.firstIndex(where: { $0.id == s.id.uuidString }) else { return }
        if s.records.isEmpty, s.wroteIdx, let last = cfg.sensors[i].last_sync, Date().timeIntervalSince(last) > 7200 {
            // asked from an index the sensor doesn't have (new battery?): fetch all next time
            cfg.sensors[i].last_idx = nil; cfg.sensors[i].fill_lo = nil; cfg.sensors[i].fill_hi = nil
        }
        if s.p?.state == .connected { cfg.sensors[i].last_sync = Date() }
        saveConfig(cfg)
        let added = s.added
        if added > 0 || s.manualSync {
            setSync(s, ["phase": "done", "added": added, "last_sync": isoFmt.string(from: Date())])
        } else { setSync(s, nil) }
        s.manualSync = false
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            if s.sync?["phase"] as? String == "done" { s.sync = nil; self?.pushSync(s, force: true) }
        }
        finishIfDone(s)
    }

    func finishIfDone(_ s: Sensor) {
        guard !liveMode, s.gotLive, s.historyDone, let p = s.p else { return }
        central.cancelPeripheralConnection(p)
    }

    // MARK: Dashboard window

    func sendLive(_ s: Sensor, _ l: Live) {
        let ev: [String: Any] = ["s": s.id.uuidString, "t": isoFmt.string(from: Date()), "temp": l.temp, "hum": l.hum,
                                 "v": l.volt ?? NSNull()]
        let json = String(data: try! JSONSerialization.data(withJSONObject: ev), encoding: .utf8)!
        js("window.thermoLive && thermoLive(\(json))")
    }

    func js(_ code: String) {
        guard web != nil else { return }
        if pageReady { web?.evaluateJavaScript(code) } else { jsQueue.append(code) }
    }

    func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
        pageReady = true
        let q = jsQueue; jsQueue = []
        for c in q { w.evaluateJavaScript(c) }
        for s in sensors.values { if let l = s.live, let t = s.liveAt, Date().timeIntervalSince(t) < 120 { sendLive(s, l) } }
        for s in sensors.values where s.sync != nil { pushSync(s, force: true) }   // a sync still running or just finished
    }

    func userContentController(_ u: WKUserContentController, didReceive m: WKScriptMessage) {
        guard let b = m.body as? [String: Any] else { return }
        var c = loadConfig()
        switch b["action"] as? String {
        case "rename":
            if let id = b["id"] as? String, let name = (b["name"] as? String)?.trimmingCharacters(in: .whitespaces),
               !name.isEmpty, let i = c.sensors.firstIndex(where: { $0.id == id }) {
                c.sensors[i].name = String(name.prefix(40)); saveConfig(c)
            }
        case "unit": c.unit = b["unit"] as? String == "F" ? "F" : "C"; saveConfig(c); updateTitle()
        case "sync": syncNow()
        case "live":
            liveEnabled = b["on"] as? Bool ?? true
            c.live = liveEnabled; saveConfig(c)
            if liveEnabled { tick() } else { for s in sensors.values { finishIfDone(s) } }   // let go once its work is done
        case "hpSignIn":
            let f = { (k: String) in (b[k] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
            let secret = f("secret").isEmpty ? hp.cfg.client_secret ?? "" : f("secret")   // blank: keep the saved one
            if !f("id").isEmpty, !secret.isEmpty {
                hp.signIn(id: f("id"), secret: secret, redirect: f("redirect").isEmpty ? ONECTA_REDIRECT : f("redirect"))
            } else { hp.fail("Enter both the client ID and the client secret.") }
        case "hpSignOut": hp.signOut()
        case "hpRead": hp.readNow()
        case "jsError": NSLog("Thermo Log page error (line %@): %@", "\(b["line"] ?? 0)", "\(b["msg"] ?? "")")
        default: break
        }
    }

    func reloadPage() {
        guard window?.isVisible == true else { return }
        pageReady = false
        web?.loadHTMLString(buildDashboard(), baseURL: nil)
    }

    @objc func openDashboard() {
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 820),
                             styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
            w.title = "Thermo Log"; w.isReleasedWhenClosed = false; w.delegate = self
            w.setFrameAutosaveName("ThermoLogDashboard")
            let conf = WKWebViewConfiguration(); conf.userContentController.add(self, name: "thermolog")
            conf.userContentController.addUserScript(pageErrorScript)
            let v = WKWebView(frame: w.contentView!.bounds, configuration: conf); v.autoresizingMask = [.width, .height]
            v.setValue(false, forKey: "drawsBackground")
            v.navigationDelegate = self
            w.contentView = v; window = w; web = v
            if w.frame.origin == .zero { w.center() }
        }
        pageReady = false
        web?.loadHTMLString(buildDashboard(), baseURL: nil)
        NSApp.setActivationPolicy(.regular)
        window?.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async { self.tick() }   // live mode: connect now
    }

    func windowWillClose(_ n: Notification) {
        NSApp.setActivationPolicy(.accessory)
        DispatchQueue.main.async {   // back to polling: let go of sensors that have done their work
            for s in self.sensors.values { self.finishIfDone(s) }
        }
    }
}

// Test mode: ThermoLog --decode HEX [HEX…]  (live 3/5-byte, clock 4/5-byte, or history 14-byte packets)
if CommandLine.arguments.count >= 3 && CommandLine.arguments[1] == "--decode" {
    for h in CommandLine.arguments.dropFirst(2) {
        guard let d = Data(hex: h) else { print(h, "→ not hex"); continue }
        switch d.count {
        case 3, 5: print(h, "→ live", decodeLive(d)!)
        case 4: print(h, "→ clock, device started", deviceStart(d)!)
        case 14: print(h, "→ history", decodeRecord(d)!)
        default: print(h, "→ unknown length", d.count)
        }
    }
    exit(0)
}

// Test mode: ThermoLog --store-history START_EPOCH HEX…  (writes records to history.csv; use with THERMOLOG_DIR)
if CommandLine.arguments.count >= 4 && CommandLine.arguments[1] == "--store-history" {
    try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
    let start = Date(timeIntervalSince1970: Double(CommandLine.arguments[2])!)
    let recs = CommandLine.arguments.dropFirst(3).compactMap { Data(hex: $0).flatMap(decodeRecord) }
    print("added", storeHistory("TEST", recs, start: start))
    exit(0)
}

// Test mode: ThermoLog --onecta-parse FILE [ISO_TIME]  (what a saved /gateway-devices reply would log)
if CommandLine.arguments.count >= 3 && CommandLine.arguments[1] == "--onecta-parse" {
    let now = CommandLine.arguments.count > 3 ? isoFmt.date(from: CommandLine.arguments[3])! : Date()
    guard let d = try? Data(contentsOf: URL(fileURLWithPath: CommandLine.arguments[2])),
          let devs = (try? JSONSerialization.jsonObject(with: d)) as? [[String: Any]] else { print("not a gateway-devices reply"); exit(1) }
    guard let r = heatRecords(devs, now: now) else { print("no heat pump in it"); exit(1) }
    print("row:", PFIELDS.map { "\($0)=\(r.row[$0]!)" }.joined(separator: " "))
    for x in r.slots { print("slot:", EFIELDS.map { x[$0]! }.joined(separator: ",")) }
    for x in r.days { print("day:", DFIELDS.map { x[$0]! }.joined(separator: ",")) }
    for x in r.months { print("month:", MFIELDS.map { x[$0]! }.joined(separator: ",")) }
    exit(0)
}

// Page script errors are reported to the app (and from there to the console) instead of failing silently.
let pageErrorScript = WKUserScript(source: """
    window.addEventListener('error', e => window.webkit.messageHandlers.thermolog.postMessage(
      {action: 'jsError', msg: String(e.message), line: e.lineno || 0}));
    """, injectionTime: .atDocumentStart, forMainFrameOnly: true)

// Test mode: ThermoLog --webtest  (loads the dashboard the way the app does, clicks Sync now, prints what the
// page shows and any script errors; use with THERMOLOG_DIR)
final class WebTest: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    var web: WKWebView!, posted: [[String: Any]] = []
    func run() {
        let conf = WKWebViewConfiguration()
        conf.userContentController.add(self, name: "thermolog")
        conf.userContentController.addUserScript(pageErrorScript)
        web = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 800), configuration: conf)
        web.navigationDelegate = self
        web.loadHTMLString(buildDashboard(), baseURL: nil)
    }
    func userContentController(_ u: WKUserContentController, didReceive m: WKScriptMessage) {
        posted.append(m.body as? [String: Any] ?? [:]); print("page posted:", m.body)
    }
    func webView(_ w: WKWebView, didFinish n: WKNavigation!) {
        let probe = """
            (() => {
              const r = {charts: document.querySelectorAll('#main svg').length, range: document.querySelectorAll('#range button').length};
              r.extremes = [...document.querySelectorAll('.tile.go')].map(t => t.querySelector('.k').textContent + ': ' + t.querySelector('.v').textContent.trim() + ' @ ' + t.querySelector('.w').textContent);
              document.querySelector('.tile.go')?.click();
              r.dayView = {range: state.range, day: state.day, picker: document.getElementById('day').value, title: document.querySelector('.tile.go .d')?.textContent};
              document.getElementById('dprev').click();
              r.prevDay = state.day;
              const a = document.getElementById('cmpA'); a.value = '2026-08-01'; a.dispatchEvent(new Event('change'));
              r.compare = [...document.querySelectorAll('.cmp-table tr')].map(tr => tr.innerText.replace(/\\s+/g, ' ').trim());
              r.compareCharts = document.querySelectorAll('#cmpT polygon, #cmpH polygon').length;
              document.getElementById('live').click();
              r.liveAfterToggle = state.live;
              state.range = '7d'; render();
              r.heat = document.getElementById('hp')?.innerText.replace(/\\s+/g, ' ').slice(0, 400) ?? 'no heat pump card';
              r.heatMarks = {lines: document.querySelectorAll('#hpT path').length, bars: document.querySelectorAll('#hpE rect').length,
                             dayRows: document.querySelectorAll('#hpE tr.pick').length,
                             monthBars: document.querySelectorAll('#hpM rect').length, seasons: [...document.querySelectorAll('#hpM tr')].map(tr => tr.innerText.replace(/\\s+/g, ' ').trim())};
              return JSON.stringify(r, null, 1);
            })()
            """
        w.evaluateJavaScript(probe) { r, e in
            print("after load:", r ?? "nil", e.map { "error \($0)" } ?? "")
            w.evaluateJavaScript("document.getElementById('sync').click(); JSON.stringify({box: document.getElementById('sync-box').className, msg: document.getElementById('sync-msg').textContent, btn: document.getElementById('sync').textContent})") { r, e in
                print("after click:", r ?? "nil", e.map { "error \($0)" } ?? "")
                w.evaluateJavaScript("thermoSync({s: 'X', name: 'Room', phase: 'downloading', n: 120, pct: 40, upto: '2026-12-01T10:34:00'}); document.getElementById('sync-msg').textContent + ' | ' + document.getElementById('sync-sub').textContent") { r, _ in
                    print("progress event:", r ?? "nil")
                    exit(self.posted.contains { $0["action"] as? String == "jsError" } ? 1 : 0)
                }
            }
        }
    }
}
var webTest: WebTest?
if CommandLine.arguments.count == 2 && CommandLine.arguments[1] == "--webtest" {
    _ = NSApplication.shared
    webTest = WebTest(); webTest!.run()
    NSApplication.shared.run()
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
