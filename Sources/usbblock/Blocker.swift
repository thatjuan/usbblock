// usbblock hides chosen USB devices, or just their audio, from macOS.
//
// Whole devices are captured with IOUSBHostDevice's device-capture option, the
// mechanism VM apps use for USB passthrough. Capture detaches the kernel drivers
// from that device. Root does not need the com.apple.vm.device-access entitlement.
// When the process exits, macOS resets captured devices and they come back.
// Since macOS 27, capture no longer keeps usbaudiod off the device's interfaces, so
// every interface of a captured device is also claimed, as below.
//
// With ":audio", IOUSBHostInterface claims only USB Audio interfaces (class 1), so
// a camera keeps its video. usbaudiod holds these and ignores close requests; we
// kill it and claim them in the gap before launchd restarts it.
//
// A device counts as blocked only while none of its interfaces are left to claim.
//
// On recent macOS, usbaudiod keeps a stale view when devices go away. We wait 5s
// after the latest capture or pending audio claim, then restart it so CoreAudio
// drops stale entries. This batches a display and its hub into one restart. Other
// USB audio blips briefly; launchd's 10s restart throttle can make repeated restarts
// cause longer gaps. On exit, audio-only claims are released and usbaudiod restarts.
//
// Usage: sudo usbblock run [vendor:product[:audio] ...] (hex IDs, e.g. 043e:9a4b)

import Foundation
import IOKit
import IOUSBHost
import USBBlockCore

/// kIOMessageServiceIsTerminated; the C macro doesn't import into Swift.
let serviceTerminated: UInt32 = 0xE000_0010
/// bInterfaceClass for USB Audio.
let audioInterfaceClass = 1

/// Writes a timestamped daemon message to standard error for launchd to collect.
func log(_ message: String) {
    let stamp = Date().formatted(.iso8601)
    FileHandle.standardError.write(Data("\(stamp) \(message)\n".utf8))
}

/// Kills usbaudiod so launchd restarts it, subject to its restart throttle.
func killUSBAudio() {
    let killall = Process()
    killall.executableURL = URL(fileURLWithPath: "/usr/bin/killall")
    killall.arguments = ["-9", "usbaudiod"]
    try? killall.run()
    killall.waitUntilExit()
}

