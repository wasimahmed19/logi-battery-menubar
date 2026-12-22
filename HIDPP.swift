import Foundation
import IOKit.hid
import CoreGraphics

struct DeviceBattery {
    let index: UInt8; let name: String; let percent: Int; let charging: Bool
    var type = -1        // HID++ device type: 0 keyboard, 3 mouse, 4 trackpad, 5 trackball, …
}

/// Talks HID++ 2.0 to Logitech devices behind a Bolt/Unifying receiver or over Bluetooth.
final class HIDPP {
    let device: IOHIDDevice
    private let inBuf = UnsafeMutablePointer<UInt8>.allocate(capacity: 64)  // stable address for IOKit
    private var pending: [UInt8]? = nil
    private var waitingFor: (UInt8, UInt8, UInt8)? = nil // (devIndex, featureIndex, fn<<4|swid)
    private let swid: UInt8 = 0x07   // uncommon tag so Options+ replies aren't mistaken for ours
    private let runLoop: CFRunLoop
    /// Called for every report that isn't a reply to one of our requests (device events, receiver notifications).
    var onUnsolicited: (([UInt8]) -> Void)?

    init(device: IOHIDDevice) {
        self.device = device
        self.runLoop = CFRunLoopGetCurrent()
        let ctx = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(device, inBuf, 64, { ctx, _, _, _, _, report, len in
            let me = Unmanaged<HIDPP>.fromOpaque(ctx!).takeUnretainedValue()
            me.handle(Array(UnsafeBufferPointer(start: report, count: len)))
        }, ctx)
        IOHIDDeviceScheduleWithRunLoop(device, runLoop, CFRunLoopMode.defaultMode.rawValue)
    }

    deinit {
        IOHIDDeviceRegisterInputReportCallback(device, inBuf, 64, nil, nil)
        IOHIDDeviceUnscheduleFromRunLoop(device, runLoop, CFRunLoopMode.defaultMode.rawValue)
        inBuf.deallocate()
    }

    /// Root ping. Used only when a device is first discovered.
    func ping(_ dev: UInt8) -> Bool { request(dev, 0x00, 1, [0, 0, 0x5A], timeout: 1.5) != nil }

    private func handle(_ r: [UInt8]) {
        if debug { print("in", r.prefix(8).map { String(format: "%02x", $0) }.joined(separator: " ")) }
        guard r.count >= 4, r[0] == 0x11 || r[0] == 0x10 else { return }
        if let (d, f, fs) = waitingFor, r[1] == d {
            if (r[2] == 0xFF || r[2] == 0x8F), r.count > 4, r[3] == f, r[4] == fs { pending = []; return }   // error reply
            if r[2] == f && r[3] == fs { pending = Array(r[4...]); return }
        }
        onUnsolicited?(r)
    }

    /// Sends a long HID++ request and waits for the matching reply.
    func request(_ dev: UInt8, _ feat: UInt8, _ fn: UInt8, _ params: [UInt8] = [], timeout: Double = 1.0) -> [UInt8]? {
        var msg = [UInt8](repeating: 0, count: 20)
        msg[0] = 0x11; msg[1] = dev; msg[2] = feat; msg[3] = (fn << 4) | swid
        for (i, p) in params.prefix(16).enumerated() { msg[4 + i] = p }
        pending = nil; waitingFor = (dev, feat, msg[3])
        let rc = IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, CFIndex(msg[0]), msg, msg.count)
        if debug && rc != kIOReturnSuccess { print("setReport", String(rc, radix: 16)) }
        guard rc == kIOReturnSuccess else { waitingFor = nil; return nil }
        let end = Date().addingTimeInterval(timeout)
        while pending == nil && Date() < end { CFRunLoopRunInMode(.defaultMode, 0.02, true) }
        waitingFor = nil
        if let p = pending, !p.isEmpty { return p }
        return nil
    }

    func featureIndex(_ dev: UInt8, _ id: UInt16) -> UInt8? {
        guard let r = request(dev, 0x00, 0, [UInt8(id >> 8), UInt8(id & 0xFF)]), r[0] != 0 else { return nil }
        return r[0]
    }

    /// DEVICE_NAME (0x0005): name and type (0 keyboard, 3 mouse, 4 trackpad, 5 trackball, …).
    func nameAndType(_ dev: UInt8) -> (String, Int)? {
        guard let f = featureIndex(dev, 0x0005), let c = request(dev, f, 0) else { return nil }
        let len = Int(c[0]); var bytes: [UInt8] = []
        while bytes.count < len, let chunk = request(dev, f, 1, [UInt8(bytes.count)]) {
            bytes += chunk.prefix(len - bytes.count)
        }
        let type = request(dev, f, 2).map { Int($0[0]) } ?? -1
        return String(bytes: bytes, encoding: .utf8).map { ($0, type) }
    }

    /// Parses a UNIFIED_BATTERY status payload (reply or event); nil if it doesn't look like one
    /// (exactly one level flag set: 1 critical, 2 low, 4 good, 8 full; percent 0...100).
    static func parseUnified(_ r: [UInt8]) -> (Int, Bool)? {
        guard r.count >= 3, r[0] <= 100, [1, 2, 4, 8].contains(r[1]), r[2] <= 3 else { return nil }
        return (Int(r[0]), r[2] == 1 || r[2] == 2)
    }

    /// Reads the battery using an already-known feature index. Two agreeing reads are required for 0x1004.
    func battery(_ dev: UInt8, feature f: UInt8, unified: Bool) -> (Int, Bool)? {
        if unified {
            var last: (Int, Bool)? = nil
            for _ in 0..<3 {
                guard let r = request(dev, f, 1), let s = HIDPP.parseUnified(r) else { continue }
                if let l = last, l == s { return s }
                last = s
            }
            return nil
        }
        guard let r = request(dev, f, 0) else { return nil }        // BATTERY_STATUS (0x1000)
        return (Int(r[0]), r[2] == 1 || r[2] == 2)
    }
}

