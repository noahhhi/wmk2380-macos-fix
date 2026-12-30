import AppKit
import ColorSync
import CoreGraphics
import Foundation
import IOKit

@_silgen_name("IOAVServiceCreateWithService")
func IOAVServiceCreateWithService(_ allocator: CFAllocator?, _ service: io_service_t) -> CFTypeRef?

@_silgen_name("IOAVServiceCopyEDID")
func IOAVServiceCopyEDID(_ service: CFTypeRef, _ outData: UnsafeMutablePointer<CFData?>) -> IOReturn

@_silgen_name("IOAVServiceSetVirtualEDIDMode")
func IOAVServiceSetVirtualEDIDMode(_ service: CFTypeRef, _ mode: UInt32, _ edidData: CFData?) -> IOReturn

@_silgen_name("CGDisplayCreateUUIDFromDisplayID")
func CGDisplayCreateUUIDFromDisplayID(_ displayID: CGDirectDisplayID) -> Unmanaged<CFUUID>?

let kVendorHi: UInt8 = 0x5D
let kVendorLo: UInt8 = 0xAB
let kProductLo: UInt8 = 0x80
let kProductHi: UInt8 = 0x23
let kVendorID: UInt32 = 0x5DAB
let kProductID: UInt32 = 0x2380

func defaultAppSupportDir() -> URL {
    FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/WMK2380", isDirectory: true)
}

func defaultEDIDPath() -> URL {
    defaultAppSupportDir().appendingPathComponent("wmk2380_p3_600nits_bt2020.bin")
}

func defaultSDRProfilePath() -> URL {
    FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/ColorSync/Profiles/WMK2380/WMK2380_LGD_P3_D65_Gamma2.2_RGB49-47-49.icc")
}

func logMsg(_ msg: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    print("[\(ts)] \(msg)")
    fflush(stdout)
}

@discardableResult
func withWMK2380AVService<T>(_ body: (CFTypeRef, Data, String) throws -> T) rethrows -> T? {
    var iter: io_iterator_t = 0
    guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("DCPAVServiceProxy"), &iter) == KERN_SUCCESS else {
        return nil
    }
    defer { IOObjectRelease(iter) }

    while case let svc = IOIteratorNext(iter), svc != 0 {
        defer { IOObjectRelease(svc) }
        var pathBuf = [CChar](repeating: 0, count: 512)
        IORegistryEntryGetPath(svc, kIOServicePlane, &pathBuf)
        let path = String(cString: pathBuf)
        guard let av = IOAVServiceCreateWithService(kCFAllocatorDefault, svc) else { continue }
        var curEDID: CFData?
        guard IOAVServiceCopyEDID(av, &curEDID) == KERN_SUCCESS,
              let cur = curEDID as Data?,
              cur.count >= 16 else { continue }
        if cur[8] == kVendorHi && cur[9] == kVendorLo && cur[10] == kProductLo && cur[11] == kProductHi {
            return try body(av, cur, path)
        }
    }
    return nil
}

func applyVirtualEDIDIfNeeded(edidURL: URL, force: Bool = false) -> Bool {
    guard let target = try? Data(contentsOf: edidURL),
          target.count == 256,
          target[8] == kVendorHi, target[9] == kVendorLo,
          target[10] == kProductLo, target[11] == kProductHi else {
        fputs("Invalid or missing 256-byte WMK2380 EDID file at \(edidURL.path)\n", stderr)
        return false
    }

    let outcome = withWMK2380AVService { av, cur, path -> Bool in
        if !force && cur.count == 256 && cur == target {
            return true
        }
        let kr = IOAVServiceSetVirtualEDIDMode(av, 1, target as CFData)
        if kr == KERN_SUCCESS {
            logMsg("Applied 600-nit P3 Virtual EDID to WMK2380 (\(path))")
            return true
        } else {
            fputs("IOAVServiceSetVirtualEDIDMode failed: \(String(format: "0x%08x", kr))\n", stderr)
            return false
        }
    }
    return outcome ?? false
}

func restoreFactoryEDID() -> Bool {
    let outcome = withWMK2380AVService { av, _, path -> Bool in
        let kr = IOAVServiceSetVirtualEDIDMode(av, 0, nil)
        if kr == KERN_SUCCESS {
            logMsg("Restored factory EDID on WMK2380 (\(path))")
            return true
        } else {
            fputs("Restore failed: \(String(format: "0x%08x", kr))\n", stderr)
            return false
        }
    }
    return outcome ?? false
}