/// Watches matching devices for capture or audio-interface claims.
/// Capture and claim state is confined to `queue`.
final class Blocker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "usbblock")
    private let port: IONotificationPortRef
    private var iterators: [io_iterator_t] = []
    /// Keeps a whole-device capture alive with its public state record.
    private struct Capture {
        let device: IOUSBHostDevice
        let blocked: DaemonState.Blocked?
    }
    /// Keeps an audio interface open with its owning device's state record.
    private struct Claim {
        let interface: IOUSBHostInterface
        let blocked: DaemonState.Blocked?
    }
    /// An interface another client holds, waiting to be claimed for its device's record.
    private struct Pending {
        let service: io_service_t
        let blocked: DaemonState.Blocked?
    }
    private let started = Date()
    private var captured: [UInt64: Capture] = [:]
    private var claimed: [UInt64: Claim] = [:]
    /// Interfaces usbaudiod got to first; services are retained until claimed or given up.
    private var pending: [UInt64: Pending] = [:]
    /// Devices left with interfaces we gave up on; cleared when the device is matched again.
    private var failed: Set<DaemonState.Blocked> = []
    private var pendingAudioRestart: DispatchWorkItem?
    private var restartAttempts = 0

    /// Delivers IOKit match notifications on the same queue as capture state.
    init() {
        port = IONotificationPortCreate(kIOMainPortDefault)
        IONotificationPortSetDispatchQueue(port, queue)
    }

    /// Watches configured IDs and immediately handles devices already attached.
    func watch(_ ids: [DeviceID]) {
        queue.async {
            self.writeState()
            ids.forEach(self.addMatching)
        }
    }

    /// Releases claimed interfaces and restarts usbaudiod so it picks them up again.
    /// Captures need nothing more: macOS resets captured devices when this process exits.
    func releaseInterfaces() {
        queue.sync {
            if !claimed.isEmpty {
                claimed.values.forEach { $0.interface.destroy() }
                claimed.removeAll()
                writeState()
                killUSBAudio()
            }
            try? FileManager.default.removeItem(atPath: DaemonState.path)
        }
    }

    /// Registers a device or interface match and drains it to arm notifications.
    private func addMatching(_ id: DeviceID) {
        let matching: NSMutableDictionary
        if id.audioOnly {
            // IOUSBHostInterface only matches certain key combinations directly;
            // IOPropertyMatch sidesteps that.
            matching = IOServiceMatching("IOUSBHostInterface") as NSMutableDictionary
            matching["IOPropertyMatch"] = ["idVendor": id.vendor, "idProduct": id.product]
        } else {
            matching = IOServiceMatching("IOUSBHostDevice") as NSMutableDictionary
            matching["idVendor"] = id.vendor
            matching["idProduct"] = id.product
        }

        var iterator: io_iterator_t = 0
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOServiceMatchingCallback = id.audioOnly
            ? { context, iterator in Unmanaged<Blocker>.fromOpaque(context!).takeUnretainedValue().drainInterfaces(iterator) }
            : { context, iterator in Unmanaged<Blocker>.fromOpaque(context!).takeUnretainedValue().drainDevices(iterator) }
        let result = IOServiceAddMatchingNotification(port, kIOFirstMatchNotification, matching, callback, context, &iterator)
        guard result == KERN_SUCCESS else {
            log("cannot watch \(id): kern_return \(result)")
            return
        }
        iterators.append(iterator)
        log("watching \(id)")
        // Draining arms the notification and picks up what is already attached.
        id.audioOnly ? drainInterfaces(iterator) : drainDevices(iterator)
    }

    /// Waits for enumeration before capture so late interfaces cannot escape it.
    /// Devices still being configured could otherwise gain drivers after capture.
    private func drainDevices(_ iterator: io_iterator_t) {
        while case let service = IOIteratorNext(iterator), service != 0 {
            DispatchQueue.global().async { [self] in
                var timeout = mach_timespec_t(tv_sec: 10, tv_nsec: 0)
                IOServiceWaitQuiet(service, &timeout)
                queue.async {
                    self.capture(service)
                    IOObjectRelease(service)
                }
            }
        }
    }

    /// Claims audio interfaces now, or queues held interfaces for an audio restart.
    private func drainInterfaces(_ iterator: io_iterator_t) {
        while case let service = IOIteratorNext(iterator), service != 0 {
            if property(service, "bInterfaceClass") == audioInterfaceClass {
                let blocked = USBRegistry.blocked(service, audioOnly: true)
                if let blocked { failed.remove(blocked) }
                claimOrQueue(service, blocked: blocked)
            }
            IOObjectRelease(service)
        }
        if !pending.isEmpty { scheduleAudioRestart() }
    }

    /// Claims an interface, or queues it for the next usbaudiod restart while usbaudiod holds it.
    private func claimOrQueue(_ service: io_service_t, blocked: DaemonState.Blocked?) {
        guard !claim(service, blocked: blocked) else { return }
        IOObjectRetain(service)
        pending[entryID(service)] = Pending(service: service, blocked: blocked)
        writeState()
    }

    /// Detaches drivers through device capture and schedules CoreAudio cleanup.
    private func capture(_ service: io_service_t) {
        let id = entryID(service)
        let label = describe(service)
        do {
            let device = try IOUSBHostDevice(__ioService: service, options: [.deviceCapture], queue: queue) { [weak self] _, message, _ in
                guard message == serviceTerminated else { return }
                // Unplugged, or the display went to sleep; a new device will match on return.
                self?.captured.removeValue(forKey: id)?.device.destroy()
                self?.writeState()
                log("released \(label) (device went away)")
            }
            let blocked = USBRegistry.blocked(service, audioOnly: false)
            if let blocked { failed.remove(blocked) }
            captured[id] = Capture(device: device, blocked: blocked)
            log("captured \(label)")
            forEachInterface(of: service) { claimOrQueue($0, blocked: blocked) }
            writeState()
            scheduleAudioRestart()
        } catch {
            log("failed to capture \(label): \(error.localizedDescription)")
        }
    }

    /// Opens an interface exclusively; returns false while another client holds it.
    private func claim(_ service: io_service_t, blocked: DaemonState.Blocked?) -> Bool {
        let id = entryID(service)
        let number: Int = property(service, "bInterfaceNumber") ?? -1
        let label = describe(service) + " interface \(number)"
        guard let interface = try? IOUSBHostInterface(__ioService: service, options: [], queue: queue, interestHandler: { [weak self] _, message, _ in
            guard message == serviceTerminated else { return }
            self?.claimed.removeValue(forKey: id)?.interface.destroy()
            self?.writeState()
            log("released \(label) (device went away)")
        }) else { return false }
        claimed[id] = Claim(interface: interface, blocked: blocked)
        writeState()
        log("claimed \(label)")
        return true
    }

    /// Batches arrivals over 5s, then restarts usbaudiod and races to claim interfaces.
    /// Makes at most three attempts if another client reclaims pending interfaces.
    private func scheduleAudioRestart() {
        pendingAudioRestart?.cancel()
        let work = DispatchWorkItem { [self] in
            log("restarting usbaudiod so CoreAudio drops claimed devices")
            killUSBAudio()
            let deadline = Date().addingTimeInterval(5)
            while !pending.isEmpty, Date() < deadline {
                for (id, waiting) in pending where claim(waiting.service, blocked: waiting.blocked) {
                    IOObjectRelease(waiting.service)
                    pending.removeValue(forKey: id)
                }
                usleep(2_000)
            }
            writeState()
            guard !pending.isEmpty else { restartAttempts = 0; return }
            restartAttempts += 1
            if restartAttempts < 3 {
                log("usbaudiod reclaimed \(pending.count) interface(s), retrying")
                scheduleAudioRestart()
            } else {
                log("giving up on \(pending.count) interface(s) after \(restartAttempts) usbaudiod restarts")
                failed.formUnion(pending.values.compactMap(\.blocked))
                pending.values.forEach { IOObjectRelease($0.service) }
                pending.removeAll()
                writeState()
                restartAttempts = 0
            }
        }
        pendingAudioRestart = work
        queue.asyncAfter(deadline: .now() + 5, execute: work)
    }

    /// Calls `body` with each interface a device publishes; services are released afterwards.
    private func forEachInterface(of device: io_service_t, _ body: (io_service_t) -> Void) {
        var children: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(device, kIOServicePlane, &children) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(children) }
        while case let child = IOIteratorNext(children), child != 0 {
            if IOObjectConformsTo(child, "IOUSBHostInterface") != 0 { body(child) }
            IOObjectRelease(child)
        }
    }

    /// Writes one public row per device whose interfaces are all held.
    /// Devices with interfaces still pending or given up are left out.
    private func writeState() {
        let incomplete = failed.union(pending.values.compactMap(\.blocked))
        let records = (captured.values.compactMap(\.blocked) + claimed.values.compactMap(\.blocked))
            .filter { !incomplete.contains($0) }
        let blocked = Set(records).sorted {
            if $0.id.description != $1.id.description { return $0.id.description < $1.id.description }
            return $0.location < $1.location
        }
        let state = DaemonState(pid: getpid(), version: usbblockVersion, started: started, blocked: blocked)
        do {
            try writeAtomic(JSONEncoder().encode(state), to: DaemonState.path, mode: 0o644)
        } catch {
            log("cannot write daemon state: \(error.localizedDescription)")
        }
    }

    /// Returns the registry identity used to track a single device or interface.
    private func entryID(_ service: io_service_t) -> UInt64 {
        var id: UInt64 = 0
        IORegistryEntryGetRegistryEntryID(service, &id)
        return id
    }

    /// Reads a registry property as the requested Swift type.
    private func property<T>(_ service: io_service_t, _ key: String) -> T? {
        IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? T
    }

    /// Formats a device name and bus location for diagnostic logs.
    private func describe(_ service: io_service_t) -> String {
        let name: String = property(service, "USB Product Name") ?? property(service, "kUSBProductString") ?? "unknown"
        let location: Int = property(service, "locationID") ?? 0
        return String(format: "%@ @ 0x%08x", name, location)
    }
}