/// Keeps the receiver open, learns each paired device once, and then talks to a device only when
/// it is already awake: you used it in the last minute, it just reconnected, or you asked for a refresh.
/// Battery events the devices send on their own are picked up for free.
final class LogiMonitor {
    private struct Slot {
        var name: String
        var type: Int                 // 0 keyboard, 3/4/5 pointing device, else other
        var feature: UInt8
        var unified: Bool
        var reading: (Int, Bool)?
    }
    private struct Key: Hashable { let dev: UInt; let index: UInt8 }

    private var thread: Thread!
    private var runLoop: CFRunLoop!
    private var manager: IOHIDManager!
    private var hidpp: [UInt: HIDPP] = [:]          // by device pointer
    private var slots: [Key: Slot] = [:]
    private var empty: Set<Key> = []                 // receiver slots with nothing paired
    private var busy = false
    private var again = false
    private var onUpdate: (([DeviceBattery]) -> Void)?
    var callbackQueue = DispatchQueue.main

    static let activeWindow: Double = 60             // seconds since last use that counts as "awake"

    func start(onUpdate: @escaping ([DeviceBattery]) -> Void) {
        self.onUpdate = onUpdate
        let ready = DispatchSemaphore(value: 0)
        thread = Thread { [unowned self] in
            self.runLoop = CFRunLoopGetCurrent()
            self.manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
            IOHIDManagerSetDeviceMatching(self.manager, [kIOHIDVendorIDKey: 0x046D, kIOHIDPrimaryUsagePageKey: 0xFF00] as CFDictionary)
            IOHIDManagerOpen(self.manager, IOOptionBits(kIOHIDOptionsTypeNone))
            ready.signal()
            // Keep the run loop alive forever.
            let port = NSMachPort(); RunLoop.current.add(port, forMode: .default)
            while true { CFRunLoopRunInMode(.defaultMode, 3600, false) }
        }
        thread.name = "LogiMonitor"
        thread.start()
        ready.wait()
    }

