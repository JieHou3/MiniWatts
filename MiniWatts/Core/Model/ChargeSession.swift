import Foundation

/// One point on a session's charge curve.
nonisolated struct ChargeSample: Codable, Hashable, Identifiable {
    /// Seconds since the session started.
    let offset: TimeInterval
    /// Nil means that rail was unavailable for that sample. Older session files
    /// contain numeric values here and decode unchanged through Optional.
    let inputWatts: Double?
    let batteryWatts: Double?
    let inputVoltage: Double?
    let dualPathInputWatts: Double?
    let dualPathBatteryWatts: Double?
    let levelRateInputWatts: Double?
    let estimatedPercent: Double?
    let pmuSystemLoadWatts: Double?
    let splitPathState: String?
    let impedanceRatio: Double?
    let calibrationGain: Double?
    let percent: Int
    let batteryTemperature: Double?
    let hottestTemperature: Double?
    /// True while `ProcessInfo.thermalState` was `.serious` or `.critical`.
    let throttled: Bool

    var id: TimeInterval { offset }

    init(offset: TimeInterval,
         inputWatts: Double?,
         batteryWatts: Double?,
         inputVoltage: Double? = nil,
         dualPathInputWatts: Double? = nil,
         dualPathBatteryWatts: Double? = nil,
         levelRateInputWatts: Double? = nil,
         estimatedPercent: Double? = nil,
         pmuSystemLoadWatts: Double? = nil,
         splitPathState: String? = nil,
         impedanceRatio: Double? = nil,
         calibrationGain: Double? = nil,
         percent: Int,
         batteryTemperature: Double?,
         hottestTemperature: Double?,
         throttled: Bool) {
        self.offset = offset
        self.inputWatts = inputWatts
        self.batteryWatts = batteryWatts
        self.inputVoltage = inputVoltage
        self.dualPathInputWatts = dualPathInputWatts
        self.dualPathBatteryWatts = dualPathBatteryWatts
        self.levelRateInputWatts = levelRateInputWatts
        self.estimatedPercent = estimatedPercent
        self.pmuSystemLoadWatts = pmuSystemLoadWatts
        self.splitPathState = splitPathState
        self.impedanceRatio = impedanceRatio
        self.calibrationGain = calibrationGain
        self.percent = percent
        self.batteryTemperature = batteryTemperature
        self.hottestTemperature = hottestTemperature
        self.throttled = throttled
    }

    var effectiveInputWatts: Double? {
        dualPathInputWatts ?? inputWatts
    }

    var effectiveBatteryWatts: Double? {
        if let dualPathBatteryWatts { return dualPathBatteryWatts }
        if let dualIn = dualPathInputWatts, let rawIn = inputWatts,
           rawIn > 1, dualIn > rawIn * 1.35, let rawCell = batteryWatts {
            return rawCell * 2
        }
        return batteryWatts
    }
}

