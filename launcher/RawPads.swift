// Controllers macOS's GameController framework doesn't list (such as newer Xbox models over Bluetooth), read straight from HID so
// they work in the menu, Test buttons and Map buttons. nxnative reads the same pads itself (pad_hid.h), with the same numbering.
// Such a pad often declares a keyboard and mouse too, so macOS wants Input Monitoring for the launcher before it can be opened.
import AppKit
import GameController
import IOKit.hid

final class RawPads {
    static let shared = RawPads()
    static let inputMonitoringURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!
    static let microsoft = 0x045E, eightBitDo = 0x2DC8

    /// One pad's state. Buttons are HID usages: 1 bottom, 2 right, 4 left, 5 top, 7/8 shoulders, 9/10 triggers, 11 back/view,
    /// 12 start/menu, 13 Xbox/home, 14/15 stick clicks.
    struct State {
        var buttons: Set<Int> = [], hat = -1   // hat: 0 up, then clockwise to 7 up-left, -1 centered
        var lx: Float = 0, ly: Float = 0, rx: Float = 0, ry: Float = 0   // -1…1, up and right positive
        var lt: Float = 0, rt: Float = 0
        var idle: Bool { buttons.isEmpty && hat < 0 }

        /// The Switch buttons the game gets, by position (right A, bottom B, top X, left Y), named as in Test buttons.
        var pressed: Set<String> {
            let names = [2: "A", 1: "B", 5: "X", 4: "Y", 7: "L", 8: "R", 9: "ZL", 10: "ZR", 11: "−", 12: "+", 13: "HOME", 14: "L3", 15: "R3"]
            var s = Set(buttons.compactMap { names[$0] })
            if lt > 0.5 { s.insert("ZL") }
            if rt > 0.5 { s.insert("ZR") }
            if [7, 0, 1].contains(hat) { s.insert("UP") }
            if [1, 2, 3].contains(hat) { s.insert("RIGHT") }
            if [3, 4, 5].contains(hat) { s.insert("DOWN") }
            if [5, 6, 7].contains(hat) { s.insert("LEFT") }
            return s
        }

        /// Takes one HID value. False: not a part of the pad this reads.
        mutating func take(page: Int, usage: Int, value: Int, min lo: Int, max hi: Int, bits: Int) -> Bool {
            func unit() -> Float {   // 0…1; an unsigned range written as signed (0…-1) is taken from the field's width
                var v = value, l = lo, h = hi
                if bits > 1 && bits < 32 && ((l == 0 && h == -1) || (l == -1 && h == 0)) { let m = (1 << bits) - 1; v &= m; l = 0; h = m }
                return h > l ? Swift.min(1, Swift.max(0, Float(v - l) / Float(h - l))) : 0
            }
            switch (page, usage) {
            case (9, 1...32): if value != 0 { buttons.insert(usage) } else { buttons.remove(usage) }
            case (1, 0x39): hat = value >= lo && value <= hi && value - lo < 8 ? value - lo : -1
            case (1, 0x30): lx = unit() * 2 - 1
            case (1, 0x31): ly = 1 - unit() * 2
            case (1, 0x32): rx = unit() * 2 - 1
            case (1, 0x35): ry = 1 - unit() * 2
            case (2, 0xC5): lt = unit()
            case (2, 0xC4): rt = unit()
            default: return false
            }
            return true
        }
    }

    final class Pad {
        let device: IOHIDDevice, name: String, vendor: Int
        var state = State(), reading = false, stickReady = true
        init(_ d: IOHIDDevice, name: String, vendor: Int) { device = d; self.name = name; self.vendor = vendor }
    }

    private(set) var pads: [Pad] = []
    /// macOS refused a pad: Input Monitoring is off for this launcher.
    private(set) var needsPermission = false
    var onInput: ((Input) -> Void)?
    var onChange: (() -> Void)?
    private var manager: IOHIDManager?

    var reading: [Pad] { pads.filter(\.reading) }
    /// The pad to show: one with a button held, else the first.
    var current: Pad? { reading.first { !$0.state.idle } ?? reading.first }
    func isReading(_ product: String) -> Bool { reading.contains { $0.name == product } }
    func isRefused(_ product: String) -> Bool { needsPermission && pads.contains { $0.name == product && !$0.reading } }