func syncColorProfile(sdrProfileURL: URL) {
    for screen in NSScreen.screens {
        guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID else {
            continue
        }
        guard CGDisplayVendorNumber(displayID) == kVendorID && CGDisplayModelNumber(displayID) == kProductID else {
            continue
        }
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue() else {
            continue
        }

        let isHDR = screen.maximumPotentialExtendedDynamicRangeColorComponentValue > 1.05
        let deviceClass = kColorSyncDisplayDeviceClass.takeUnretainedValue()
        let info = ColorSyncDeviceCopyDeviceInfo(deviceClass, uuid)?.takeRetainedValue() as? [String: Any]
        let custom = info?["CustomProfiles"] as? [String: Any]
        let currentURL = custom?["1"] as? URL

        if isHDR {
            // In HDR10 mode, clear CustomProfiles["1"] so macOS uses the native BT.2020 + PQ factory HDR profile (no SDR vcgt distortion)
            if currentURL != nil {
                let resetDict: [CFString: Any] = ["1" as CFString: kCFNull!]
                let ok = ColorSyncDeviceSetCustomProfiles(deviceClass, uuid, resetDict as CFDictionary)
                logMsg("HDR10 active (EDR=\(String(format: "%.2f", screen.maximumPotentialExtendedDynamicRangeColorComponentValue))) -> switched to native HDR10 factory profile (ok=\(ok))")
            }
        } else {
            // In SDR mode, ensure the calibrated LG P3 + vcgt profile is set as default
            guard FileManager.default.fileExists(atPath: sdrProfileURL.path) else {
                fputs("SDR profile missing at \(sdrProfileURL.path)\n", stderr)
                return
            }
            if currentURL?.standardizedFileURL != sdrProfileURL.standardizedFileURL {
                let setDict: [CFString: Any] = ["1" as CFString: sdrProfileURL as CFURL]
                let ok = ColorSyncDeviceSetCustomProfiles(deviceClass, uuid, setDict as CFDictionary)
                logMsg("SDR active -> switched to calibrated SDR profile \(sdrProfileURL.lastPathComponent) (ok=\(ok))")
            }
        }
    }
}

func printStatus(sdrProfileURL: URL) {
    let found = withWMK2380AVService { _, cur, path -> Bool in
        let hdrBytes = cur.count >= 0xB0 ? cur[0xA5..<0xB0].map { String(format: "%02X", $0) }.joined(separator: " ") : "N/A"
        print("IOAVService Path: \(path)")
        print("Active EDID CTA Bytes (0xA5..0xAF): \(hdrBytes)")
        if cur.count >= 0xB0 {
            let cv = Double(cur[0xAD])
            let nits = 50.0 * pow(2.0, cv / 32.0)
            print(String(format: "EDID Peak Luminance Code: %d (%.1f nits)", cur[0xAD], nits))
        }
        return true
    }
    if found == nil {
        print("WMK2380 not currently detected on DCPAVServiceProxy.")
    }
    for screen in NSScreen.screens {
        guard let displayID = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
              CGDisplayVendorNumber(displayID) == kVendorID && CGDisplayModelNumber(displayID) == kProductID else {
            continue
        }
        let edr = screen.maximumPotentialExtendedDynamicRangeColorComponentValue
        print("DisplayID: \(displayID), Mode: \(edr > 1.05 ? "HDR10" : "SDR"), maxPotentialEDR: \(String(format: "%.2f", edr))")
        print("Active ColorSpace: \(screen.colorSpace?.localizedName ?? "unknown")")
        if let uuid = CGDisplayCreateUUIDFromDisplayID(displayID)?.takeRetainedValue(),
           let info = ColorSyncDeviceCopyDeviceInfo(kColorSyncDisplayDeviceClass.takeUnretainedValue(), uuid)?.takeRetainedValue() as? [String: Any] {
            print("ColorSync CustomProfiles: \(info["CustomProfiles"] ?? "none (using Factory HDR/SDR profile)")")
        }
    }
    print("Configured SDR Profile Target: \(sdrProfileURL.path)")
}

let args = CommandLine.arguments
let cmd = args.count >= 2 ? args[1] : "status"

var edidURL = defaultEDIDPath()
var sdrURL = defaultSDRProfilePath()
var autoEDID = false
var idx = 2
while idx < args.count {
    if args[idx] == "--edid", idx + 1 < args.count {
        edidURL = URL(fileURLWithPath: args[idx + 1])
        idx += 2
    } else if args[idx] == "--sdr-icc", idx + 1 < args.count {
        sdrURL = URL(fileURLWithPath: args[idx + 1])
        idx += 2
    } else if args[idx] == "--auto-edid" {
        autoEDID = true
        idx += 1
    } else if cmd == "apply" && !args[idx].hasPrefix("--") {
        edidURL = URL(fileURLWithPath: args[idx])
        idx += 1
    } else {
        idx += 1
    }
}

switch cmd {
case "status":
    printStatus(sdrProfileURL: sdrURL)
case "apply":
    if !applyVirtualEDIDIfNeeded(edidURL: edidURL, force: true) { exit(1) }
case "apply-if-needed":
    if !applyVirtualEDIDIfNeeded(edidURL: edidURL, force: false) { exit(1) }
case "restore":
    if !restoreFactoryEDID() { exit(1) }
case "sync-profile":
    syncColorProfile(sdrProfileURL: sdrURL)
case "watch":
    let app = NSApplication.shared
    app.setActivationPolicy(.prohibited)
    var pendingWork: DispatchWorkItem?
    let reconcile = {
        pendingWork?.cancel()
        let item = DispatchWorkItem {
            if autoEDID {
                _ = applyVirtualEDIDIfNeeded(edidURL: edidURL, force: false)
            }
            syncColorProfile(sdrProfileURL: sdrURL)
        }
        pendingWork = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: item)
    }
    NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { _ in
        reconcile()
    }
    NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { _ in
        reconcile()
    }
    logMsg("Started WMK2380 watcher (autoEDID=\(autoEDID), SDR ICC=\(sdrURL.lastPathComponent))")
    if autoEDID {
        _ = applyVirtualEDIDIfNeeded(edidURL: edidURL, force: false)
    }
    syncColorProfile(sdrProfileURL: sdrURL)
    app.run()
default:
    fputs("Usage: wmk2380-edid-ctl <status | apply [edid.bin] | apply-if-needed | restore | sync-profile | watch [--auto-edid]> [--edid path] [--sdr-icc path]\n", stderr)
    exit(2)
}