/// Everything recorded between plugging in and unplugging.
nonisolated struct ChargeSession: Codable, Identifiable, Hashable {
    let id: UUID
    let start: Date
    var end: Date?
    var startPercent: Int
    var endPercent: Int
    var totals: EnergyTotals
    var samples: [ChargeSample]
    var peakInputWatts: Double
    var peakBatteryWatts: Double
    var peakBatteryTemperature: Double?
    var adapterName: String?
    var adapterRatedWatts: Double?
    var isWireless: Bool
    /// Seconds spent with the system thermally throttling.
    var throttledSeconds: TimeInterval
    /// Best path-resistance fit made during the session, milliohms — the charger's
    /// regulation, the cable and both plugs together. See `PathResistanceMeter`.
    ///
    /// Optional, and often nil: wireless sessions have no cable to measure, and a
    /// session whose current never moved never produced a fit. Optional also keeps
    /// the file backward compatible — `decodeIfPresent` reads a history written
    /// before this existed.
    var pathMilliohms: Double?
    /// How many samples that fit rested on, so a thin fit is not read as equal to a
    /// solid one when two sessions are compared.
    var pathSamples: Int?

    var isOpen: Bool { end == nil }
    var duration: TimeInterval { (end ?? .now).timeIntervalSince(start) }
    var gainedPercent: Int { max(endPercent - startPercent, 0) }

    /// Copy to fall back to when the adapter never identified itself. The adapter's
    /// own name is hardware and is shown verbatim; this is the only half that is
    /// translated, so the two are kept apart rather than merged into one `String`.
    var fallbackTitle: LocalizedStringResource {
        isWireless ? "Wireless charger" : "Unknown adapter"
    }

    /// Share of the session spent under thermal throttling, 0…1.
    var throttledFraction: Double {
        guard duration > 0 else { return 0 }
        return min(throttledSeconds / duration, 1)
    }

    init(start: Date, startPercent: Int, adapterName: String?, adapterRatedWatts: Double?, isWireless: Bool) {
        self.id = UUID()
        self.start = start
        self.end = nil
        self.startPercent = startPercent
        self.endPercent = startPercent
        self.totals = EnergyTotals()
        self.samples = []
        self.peakInputWatts = 0
        self.peakBatteryWatts = 0
        self.peakBatteryTemperature = nil
        self.adapterName = adapterName
        self.adapterRatedWatts = adapterRatedWatts
        self.isWireless = isWireless
        self.throttledSeconds = 0
        self.pathMilliohms = nil
        self.pathSamples = nil
    }

    /// Takes the fit if it rests on at least as much as whatever is already stored.
    ///
    /// A session outlives a renegotiation, and the meter resets on one: a 5 V stretch
    /// and a 9 V stretch each produce their own fit of the same physical path. The
    /// later fit starts from nothing, so replacing unconditionally would trade a fit
    /// made over an hour for one made over ten seconds. The better-supported one wins,
    /// whichever came first.
    mutating func recordPathFit(_ estimate: PathResistanceEstimate?) {
        guard let estimate, estimate.sampleCount >= (pathSamples ?? 0) else { return }
        pathMilliohms = estimate.milliohms
        pathSamples = estimate.sampleCount
    }

    /// Exports session summary metadata and per-sample telemetry (including power
    /// estimation curves, fractional coulomb SOC, PMU system load, and split-path
    /// state) as UTF-8 CSV for spreadsheet analysis or sharing.
    func exportCSV(deviceModel: String,
                   appVersion: String,
                   effectiveBatteryWh: Double,
                   batteryHealthPercent: Double,
                   chargeLimitPercent: Int,
                   chargeLimitMapsTo100: Bool,
                   uiDeviceBatteryLevel: Float?) -> String {
        func escape(_ raw: String) -> String {
            if raw.contains(",") || raw.contains("\"") || raw.contains("\n") {
                return "\"" + raw.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
            return raw
        }
        func fmt(_ value: Double?, _ decimals: Int = 2) -> String {
            guard let value, value.isFinite else { return "" }
            return String(format: "%.\(decimals)f", value)
        }

        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        var lines: [String] = ["Field,Value"]
        func meta(_ key: String, _ value: String) {
            lines.append("\(escape(key)),\(escape(value))")
        }

        meta("AppVersion", appVersion)
        meta("Device", deviceModel)
        meta("Start", iso.string(from: start))
        meta("End", end.map { iso.string(from: $0) } ?? "in_progress")
        meta("Duration_s", String(format: "%.0f", duration))
        meta("Adapter", adapterName ?? (isWireless ? "Wireless charger" : "Unknown adapter"))
        meta("Rated_W", fmt(adapterRatedWatts, 0))
        meta("Transport", isWireless ? "Wireless" : "USB-C")
        meta("StartPercent", "\(startPercent)")
        meta("EndPercent", "\(endPercent)")
        meta("GainedPercent", "\(gainedPercent)")
        meta("Delivered_Wh", fmt(totals.measuredInputWattHours, 3))
        meta("Stored_Wh", fmt(totals.batteryWattHours, 3))
        meta("RawDelivered_Wh", fmt(totals.measuredRawInputWattHours, 3))
        meta("RawStored_Wh", fmt(totals.rawBatteryWattHours, 3))
        meta("CellShare_pct", fmt(totals.chargePathEfficiencyPercent, 1))
        meta("PeakInput_W", fmt(peakInputWatts, 2))
        meta("PeakCell_W", fmt(peakBatteryWatts, 2))
        meta("PeakBatteryTemp_C", fmt(peakBatteryTemperature, 1))
        meta("PathResistance_mOhm", fmt(pathMilliohms, 0))
        meta("Throttled_s", String(format: "%.0f", throttledSeconds))
        meta("EffectiveBattery_Wh", fmt(effectiveBatteryWh, 2))
        meta("BatteryHealth_pct", fmt(batteryHealthPercent, 2))
        meta("ChargeLimit_pct", "\(chargeLimitPercent)")
        meta("ChargeLimitMapsTo100", chargeLimitMapsTo100 ? "true" : "false")
        meta("UIDeviceBatteryLevel", uiDeviceBatteryLevel.map { String(format: "%.4f", $0) } ?? "")
        meta("SampleCount", "\(samples.count)")

        lines.append("")
        lines.append("Offset_s,Elapsed,Percent,EstPercent,RawInput_W,RawCell_W,InputVoltage_V,PMUSysLoad_W,SplitState,ImpedanceRatio,DualPathEst_W,DualPathCell_W,LevelRateEst_W,CalibGain_k,BatteryTemp_C,HottestTemp_C,Throttled")

        for s in samples {
            let row = [
                String(format: "%.1f", s.offset),
                escape(Formatting.duration(s.offset)),
                "\(s.percent)",
                fmt(s.estimatedPercent, 2),
                fmt(s.inputWatts, 2),
                fmt(s.batteryWatts, 2),
                fmt(s.inputVoltage, 3),
                fmt(s.pmuSystemLoadWatts, 2),
                escape(s.splitPathState ?? ""),
                fmt(s.impedanceRatio, 2),
                fmt(s.dualPathInputWatts, 2),
                fmt(s.dualPathBatteryWatts ?? s.effectiveBatteryWatts, 2),
                fmt(s.levelRateInputWatts, 2),
                fmt(s.calibrationGain, 2),
                fmt(s.batteryTemperature, 1),
                fmt(s.hottestTemperature, 1),
                s.throttled ? "1" : "0",
            ].joined(separator: ",")
            lines.append(row)
        }
        return lines.joined(separator: "\n")
    }
}

/// Persists charge sessions as a single JSON file in Application Support.
///
/// Encoding and writing happen on a background queue. They used to happen inline on
/// whatever thread called: at the ceiling of 60 sessions × 1,500 samples the file is
/// several megabytes, so the periodic save during a charge was a multi-hundred
/// millisecond stall on the main thread every thirty seconds, and the load in
/// `PowerMonitor.init` was the same stall before the first frame.
///
/// Writes are coalesced: a save issued while one is already queued replaces it, so a
/// burst of calls costs one encode.
/// `@unchecked Sendable` because the checker cannot see the confinement: every
/// mutable member (`pending`) is touched only from inside `queue`, which is serial,
/// and `url` is a `let`.
nonisolated final class SessionStore: @unchecked Sendable {
    /// Sessions kept on disk; older ones are dropped oldest-first.
    private static let sessionLimit = 60
    /// Points kept per session. Longer sessions are halved in place as they grow.
    static let sampleLimit = 1_500
    /// Seconds between recorded points.
    static let sampleInterval: TimeInterval = 5

    private let url: URL
    private let queue = DispatchQueue(label: "org.zhaohe.MiniWatts.sessions", qos: .utility)
    /// Guarded by `queue`. Holds at most the newest pending write.
    private var pending: [ChargeSession]?
    /// Set on the queue when a history file exists but cannot be decoded. The
    /// original is moved aside before a later save is allowed to replace it.
    private var lastReadWarning: String?

    init(filename: String = "charge-sessions.json") {
        let directory = (try? FileManager.default.url(for: .applicationSupportDirectory,
                                                      in: .userDomainMask,
                                                      appropriateFor: nil,
                                                      create: true))
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        url = directory.appendingPathComponent(filename)
    }

    /// Reads the file. Call this off the main thread — `loaded()` does that for you.
    private func read() -> [ChargeSession] {
        lastReadWarning = nil
        guard let data = try? Data(contentsOf: url) else { return [] }
        do {
            let sessions = try JSONDecoder().decode([ChargeSession].self, from: data)
            return sessions.sorted { $0.start > $1.start }
        } catch {
            let stamp = Int(Date.now.timeIntervalSince1970)
            let backupURL = url.deletingPathExtension()
                .appendingPathExtension("corrupt-\(stamp).json")
            // Moved, not copied. A copy left the unreadable file where it was, so
            // until a session was saved over it every launch set aside another
            // one, several megabytes each at the size this file can reach. If the
            // move fails the copy is still better than nothing.
            if (try? FileManager.default.moveItem(at: url, to: backupURL)) == nil {
                try? data.write(to: backupURL, options: .atomic)
            }
            lastReadWarning = "Session history could not be decoded; the original was kept as \(backupURL.lastPathComponent)."
            return []
        }
    }

    func loaded() async -> [ChargeSession] {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.read()) }
        }
    }

    func readWarning() async -> String? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.lastReadWarning) }
        }
    }

    /// Queues a write and returns immediately.
    func save(_ sessions: [ChargeSession]) {
        queue.async {
            let hadPending = self.pending != nil
            self.pending = sessions
            // One drain task per burst: if a write is already queued behind us it
            // will pick up whatever `pending` holds by the time it runs.
            guard !hadPending else { return }
            self.queue.async { self.drain() }
        }
    }

    /// Must run on `queue`.
    private func drain() {
        guard let sessions = pending else { return }
        pending = nil
        let trimmed = Array(sessions.sorted { $0.start > $1.start }.prefix(Self.sessionLimit))
        guard let data = try? JSONEncoder().encode(trimmed) else { return }
        try? data.write(to: url, options: .atomic)
    }

    func deleteAll() {
        queue.async {
            self.pending = nil
            try? FileManager.default.removeItem(at: self.url)
        }
    }
}
