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
}

struct Config: Codable {
    var sensors: [SensorCfg] = []
    var interval_min: Int = 10
    var unit: String = "C"
    var live: Bool?   // keep sensors connected while the dashboard is open (default on); optional so older files still load
}

func loadConfig() -> Config {
    let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601
    return (try? Data(contentsOf: configURL)).flatMap { try? d.decode(Config.self, from: $0) } ?? Config()
}

func saveConfig(_ c: Config) {
    let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys]
    try? e.encode(c).write(to: configURL, options: .atomic)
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
    let js = { (o: Any) in String(data: try! JSONSerialization.data(withJSONObject: o), encoding: .utf8)!
        .replacingOccurrences(of: "</", with: "<\\/") }
    let tplURL = Bundle.main.url(forResource: "dashboard_template", withExtension: "html")
        ?? URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent().appendingPathComponent("dashboard_template.html")
    let html = ((try? String(contentsOf: tplURL, encoding: .utf8)) ?? "dashboard_template.html missing")
        .replacingOccurrences(of: "__READINGS__", with: js(readings))
        .replacingOccurrences(of: "__HISTORY__", with: js(history))
        .replacingOccurrences(of: "__SENSORS__", with: js(sensors))
        .replacingOccurrences(of: "__SETTINGS__", with: js(settings))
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
    init(id: UUID) { self.id = id }
    func reset() {
        chars = [:]; pendingServices = 0; start = nil; wantHistory = false; historyDone = true; gotLive = false
        wroteIdx = false; records = []; idleTimer?.invalidate(); idleTimer = nil; connectStarted = nil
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

    func startHistory(_ s: Sensor) {
        guard let p = s.p, let time = s.chars[C_TIME], s.chars[C_HIST] != nil else {
            if s.sync != nil { setSync(s, ["phase": "failed", "msg": "\(sensorName(s)) doesn't offer history."]) }
            return
        }
        s.wantHistory = true; s.historyDone = false; s.records = []; s.wroteIdx = false
        setSync(s, ["phase": "clock"])
        p.readValue(for: time)   // -> clock -> (index write) -> history subscription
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
            guard let r = decodeRecord(v) else { return }
            s.records.append(r)
            armIdle(s)
            if let st = s.start {
                // records arrive oldest first: the newest one is about an hour old
                let first = st.addingTimeInterval(Double(s.records[0].secs)), cur = st.addingTimeInterval(Double(r.secs))
                let span = Date().timeIntervalSince(first) - 3600
                var ev: [String: Any] = ["phase": "downloading", "n": s.records.count, "upto": isoFmt.string(from: cur)]
                if span > 7200 { ev["pct"] = max(0, min(99, Int(cur.timeIntervalSince(first) / span * 100))) }
                s.sync = ev; pushSync(s, force: false)
            }
            // the newest record is the last full hour: stop as soon as it arrives
            if let st = s.start, st.addingTimeInterval(Double(r.secs)) > Date().addingTimeInterval(-3900) { finishHistory(s) }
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
        setSync(s, ["phase": "downloading", "n": 0])
        p.setNotifyValue(true, for: h)
        armIdle(s, seconds: 12)
    }

    /// History has no end marker: it is over when the sensor goes quiet.
    func armIdle(_ s: Sensor, seconds: Double = 6) {
        s.idleTimer?.invalidate()
        s.idleTimer = Timer.scheduledTimer(withTimeInterval: seconds, repeats: false) { [weak self] _ in self?.finishHistory(s) }
    }

    func finishHistory(_ s: Sensor) {
        guard !s.historyDone else { return }
        s.historyDone = true; s.idleTimer?.invalidate()
        if let p = s.p, p.state == .connected, let h = s.chars[C_HIST] { p.setNotifyValue(false, for: h) }
        var cfg = loadConfig()
        guard let i = cfg.sensors.firstIndex(where: { $0.id == s.id.uuidString }) else { return }
        var added = 0
        if let start = s.start, !s.records.isEmpty {
            added = storeHistory(s.id.uuidString, s.records, start: start)
            cfg.sensors[i].last_idx = s.records.map(\.idx).max()
        } else if s.wroteIdx, let last = cfg.sensors[i].last_sync, Date().timeIntervalSince(last) > 7200 {
            cfg.sensors[i].last_idx = nil  // asked from an index the sensor doesn't have (new battery?): fetch all next time
        }
        if s.p?.state == .connected { cfg.sensors[i].last_sync = Date() }
        saveConfig(cfg)
        if added > 0 { reloadPage() }   // the done message below is queued until the page has reloaded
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
