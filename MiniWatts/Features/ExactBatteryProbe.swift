import Foundation
import UIKit

/// Snapshot of non-App-Store 1% battery level probes plus public `UIDevice.batteryLevel`.
struct ExactBatteryProbeReport: Sendable, Hashable {
    let statusBarCapacity: Int?
    let statusBarDetail: String?
    let systemStatusPercent: Int?
    let mobileGestaltPercent: Int?
    let uiDeviceLevel: Float?

    /// Selects the highest-confidence 1% integer reading that stays plausible
    /// relative to `powerd`'s 5%-quantized capacity (rejecting sandbox dummy values
    /// such as `1` returned by `MobileGestalt` when the phone is actually at `64%`).
    func bestExactPercent(near powerdPercent: Int?) -> (percent: Int, source: String)? {
        let parsedDetail = statusBarDetail.flatMap { text -> Int? in
            let digits = text.filter(\.isNumber)
            return Int(digits)
        }
        let candidates: [(Int?, String)] = [
            (statusBarCapacity, "StatusBar"),
            (parsedDetail, "StatusBarText"),
            (systemStatusPercent, "SystemStatus"),
            (mobileGestaltPercent, "MobileGestalt"),
        ]
        for (value, source) in candidates {
            guard let value, (1...100).contains(value) else { continue }
            if let powerdPercent, abs(value - powerdPercent) > 5 { continue }
            return (value, source)
        }
        return nil
    }

    func summary(powerdPercent: Int?) -> String {
        let sbCap = statusBarCapacity.map(String.init) ?? "—"
        let sbText = statusBarDetail ?? "—"
        let sysStat = systemStatusPercent.map(String.init) ?? "—"
        let mg = mobileGestaltPercent.map(String.init) ?? "—"
        let ui = (uiDeviceLevel ?? -1) >= 0 ? String(format: "%.4f", uiDeviceLevel!) : "—"
        let best = bestExactPercent(near: powerdPercent)
        let active = best.map { "\($0.percent)% via \($0.source)" }
            ?? "none (powerd \(powerdPercent.map { "\($0)%" } ?? "—"))"
        return "StatusBar=\(sbCap) (\(sbText)), SystemStatus=\(sysStat), MobileGestalt=\(mg), UIDevice=\(ui) -> active: \(active)"
    }
}

/// Safely probes undocumented status-bar / system-status / MobileGestalt getters
/// available to sideloaded builds in case iOS 27 exposes true 1% precision.
/// Every KVC lookup is guarded by `responds(to:)` and `dlopen`/`dlsym` checks so
/// stripped or changed OS classes fail quietly without exceptions.
@MainActor
final class ExactBatteryProbe {
    private typealias MGCopyAnswerFn = @convention(c) (CFString) -> Unmanaged<CFTypeRef>?

    private var cachedLocalStatusBar: NSObject?
    private var triedLocalStatusBar = false

    private var systemStatusLoaded = false
    private var statusDomain: NSObject?

    private var mgLoaded = false
    private var mgCopyAnswer: MGCopyAnswerFn?

    func read() -> ExactBatteryProbeReport {
        UIDevice.current.isBatteryMonitoringEnabled = true
        let uiLevel = UIDevice.current.batteryLevel
        let (sbCapacity, sbDetail) = readStatusBarBattery()
        let sysStatusPct = readSystemStatusPercent()
        let mgPct = readMobileGestaltPercent()
        return ExactBatteryProbeReport(
            statusBarCapacity: sbCapacity,
            statusBarDetail: sbDetail,
            systemStatusPercent: sysStatusPct,
            mobileGestaltPercent: mgPct,
            uiDeviceLevel: uiLevel
        )
    }

    private func readStatusBarBattery() -> (capacity: Int?, detail: String?) {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first,
              let manager = scene.statusBarManager as NSObject? else {
            return (nil, nil)
        }

        if !triedLocalStatusBar {
            triedLocalStatusBar = true
            let createSel = NSSelectorFromString("createLocalStatusBar")
            if manager.responds(to: createSel),
               let obj = manager.perform(createSel)?.takeUnretainedValue() as? NSObject {
                cachedLocalStatusBar = obj
            }
        }

        var statusBarObjects: [NSObject] = []
        if let local = cachedLocalStatusBar {
            statusBarObjects.append(local)
        }
        if let existing = objectValue(for: "_statusBar", on: manager) {
            statusBarObjects.append(existing)
        }

        for candidate in statusBarObjects {
            let modern = objectValue(for: "statusBar", on: candidate) ?? candidate
            guard let data = objectValue(for: "currentData", on: modern),
                  let batteryEntry = objectValue(for: "batteryEntry", on: data) else {
                continue
            }
            let capacity = intValue(for: "capacity", on: batteryEntry)
            let detail = stringValue(for: "detailString", on: batteryEntry)
            if capacity != nil || detail != nil {
                return (capacity, detail)
            }
        }
        return (nil, nil)
    }

    private func readSystemStatusPercent() -> Int? {
        if !systemStatusLoaded {
            systemStatusLoaded = true
            _ = dlopen("/System/Library/PrivateFrameworks/SystemStatus.framework/SystemStatus", RTLD_LAZY)
            if let cls = NSClassFromString("STBatteryStatusDomain") as? NSObject.Type,
               cls.instancesRespond(to: NSSelectorFromString("init")) {
                statusDomain = cls.init()
            }
        }
        guard let domain = statusDomain,
              let data = objectValue(for: "data", on: domain) else {
            return nil
        }
        return intValue(for: "percentCharge", on: data)
    }

    private func readMobileGestaltPercent() -> Int? {
        if !mgLoaded {
            mgLoaded = true
            if let handle = dlopen("/usr/lib/libMobileGestalt.dylib", RTLD_LAZY),
               let sym = dlsym(handle, "MGCopyAnswer") {
                mgCopyAnswer = unsafeBitCast(sym, to: MGCopyAnswerFn.self)
            }
        }
        guard let mgCopyAnswer,
              let raw = mgCopyAnswer("BatteryCurrentCapacity" as CFString)?.takeRetainedValue(),
              let number = raw as? NSNumber else {
            return nil
        }
        return number.intValue
    }

    private func objectValue(for key: String, on object: NSObject) -> NSObject? {
        guard object.responds(to: NSSelectorFromString(key)) else { return nil }
        return object.value(forKey: key) as? NSObject
    }

    private func intValue(for key: String, on object: NSObject) -> Int? {
        guard object.responds(to: NSSelectorFromString(key)) else { return nil }
        return (object.value(forKey: key) as? NSNumber)?.intValue
    }

    private func stringValue(for key: String, on object: NSObject) -> String? {
        guard object.responds(to: NSSelectorFromString(key)) else { return nil }
        return object.value(forKey: key) as? String
    }
}
