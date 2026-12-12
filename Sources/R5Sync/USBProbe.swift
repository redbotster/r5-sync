import Foundation
import IOKit
import IOKit.usb

/// Looks at the raw USB bus (below ImageCaptureCore) so we can tell
/// "camera not plugged in" apart from "plugged in but macOS's camera service is stuck".
enum USBProbe {
    struct Device { let name: String; let productID: Int; let highSpeedOnly: Bool }

    static let canonVendorID = 0x04a9

    static func canonDevicesOnBus() -> [Device] {
        guard let match = IOServiceMatching("IOUSBHostDevice") else { return [] }
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, match, &iter) == KERN_SUCCESS else { return [] }
        defer { IOObjectRelease(iter) }
        var out: [Device] = []
        while case let svc = IOIteratorNext(iter), svc != 0 {
            defer { IOObjectRelease(svc) }
            func prop(_ k: String) -> Any? {
                IORegistryEntryCreateCFProperty(svc, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
            }
            guard (prop("idVendor") as? Int) == canonVendorID else { continue }
            let name = prop("USB Product Name") as? String ?? "Canon device"
            let pid = prop("idProduct") as? Int ?? 0
            // Device Speed: 0 low, 1 full, 2 high (USB 2.0), 3+ super speed (USB 3.x)
            let speed = prop("Device Speed") as? Int ?? 3
            out.append(Device(name: name, productID: pid, highSpeedOnly: speed <= 2))
        }
        return out
    }
}