    func start() {
        guard manager == nil else { return }
        let m = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone)); manager = m
        IOHIDManagerSetDeviceMatchingMultiple(m, [4, 5].map { [kIOHIDDeviceUsagePageKey: 1, kIOHIDDeviceUsageKey: $0] } as CFArray)
        let me = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(m, { ctx, _, _, d in Unmanaged<RawPads>.fromOpaque(ctx!).takeUnretainedValue().found(d) }, me)
        IOHIDManagerRegisterDeviceRemovalCallback(m, { ctx, _, _, d in Unmanaged<RawPads>.fromOpaque(ctx!).takeUnretainedValue().lost(d) }, me)
        // The manager itself is never opened: that fails as a whole when one device is refused. Each pad is opened on its own.
        IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.pads.forEach { $0.state = State(); $0.stickReady = true }
        }
    }

    private func found(_ d: IOHIDDevice) {
        func prop(_ k: String) -> Any? { IOHIDDeviceGetProperty(d, k as CFString) }
        let vendor = (prop(kIOHIDVendorIDKey) as? NSNumber)?.intValue ?? 0, name = prop(kIOHIDProductKey) as? String ?? ""
        // Only makers whose numbering is known; not the devices GameController makes up itself, nor a pad it reads.
        guard [Self.microsoft, Self.eightBitDo].contains(vendor), !name.isEmpty, (prop("GCSyntheticDevice") as? Bool) != true,
              !pads.contains(where: { $0.device === d }) else { return }
        let listed = { GCController.controllers().contains { $0.vendorName == name } }
        let p = Pad(d, name: name, vendor: vendor)
        guard GCController.supportsHIDDevice(d) else { open(p); return }
        if vendor == Self.microsoft { return }
        // macOS says it lists this one; that isn't always so. Give it a moment.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            if let self, !listed(), (IOHIDDeviceGetProperty(d, kIOHIDProductKey as CFString) != nil), !self.pads.contains(where: { $0.device === d }) { self.open(p) }
        }
    }

    private func open(_ p: Pad) {
        pads.append(p)
        let r = IOHIDDeviceOpen(p.device, IOOptionBits(kIOHIDOptionsTypeNone))   // asks for Input Monitoring by itself the first time
        if r == kIOReturnSuccess {
            p.reading = true
            IOHIDDeviceRegisterInputValueCallback(p.device, { ctx, result, sender, v in
                guard result == kIOReturnSuccess, let sender else { return }
                Unmanaged<RawPads>.fromOpaque(ctx!).takeUnretainedValue().value(v, from: Unmanaged<IOHIDDevice>.fromOpaque(sender).takeUnretainedValue())
            }, Unmanaged.passUnretained(self).toOpaque())
            IOHIDDeviceScheduleWithRunLoop(p.device, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
        } else if r == kIOReturnNotPermitted { needsPermission = true }
        NSLog("RawPads: %@ (%04x): %@", p.name, p.vendor, r == kIOReturnSuccess ? "reading" : String(format: "not opened (0x%08x)", UInt32(bitPattern: r)))
        onChange?()
    }

    private func lost(_ d: IOHIDDevice) {
        guard pads.contains(where: { $0.device === d }) else { return }
        pads.removeAll { $0.device === d }
        if !pads.contains(where: { !$0.reading }) { needsPermission = false }
        onChange?()
    }

    /// Whether an element belongs to a keyboard or mouse the pad also declares.
    static func foreign(_ e: IOHIDElement) -> Bool {
        var other = false, p = IOHIDElementGetParent(e)
        while let q = p {
            if IOHIDElementGetUsagePage(q) == 1 {
                let u = IOHIDElementGetUsage(q)
                if [4, 5, 8].contains(u) { return false }
                if [2, 6, 7].contains(u) { other = true }
            }
            p = IOHIDElementGetParent(q)
        }
        return other
    }

    private func value(_ v: IOHIDValue, from d: IOHIDDevice) {
        // HID keeps sending while a game is in front: only the launcher in front listens.
        guard NSApp.isActive, let p = pads.first(where: { $0.device === d }) else { return }
        let e = IOHIDValueGetElement(v)
        guard IOHIDValueGetLength(v) <= 4, !Self.foreign(e) else { return }
        let was = p.state
        guard p.state.take(page: Int(IOHIDElementGetUsagePage(e)), usage: Int(IOHIDElementGetUsage(e)), value: IOHIDValueGetIntegerValue(v),
                           min: IOHIDElementGetLogicalMin(e), max: IOHIDElementGetLogicalMax(e), bits: Int(IOHIDElementGetReportSize(e))) else { return }
        Self.inputs(from: was, to: p.state, stickReady: &p.stickReady).forEach { onInput?($0) }
    }

    /// Menu steps for a change: the bottom button is OK and the right one is back, as with the pads macOS lists.
    static func inputs(from a: State, to b: State, stickReady: inout Bool) -> [Input] {
        let new = b.pressed.subtracting(a.pressed)
        let map: [(String, Input)] = [("UP", .up), ("DOWN", .down), ("LEFT", .left), ("RIGHT", .right), ("B", .ok), ("A", .back), ("L", .prevTab), ("R", .nextTab)]
        var out = map.filter { new.contains($0.0) }.map(\.1)
        let x = b.lx, y = b.ly
        if abs(x) < 0.3 && abs(y) < 0.3 { stickReady = true }
        else if stickReady && max(abs(x), abs(y)) > 0.5 {
            stickReady = false
            out.append(abs(y) > abs(x) ? (y > 0 ? .up : .down) : (x > 0 ? .right : .left))
        }
        return out
    }
}