    /// force = the user asked (menu), so query every known device even if it might be asleep.
    func refresh(force: Bool = false) {
        CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) { [weak self] in self?.doRefresh(force: force) }
        CFRunLoopWakeUp(runLoop)
    }

    private func id(_ d: IOHIDDevice) -> UInt { UInt(bitPattern: Unmanaged.passUnretained(d).toOpaque()) }

    private func syncDevices() {
        let current = (IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>) ?? []
        let ids = Set(current.map(id))
        for gone in Set(hidpp.keys).subtracting(ids) {
            hidpp[gone] = nil
            slots = slots.filter { $0.key.dev != gone }
            empty = empty.filter { $0.dev != gone }
        }
        for d in current where hidpp[id(d)] == nil {
            guard IOHIDDeviceOpen(d, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else { continue }
            let h = HIDPP(device: d)
            let devId = id(d)
            h.onUnsolicited = { [weak self] r in self?.unsolicited(devId, r) }
            hidpp[devId] = h
        }
    }

    private func indices(_ h: HIDPP) -> [UInt8] {
        (IOHIDDeviceGetProperty(h.device, kIOHIDTransportKey as CFString) as? String) == "USB" ? [1, 2, 3, 4, 5, 6] : [0xFF]
    }

    private func recentlyUsed(type: Int) -> Bool {
        func idle(_ t: CGEventType) -> Double { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: t) }
        let keys = idle(.keyDown)
        let pointer = min(idle(.mouseMoved), idle(.leftMouseDown), idle(.scrollWheel))
        switch type {
        case 0, 2: return keys < Self.activeWindow
        case 3, 4, 5: return pointer < Self.activeWindow
        default: return min(keys, pointer) < Self.activeWindow
        }
    }

    private func doRefresh(force: Bool, only: Key? = nil) {
        if busy { again = true; return }
        busy = true; defer { busy = false }
        syncDevices()
        for (devId, h) in hidpp {
            for i in indices(h) {
                let key = Key(dev: devId, index: i)
                if let only, key != only { continue }
                if var s = slots[key] {
                    // Known device: only talk to it if it's awake anyway (or the user asked).
                    guard force || only != nil || recentlyUsed(type: s.type) else { continue }
                    if let r = h.battery(i, feature: s.feature, unified: s.unified) { s.reading = r; slots[key] = s }
                } else {
                    // New slot: learn it once. Empty receiver slots are answered by the receiver itself.
                    guard !empty.contains(key) || force || only != nil else { continue }
                    guard h.ping(i) else { empty.insert(key); continue }
                    empty.remove(key)
                    let unifiedIdx = h.featureIndex(i, 0x1004)
                    guard let f = unifiedIdx ?? h.featureIndex(i, 0x1000) else { continue }
                    let (name, type) = h.nameAndType(i) ?? ((IOHIDDeviceGetProperty(h.device, kIOHIDProductKey as CFString) as? String) ?? "Device \(i)", -1)
                    var s = Slot(name: name, type: type, feature: f, unified: unifiedIdx != nil, reading: nil)
                    s.reading = h.battery(i, feature: f, unified: s.unified)
                    slots[key] = s
                }
            }
        }
        publish()
        if again { again = false; CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) { [weak self] in self?.doRefresh(force: false) } }
    }

    /// Events nobody asked for: battery broadcasts and receiver "device (re)connected" notices.
    private func unsolicited(_ devId: UInt, _ r: [UInt8]) {
        guard r.count >= 7 else { return }
        let key = Key(dev: devId, index: r[1])
        // Receiver notification 0x41: device connection. Bit 6 of byte 4 set = link lost.
        if r[2] == 0x41 {
            if r[4] & 0x40 == 0 {
                CFRunLoopPerformBlock(runLoop, CFRunLoopMode.defaultMode.rawValue) { [weak self] in
                    Thread.sleep(forTimeInterval: 1)
                    self?.doRefresh(force: false, only: key)
                }
            }
            return
        }
        // Battery broadcast from a known device: feature index matches, function/swid byte is 0.
        if var s = slots[key], r[2] == s.feature, r[3] == 0 {
            let payload = Array(r[4...])
            let reading = s.unified ? HIDPP.parseUnified(payload) : (Int(payload[0]), payload[2] == 1 || payload[2] == 2)
            if let reading { s.reading = reading; slots[key] = s; publish() }
        }
    }

    private func publish() {
        let out = slots.compactMap { (k, s) in s.reading.map { DeviceBattery(index: k.index, name: s.name, percent: $0.0, charging: $0.1, type: s.type) } }
            .sorted { $0.name < $1.name }
        let cb = onUpdate
        callbackQueue.async { cb?(out) }
    }
}

enum LogiScanner {
    /// One-off scan (for command-line testing): learns every device and reads its battery once.
    static func scan() -> [DeviceBattery] {
        let m = LogiMonitor(); m.callbackQueue = .global(); let done = DispatchSemaphore(value: 0); var result: [DeviceBattery] = []
        m.start { result = $0; done.signal() }
        m.refresh(force: true)
        _ = done.wait(timeout: .now() + 30)
        return result
    }
}
var debug = ProcessInfo.processInfo.environment["LOGI_DEBUG"] != nil
