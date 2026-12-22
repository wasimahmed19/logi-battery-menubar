import Foundation
import CoreGraphics

/// Records each battery level change to a CSV file on this Mac, with how long the device was used
/// since the previous row. Use is estimated from macOS input idle times, never by asking the device,
/// so logging costs the mouse and keyboard nothing. Call it from one thread only.
final class BatteryHistory {
    private struct State: Codable { var percent: Int; var charging: Bool; var time: Date; var usedSeconds: Double; var type: Int }

    static let sampleInterval: Double = 10
    static let header = "time,device,percent,charging,change,hours_since_last_row,hours_used_since_last_row\n"

    let csv: URL
    private let stateFile: URL
    private var states: [String: State] = [:]
    private var unsaved: Double = 0

    init(folder: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Logi Battery")) {
        csv = folder.appendingPathComponent("battery-history.csv")
        stateFile = folder.appendingPathComponent("history-state.json")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let d = try? Data(contentsOf: stateFile), let s = try? JSONDecoder().decode([String: State].self, from: d) { states = s }
    }

    /// Adds a row when the level or charging state differs from the last row for this device.
    func record(_ d: DeviceBattery, now: Date = Date()) {
        let old = states[d.name]
        if let old, old.percent == d.percent, old.charging == d.charging { return }
        var row = "\(ISO8601DateFormatter.string(from: now, timeZone: .current, formatOptions: .withInternetDateTime)),"
        row += "\"\(d.name.replacingOccurrences(of: "\"", with: "\"\""))\",\(d.percent),\(d.charging ? "yes" : "no"),"
        if let old {
            row += String(format: "%+d,%.2f,%.2f\n", d.percent - old.percent, now.timeIntervalSince(old.time) / 3600, old.usedSeconds / 3600)
        } else {
            row += ",,\n"
        }
        // Only move on once the row is safely written, so a failed write is retried at the next reading.
        guard append(row) else { return }
        states[d.name] = State(percent: d.percent, charging: d.charging, time: now, usedSeconds: 0, type: d.type)
        save()
    }

    /// Call every `sampleInterval` seconds. Idle times are in seconds since the last input.
    func sample(pointerIdle: Double, keyIdle: Double) {
        var used = false
        for (name, s) in states {
            let idle: Double
            switch s.type {
            case 0, 2: idle = keyIdle
            case 3, 4, 5: idle = pointerIdle
            default: idle = min(pointerIdle, keyIdle)
            }
            if idle < Self.sampleInterval { states[name]!.usedSeconds += Self.sampleInterval; used = true }
        }
        if used { unsaved += Self.sampleInterval }
        if unsaved >= 60 { save() }
    }

    func sample() {
        func idle(_ t: CGEventType) -> Double { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: t) }
        let pointer: [CGEventType] = [.mouseMoved, .leftMouseDragged, .leftMouseDown, .scrollWheel]
        sample(pointerIdle: pointer.map(idle).min()!, keyIdle: idle(.keyDown))
    }

    func save() {
        unsaved = 0
        do { try JSONEncoder().encode(states).write(to: stateFile, options: .atomic) } catch { NSLog("History state not saved: \(error)") }
    }

    private func append(_ row: String) -> Bool {
        do {
            if !FileManager.default.fileExists(atPath: csv.path) { try Data(Self.header.utf8).write(to: csv) }
            let f = try FileHandle(forWritingTo: csv)
            defer { try? f.close() }
            try f.seekToEnd()
            try f.write(contentsOf: Data(row.utf8))
            return true
        } catch { NSLog("History row not written: \(error)"); return false }
    }
}
