import Foundation
import Observation

/// How charging power is presented across the main gauges.
///
/// Raw sensor values (`PowerSnapshot.inputWatts` / `batteryWatts`) remain
/// uncompensated for Raw data and diagnostics regardless of display mode.
nonisolated enum PowerDisplayMode: String, CaseIterable, Hashable, Sendable {
    case raw
    case dualPath
    case levelRate
}

/// Verified rated battery pack energy for common Apple devices.
nonisolated struct BatteryPreset: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let wattHours: Double

    static let catalog: [BatteryPreset] = [
        BatteryPreset(id: "iphone18pm_esim", name: "iPhone 18 Pro Max (eSIM)", wattHours: 21.75),
        BatteryPreset(id: "iphone18pm_sim", name: "iPhone 18 Pro Max (SIM)", wattHours: 21.06),
        BatteryPreset(id: "iphone18p_esim", name: "iPhone 18 Pro (eSIM)", wattHours: 16.76),
        BatteryPreset(id: "iphone18p_sim", name: "iPhone 18 Pro (SIM)", wattHours: 15.86),
        BatteryPreset(id: "iphone17pm_esim", name: "iPhone 17 Pro Max (eSIM)", wattHours: 19.77),
        BatteryPreset(id: "iphone17pm_sim", name: "iPhone 17 Pro Max (SIM)", wattHours: 18.75),
        BatteryPreset(id: "iphone17p_esim", name: "iPhone 17 Pro (eSIM)", wattHours: 16.56),
        BatteryPreset(id: "iphone17p_sim", name: "iPhone 17 Pro (SIM)", wattHours: 15.53),
        BatteryPreset(id: "iphone17", name: "iPhone 17", wattHours: 14.35),
        BatteryPreset(id: "iphone_air", name: "iPhone Air", wattHours: 12.26),
        BatteryPreset(id: "iphone16pm", name: "iPhone 16 Pro Max", wattHours: 18.17),
        BatteryPreset(id: "iphone16p", name: "iPhone 16 Pro", wattHours: 13.94),
        BatteryPreset(id: "iphone15pm", name: "iPhone 15 Pro Max", wattHours: 17.11),
        BatteryPreset(id: "ipad_pro_13", name: "iPad Pro 13\" (M4 / M5)", wattHours: 38.99),
        BatteryPreset(id: "ipad_pro_11", name: "iPad Pro 11\" (M4 / M5)", wattHours: 31.29),
        BatteryPreset(id: "ipad_air_13", name: "iPad Air 13\"", wattHours: 36.59),
        BatteryPreset(id: "ipad_air_11", name: "iPad Air 11\"", wattHours: 28.93),
    ]
}

/// One point in the rolling live chart.
nonisolated struct LiveSample: Identifiable, Hashable {
    let date: Date
    let inputWatts: Double?
    let batteryWatts: Double?
    let dualPathInputWatts: Double?
    let dualPathBatteryWatts: Double?
    let levelRateInputWatts: Double?
    let hottestTemperature: Double?
    var id: Date { date }
}

/// Drives every probe on a one-second tick and merges the results into one
/// observable object the whole UI reads from.
@Observable
final class PowerMonitor {
    // MARK: Published state

    private(set) var snapshot = PowerSnapshot()
    private(set) var live: [LiveSample] = []
    private(set) var devices: [ExternalBatteryDevice] = []
    private(set) var sessions: [ChargeSession] = []
    private(set) var currentSession: ChargeSession?
    private(set) var sessionTotals = EnergyTotals()
    /// Watts estimated from how fast the percentage moves. The only way to see
    /// discharge power: no discharge-current sensor is exposed to a sandboxed app.
    private(set) var rateEstimateWatts: Double?
    /// Dual-path + live SoC load estimate when split-path charging is active.
    private(set) var dualPathEstimate: DualPathPowerEstimate?
    /// Battery-level rate charge power into the cell (W) and inferred input (W).
    private(set) var levelRateBatteryWatts: Double?
    private(set) var levelRateInputWatts: Double?
    /// Continuous coulomb-integrated fractional battery % anchored to real gauge jumps.
    private(set) var estimatedBatteryPercent: Double?
    /// Empirical gain (`gaugeWh / cellSensorWh`) applied to `batteryWatts` in the coulomb estimator.
    private(set) var levelRateCalibrationGain: Double?
    /// True once at least one real gauge transition calibrated `levelRateCalibrationGain`.
    private(set) var levelRateIsGaugeAnchored = false
    /// Raw `UIDevice.current.batteryLevel` reported from UIKit (`0.0000...1.0000`).
    private(set) var uiDeviceBatteryLevel: Float?
    /// Live Ohm's Law baseline & apparent impedance ratio for instant dual-path detection.
    private(set) var impedanceStatus: ImpedanceSplitStatus = .empty
    /// Resolved split-path state combining `PMUConfiguration`, Ohm's Law, and `LevelRateCheck`.
    private(set) var resolvedSplitState: SplitPathHardwareState = .unknown
    private(set) var splitDetectionSource: String = "none"
    /// True when the current charge level is in or past the configured charge-limit plateau.
    private(set) var levelRateExcludedByLimit = false
    /// Exponentially smoothed Q0 cell/input efficiency ratio (`0.75...0.96`).
    private(set) var smoothedChargeEfficiency: Double?
    /// Time to 80 % and to full, from the same level changes, while charging. See
    /// `ChargeForecast`.
    private(set) var chargeForecast: ChargeForecast?
    /// The level's rise against the cell sensors over the same stretch, while
    /// charging. See `LevelRateCheck`.
    private(set) var levelRateCheck: LevelRateCheck?
    /// Resistance of the whole charging path — charger, cable, both plugs — inferred
    /// from how the port voltage sags as the current rises. Nil until the current
    /// has moved far enough for the fit to mean anything. See `PathResistanceMeter`.
    private(set) var pathResistance: PathResistanceEstimate?
    private(set) var diagnostics: [String] = []
    /// Every power source powerd reports, not just the internal battery.
    ///
    /// BatteryCenter is built on this same list — it has a `_BCPowerSourceController`
    /// and registers for power-source change notifications — so if accessories are
    /// reachable at all from a sandboxed app, they show up here.
    private(set) var powerSources: [[String: Any]] = []
    /// False until the session file has been read. Nothing is written before then:
    /// the load is asynchronous now, and a save that landed first would overwrite
    /// the whole history with an empty array.
    private(set) var isLoaded = false

    /// Whether to hold the screen awake while the phone is plugged in.
    ///
    /// The screen locking is what used to end a charge session two minutes in — the
    /// tick stops with the app, and a full charge could never be recorded. Applied
    /// by `RootView`, which is where UIKit belongs; `Core` stays UI-free.
    var keepScreenAwakeWhileCharging: Bool {
        didSet { UserDefaults.standard.set(keepScreenAwakeWhileCharging, forKey: Self.keepAwakeKey) }
    }

    /// Whether to keep the 1 Hz sensor tick and session recorder alive in the
    /// background while charging via an inaudible mixed audio session.
    var keepRecordingInBackground: Bool {
        didSet { UserDefaults.standard.set(keepRecordingInBackground, forKey: Self.backgroundRecordingKey) }
    }

    /// Whether to show the charging live activity on the Lock Screen, in the Dynamic
    /// Island and in StandBy. Applied by `RootView`, like the setting above.
    var showsLiveActivityWhileCharging: Bool {
        didSet { UserDefaults.standard.set(showsLiveActivityWhileCharging, forKey: Self.liveActivityKey) }
    }

    /// The reading used by the compact Dynamic Island presentation. This changes
    /// presentation only; the activity remains charger-bound.
    var liveActivityMetric: LiveActivityMetric {
        didSet {
            UserDefaults.standard.set(liveActivityMetric.rawValue,
                                      forKey: Self.liveActivityMetricKey)
        }
    }

    /// Celsius, Fahrenheit, or whatever the system's region asks for (#25). Kept in
    /// the standard defaults like every other setting, and mirrored into the App
    /// Group's so the widget extension can follow it.
    var temperatureUnitSetting: TemperatureUnitSetting {
        didSet {
            UserDefaults.standard.set(temperatureUnitSetting.rawValue, forKey: TemperatureUnitSetting.storageKey)
            TemperatureUnitSetting.sharedDefaults?.set(temperatureUnitSetting.rawValue,
                                                       forKey: TemperatureUnitSetting.storageKey)
        }
    }

    /// The scale every temperature on screen is written in.
    var temperatureUnit: TemperatureDisplayUnit { temperatureUnitSetting.resolved }

    /// Whether the session power history chart overlays the input voltage (V) curve.
    var showVoltageCurve: Bool {
        didSet { UserDefaults.standard.set(showVoltageCurve, forKey: Self.showVoltageCurveKey) }
    }

    /// Whether the session power history chart overlays the battery level (%) curve.
    var showBatteryLevelCurve: Bool {
        didSet { UserDefaults.standard.set(showBatteryLevelCurve, forKey: Self.showBatteryLevelCurveKey) }
    }

    /// Whether the power estimation history chart overlays the battery cell temperature curve.
    var showCellTemperatureCurve: Bool {
        didSet { UserDefaults.standard.set(showCellTemperatureCurve, forKey: Self.showCellTemperatureCurveKey) }
    }

    /// Active power display mode on the main gauges (`raw`, `dualPath`, `levelRate`).
    var powerDisplayMode: PowerDisplayMode {
        didSet { UserDefaults.standard.set(powerDisplayMode.rawValue, forKey: Self.powerDisplayModeKey) }
    }

    /// Actual battery health / capacity ratio (e.g. `100.66%` on a fresh battery).
    var batteryHealthPercent: Double {
        didSet { UserDefaults.standard.set(batteryHealthPercent, forKey: Self.batteryHealthPercentKey) }
    }

    /// User-configured charge limit percentage (`100` = disabled, `80`/`85`/`90`/`95`).
    var chargeLimitPercent: Int {
        didSet { UserDefaults.standard.set(chargeLimitPercent, forKey: Self.chargeLimitPercentKey) }
    }

    /// True when iOS / adaptive charging displays `100%` upon hitting a `< 100%` limit.
    var chargeLimitMapsTo100: Bool {
        didSet { UserDefaults.standard.set(chargeLimitMapsTo100, forKey: Self.chargeLimitMapsTo100Key) }
    }

    /// Cadence (in seconds: `1`, `3`, or `5`) for refreshing the rolling %-rate estimate.
    var estimationUpdateInterval: Int {
        didSet { UserDefaults.standard.set(estimationUpdateInterval, forKey: Self.estimationUpdateIntervalKey) }
    }

    let thermal = ThermalMonitor()

    /// Called at the end of every tick. `RootView` installs it and fans the reading
    /// out to the live activity, the widget and the floating meter.
    ///
    /// A closure rather than SwiftUI's `onChange`, which is what this used to be:
    /// view updates stop when the app leaves the screen, and off screen is exactly
    /// when the floating meter is the only thing still showing a number.
    var onTick: ((PowerSnapshot) -> Void)?

    /// Usable pack energy, used to turn %/h into watts. Read from IOKit where the
    /// sandbox allows it, otherwise from the value the user sets in Settings.
    var batteryWattHours: Double {
        get {
            if let capacity = snapshot.designCapacity, capacity > 0 {
                return Double(capacity) * Self.nominalCellVoltage / 1000
            }
            return configuredBatteryWattHours
        }
    }

    var configuredBatteryWattHours: Double {
        didSet { UserDefaults.standard.set(configuredBatteryWattHours, forKey: Self.wattHoursKey) }
    }

    /// Effective usable battery energy after applying health % and any remapped charge limit.
    var effectiveBatteryWattHours: Double {
        let clampedHealth = min(max(batteryHealthPercent, 50.0), 120.0)
        let base = batteryWattHours * (clampedHealth / 100.0)
        let limitScale = (chargeLimitPercent < 100 && chargeLimitMapsTo100)
            ? Double(chargeLimitPercent) / 100.0
            : 1.0
        return base * limitScale
    }

    var sensorsAvailable: Bool { sensorServiceCount > 0 }
    var deviceModelIdentifier: String {
        #if targetEnvironment(simulator)
        return "\(PowerSnapshot.modelIdentifier) (simulator)"
        #else
        return PowerSnapshot.modelIdentifier
        #endif
    }

    /// A rated pack energy for the models one has been found for, with where it came
    /// from. It only sets the default: a value entered in Settings always wins.
    struct ModelRating: Sendable {
        let wattHours: Double
        let source: String
    }

    /// Kept short on purpose. Every entry is a figure someone checked, and a wrong
    /// default is worse than the generic one — the user sees a number, not a guess.
    ///
    /// - iPhone 18 Pro Max (iPhone19,7 from issue #16's dump; iPhone19,3 per
    ///   ChargeSpeed): 5,567 mAh in iFixit's teardown, 21.75 Wh.
    /// - iPhone 17 Pro Max (iPhone18,2): 5,088 mAh × 3.87 V, 19.7 Wh, ChargeSpeed's
    ///   figure, which its author notes was not checked against a source. That is the
    ///   eSIM-only pack; models with a SIM tray are listed smaller.
    static let modelRating: ModelRating? = {
        switch PowerSnapshot.modelIdentifier {
        case "iPhone19,3", "iPhone19,7":
            return ModelRating(wattHours: 21.75, source: "iFixit teardown, 5,567 mAh")
        case "iPhone18,2":
            return ModelRating(wattHours: 19.7, source: "5,088 mAh × 3.87 V")
        default:
            return nil
        }
    }()

    /// What the pack energy starts at before anything is set in Settings.
    static var defaultBatteryWattHours: Double { modelRating?.wattHours ?? 15.0 }

    // MARK: Private

    private static let nominalCellVoltage = 3.87
    private static let wattHoursKey = "batteryWattHours"
    private static let keepAwakeKey = "keepScreenAwakeWhileCharging"
    private static let backgroundRecordingKey = "keepRecordingInBackground"
    private static let liveActivityKey = "showsLiveActivityWhileCharging"
    private static let liveActivityMetricKey = "liveActivityMetric"
    private static let showVoltageCurveKey = "showVoltageCurve"
    private static let showBatteryLevelCurveKey = "showBatteryLevelCurve"
    private static let showCellTemperatureCurveKey = "showCellTemperatureCurve"
    private static let powerDisplayModeKey = "powerDisplayMode"
    private static let batteryHealthPercentKey = "batteryHealthPercent"
    private static let chargeLimitPercentKey = "chargeLimitPercent"
    private static let chargeLimitMapsTo100Key = "chargeLimitMapsTo100"
    private static let estimationUpdateIntervalKey = "estimationUpdateInterval"
    private static let liveWindow = 180
    private static let holdDebounceInterval: TimeInterval = 30
    private static let maximumRateObservationGap: TimeInterval = 120
    /// Longest step between two ticks that still counts as watching continuously.
    /// The same ten seconds the energy integrator allows.
    private static let rateContinuityInterval: TimeInterval = 10

    private let probeService = SensorProbe()
    private let batteryCenter = BatteryCenterBridge()
    private let energy = EnergyAccumulator()
    private let resistance = PathResistanceMeter()
    private let impedanceSplit = ImpedanceSplitDetector()
    private let store = SessionStore()

    private var task: Task<Void, Never>?
    private var tick = 0
    private var lastSampleWrite: Date = .distantPast
    private var lastPersist: Date = .distantPast
    private var lastExternalConnected: Bool?
    /// The last moment the phone was actually observed plugged in. A session is
    /// closed at this point rather than at `.now`, so a charge that ended while the
    /// app was suspended is not recorded as having run until the app came back.
    private var lastConnectedObservation: Date?
    /// Last foreground observation used to accumulate thermal-pressure time. Long
    /// gaps are excluded for the same reason the energy integrator excludes them:
    /// the app cannot know what happened while it was suspended.
    private var lastThermalObservationDate: Date?
    /// Set by `deleteAllSessions`. The load is asynchronous, so a delete that lands
    /// while it is still in flight would otherwise have the file's contents merged
    /// back in on top of it a moment later.
    private var discardedStoredSessions = false
    /// Each moment the level changed, with the running cell-sensor energy at that
    /// moment, so the level's rise and the sensors can be compared over one stretch.
    private var percentLog: [(date: Date, percent: Int, cellWattHours: Double, cellSeconds: TimeInterval)] = []
    /// Running integral of the cell sensors' watts, and how many seconds of it were
    /// actually observed. Only differences between two log entries are ever used.
    private var cellWattHours: Double = 0
    private var cellSeconds: TimeInterval = 0
    private var lastCellSample: (date: Date, watts: Double)?
    private var lastChargingFlag: Bool?
    private var lastRateObservationDate: Date?
    private var lastSplitPathHardwareState: SplitPathHardwareState = .unknown
    private var lastSplitTransitionDate: Date?
    private var coulombPercent: Double?
    private var lastCoulombTickDate: Date?
    private var coulombAnchorPercent: Int?
    private var coulombAnchorRealPercent: Double?
    private var coulombIsFivePercentStepped = false
    private var coulombGain: Double = 1.0
    private var coulombGaugeCalibrated = false
    private var lastGainSplitState: SplitPathHardwareState = .unknown
    private var stableHoldState: ChargeHoldState?
    private var holdCandidate: ChargeHoldState?
    private var holdCandidateSince: Date?
    private var sensorServiceCount: Int = 0
    /// Why the session history came up empty, when the file was there and could not
    /// be read. Kept apart from `diagnostics` because that list is rebuilt whenever
    /// the sensor count changes — on the first plug event, an appended line was gone.
    private var storeWarning: String?

    init() {
        let defaults = UserDefaults.standard
        let stored = defaults.double(forKey: Self.wattHoursKey)
        configuredBatteryWattHours = stored > 0 ? stored : Self.defaultBatteryWattHours
        // Defaults to on: recording a whole charge is the point of the History tab,
        // and it cannot happen if the screen locks after thirty seconds.
        keepScreenAwakeWhileCharging = defaults.object(forKey: Self.keepAwakeKey) as? Bool ?? true
        keepRecordingInBackground = defaults.object(forKey: Self.backgroundRecordingKey) as? Bool ?? true
        showsLiveActivityWhileCharging = defaults.object(forKey: Self.liveActivityKey) as? Bool ?? true
        liveActivityMetric = defaults.string(forKey: Self.liveActivityMetricKey)
            .flatMap(LiveActivityMetric.init(rawValue:)) ?? .chargingPower
        temperatureUnitSetting = defaults.string(forKey: TemperatureUnitSetting.storageKey)
            .flatMap(TemperatureUnitSetting.init(rawValue:)) ?? .automatic
        showVoltageCurve = defaults.object(forKey: Self.showVoltageCurveKey) as? Bool ?? true
        showBatteryLevelCurve = defaults.object(forKey: Self.showBatteryLevelCurveKey) as? Bool ?? true
        showCellTemperatureCurve = defaults.object(forKey: Self.showCellTemperatureCurveKey) as? Bool ?? true
        powerDisplayMode = defaults.string(forKey: Self.powerDisplayModeKey)
            .flatMap(PowerDisplayMode.init(rawValue:)) ?? .dualPath
        let storedHealth = defaults.double(forKey: Self.batteryHealthPercentKey)
        batteryHealthPercent = (50.0...120.0).contains(storedHealth) ? storedHealth : 100.0
        let storedLimit = defaults.object(forKey: Self.chargeLimitPercentKey) as? Int ?? 100
        chargeLimitPercent = [80, 85, 90, 95, 100].contains(storedLimit) ? storedLimit : 100
        chargeLimitMapsTo100 = defaults.object(forKey: Self.chargeLimitMapsTo100Key) as? Bool ?? false
        let storedCadence = defaults.object(forKey: Self.estimationUpdateIntervalKey) as? Int ?? 1
        estimationUpdateInterval = [1, 3, 5].contains(storedCadence) ? storedCadence : 1
        sensorServiceCount = probeService.initialServiceCount
        collectDiagnostics()
        Task { await loadStoredSessions() }
    }

    func updateUIDeviceBatteryLevel(_ level: Float) {
        uiDeviceBatteryLevel = (level >= 0 && level <= 1) ? level : nil
    }

    /// Reads the session file off the main thread and merges it in.
    private func loadStoredSessions() async {
        let stored = await store.loaded()
        if let warning = await store.readWarning() {
            storeWarning = warning
            collectDiagnostics()
        }
        guard !discardedStoredSessions else {
            isLoaded = true
            return
        }
        let restored = stored.map { session in
            // A session left open by a crash or a force quit is closed at its
            // last recorded point rather than being resumed.
            guard session.end == nil else { return session }
            var closed = session
            closed.end = session.start.addingTimeInterval(session.samples.last?.offset ?? 0)
            return closed
        }
        .filter(Self.isWorthKeeping)
        // A charge may have started and finished while the file was being read, so
        // merge rather than assign, keeping whatever this run has already recorded.
        let known = Set(sessions.map(\.id))
        sessions = (sessions + restored.filter { !known.contains($0.id) })
            .sorted { $0.start > $1.start }
        isLoaded = true
    }

    // MARK: Lifecycle

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while let self, !Task.isCancelled {
                await self.refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Stops the tick but leaves any open session open.
    ///
    /// This is what backgrounding does now. It used to close the session, which made
    /// the History tab close to useless: `scenePhase` leaves `.active` for a pulled-down
    /// Control Center, an incoming call, the app switcher and the screen locking, so an
    /// overnight charge was recorded as a scatter of two-minute fragments instead of one
    /// session. The integrator already discards gaps longer than ten seconds, so a
    /// resumed session reports honest totals and `integratedSeconds` records how much of
    /// the wall clock was actually watched.
    func pause() {
        task?.cancel()
        task = nil
        persist()
    }

    // MARK: Refresh

    private func refresh() async {
        tick += 1
        thermal.update()

        let result = await probeService.read(lastExternalConnected: lastExternalConnected,
                                             periodicRescan: tick % 15 == 0)
        guard !Task.isCancelled else { return }
        let current = stabilizedHoldSnapshot(result.snapshot)
        // Only Raw data reads this. It used to be assigned under `#if DEBUG`, when that
        // screen was Debug-only; now that the page ships, the guard made its "powerd
        // power sources" panel report none in every release build — a false statement
        // on the one page whose job is to show what the probes actually returned. The
        // write costs nothing while that page is closed: `@Observable` invalidates only
        // views that read the property, and no other view does.
        powerSources = result.sources
        snapshot = current
        if sensorServiceCount != result.serviceCount {
            sensorServiceCount = result.serviceCount
            collectDiagnostics()
        }
        if tick % 5 == 1 {
            devices = batteryCenter.read()
        }

        impedanceStatus = impedanceSplit.add(current)
        let percentChanged = updateRateEstimate(current)
        updatePowerEstimates(current, percentJustChanged: percentChanged)
        appendLive(current)
        resistance.add(current)
        pathResistance = resistance.estimate
        updateSession(current)
        lastExternalConnected = current.externalConnected
        onTick?(current)
    }

    /// One fresh reading for the Shortcuts action, with none of the tick's side effects.
    ///
    /// `refresh()` cannot be reused for this. It opens and samples charge sessions and
    /// persists them, feeds the resistance fit, drives the live activity and the widget
    /// through `onTick`, and republishes `snapshot`. Shortcuts wakes the app in the
    /// background — possibly every few minutes, for an automation — and each of those
    /// would leave a one-sample session in History. This reads and returns.
    ///
    /// The HID service list is re-enumerated first. The tick does that on plug events,
    /// but the tick is paused whenever the app is in the background, which is exactly
    /// when Shortcuts runs it: a charger plugged in since the last tick would have no
    /// sensors in the list, and charging power would come back as no reading while the
    /// phone was plainly charging. Enumerating is cheap; a stale list is not.
    func readNow() async -> PowerSnapshot {
        await probeService.readNow()
    }

    private func appendLive(_ snapshot: PowerSnapshot) {
        let sample = LiveSample(date: snapshot.date,
                                inputWatts: snapshot.inputWatts,
                                batteryWatts: snapshot.batteryWatts,
                                dualPathInputWatts: resolvedDualPathInputWatts,
                                dualPathBatteryWatts: resolvedDualPathBatteryWatts,
                                levelRateInputWatts: levelRateInputWatts,
                                hottestTemperature: snapshot.hottestSensor?.value)
        live.append(sample)
        if live.count > Self.liveWindow {
            live.removeFirst(live.count - Self.liveWindow)
        }
    }

    // MARK: Sessions

    private func updateSession(_ snapshot: PowerSnapshot) {
        if snapshot.externalConnected {
            lastConnectedObservation = snapshot.date
            if currentSession == nil {
                openSession(snapshot)
            }
            energy.add(snapshot, dualPathEstimate: dualPathEstimate)
            sessionTotals = energy.totals
            recordSample(snapshot)
        } else {
            closeSessionIfNeeded()
        }

        if currentSession != nil, snapshot.date.timeIntervalSince(lastPersist) >= 30 {
            persist()
        }
    }

    private func openSession(_ snapshot: PowerSnapshot) {
        energy.reset()
        sessionTotals = energy.totals
        currentSession = ChargeSession(start: snapshot.date,
                                       startPercent: snapshot.percent ?? 0,
                                       adapterName: snapshot.adapterName,
                                       adapterRatedWatts: snapshot.adapterRatedWatts,
                                       isWireless: snapshot.isWirelessInput)
        lastSampleWrite = .distantPast
        lastThermalObservationDate = snapshot.date
    }

    private func recordSample(_ snapshot: PowerSnapshot) {
        guard var session = currentSession else { return }

        session.endPercent = snapshot.percent ?? session.endPercent
        session.totals = energy.totals
        let effectiveInWatts = dualPathEstimate?.inputWatts ?? snapshot.inputWatts ?? 0
        let effectiveCellWatts = dualPathEstimate?.batteryWatts ?? snapshot.batteryWatts ?? 0
        session.peakInputWatts = max(session.peakInputWatts, effectiveInWatts)
        session.peakBatteryWatts = max(session.peakBatteryWatts, effectiveCellWatts)
        if let temperature = snapshot.batteryTemperature {
            session.peakBatteryTemperature = max(session.peakBatteryTemperature ?? temperature, temperature)
        }
        // The adapter identifies itself a beat after the plug event, and may step up
        // (e.g. 30 W -> 45 W) once PD negotiation completes, so track the highest rating.
        if session.adapterName == nil { session.adapterName = snapshot.adapterName }
        if let rated = snapshot.adapterRatedWatts, rated > (session.adapterRatedWatts ?? 0) {
            session.adapterRatedWatts = rated
        }
        if let previous = lastThermalObservationDate {
            let interval = snapshot.date.timeIntervalSince(previous)
            if interval > 0, interval <= 10, thermal.state.isThrottling {
                session.throttledSeconds += interval
            }
        }
        lastThermalObservationDate = snapshot.date
        // Carried on every tick rather than at close: the fit is what History uses to
        // compare one cable with another, and a session that ends while the app is
        // suspended is closed from `lastConnectedObservation` without another reading.
        session.recordPathFit(resistance.estimate)

        if snapshot.date.timeIntervalSince(lastSampleWrite) >= SessionStore.sampleInterval {
            lastSampleWrite = snapshot.date
            let inputVoltage = snapshot.isWirelessInput
                ? (snapshot.wirelessInputVoltage ?? snapshot.adapterVoltageMillivolts.map { Double($0) / 1000 })
                : (snapshot.usbInputVoltage ?? snapshot.adapterVoltageMillivolts.map { Double($0) / 1000 })
            session.samples.append(ChargeSample(offset: snapshot.date.timeIntervalSince(session.start),
                                                inputWatts: snapshot.inputWatts,
                                                batteryWatts: snapshot.batteryWatts,
                                                inputVoltage: inputVoltage,
                                                dualPathInputWatts: resolvedDualPathInputWatts,
                                                dualPathBatteryWatts: resolvedDualPathBatteryWatts,
                                                levelRateInputWatts: levelRateInputWatts,
                                                estimatedPercent: estimatedBatteryPercent,
                                                pmuSystemLoadWatts: snapshot.pmuSystemLoadWatts,
                                                splitPathState: {
                                                    if resolvedSplitState == .split {
                                                        return "split(\(splitDetectionSource))"
                                                    }
                                                    if resolvedSplitState == .single,
                                                       splitDetectionSource == "ohm-single" || splitDetectionSource == "pmu-low" {
                                                        return "single(\(splitDetectionSource))"
                                                    }
                                                    return resolvedSplitState.rawValue
                                                }(),
                                                impedanceRatio: impedanceStatus.ratio,
                                                calibrationGain: levelRateCalibrationGain,
                                                percent: snapshot.percent ?? session.endPercent,
                                                batteryTemperature: snapshot.batteryTemperature,
                                                hottestTemperature: snapshot.hottestSensor?.value,
                                                throttled: thermal.state.isThrottling))
            // A very long charge is thinned in place: every other point goes, which
            // halves the resolution without losing the shape of the curve.
            if session.samples.count > SessionStore.sampleLimit {
                session.samples = session.samples.enumerated().compactMap { $0.offset.isMultiple(of: 2) ? $0.element : nil }
            }
        }
        currentSession = session
    }

    private func closeSessionIfNeeded() {
        guard var session = currentSession else { return }
        // The end is the last moment the charger was actually seen, not now. Unplug
        // the phone while the app is suspended and the next tick after it wakes is
        // the first that knows — dating the end from that tick would stretch every
        // such session across however long the app was away.
        session.end = max(lastConnectedObservation ?? snapshot.date, session.start)
        lastConnectedObservation = nil
        session.totals = energy.totals
        currentSession = nil
        energy.reset()
        sessionTotals = EnergyTotals()
        lastThermalObservationDate = nil
        if Self.isWorthKeeping(session) {
            sessions.insert(session, at: 0)
        }
        // Persist either way: the periodic save wrote this session while it was
        // open, so the file has to be rewritten even when it is being discarded.
        persist()
    }

    /// A stretch of being plugged in that moved no energy is a cable reseat, or a
    /// phone sitting at 100 %, not a charge worth keeping.
    private static func isWorthKeeping(_ session: ChargeSession) -> Bool {
        session.totals.inputWattHours > 0.001 || session.gainedPercent > 0
    }

    private func persist() {
        guard isLoaded else { return }
        lastPersist = .now
        store.save(sessions + (currentSession.map { [$0] } ?? []))
    }

    func deleteSession(_ session: ChargeSession) {
        sessions.removeAll { $0.id == session.id }
        persist()
    }

    /// Every recorded session on the same adapter that produced a path-resistance
    /// fit, including this one, lowest resistance first.
    ///
    /// This is the comparison the number is actually for. A path resistance on its
    /// own is hard to judge — it carries the charger's regulation and both sets of
    /// contacts as well as the cable — but the same charger measured through two
    /// cables differs only by the cable and the plugs, so the difference between two
    /// rows here is the thing a user can act on.
    ///
    /// Matched on the adapter's own name, which is hardware and is compared verbatim.
    /// Wireless sessions are excluded: there is no cable in them to compare.
    func pathFitsSharingAdapter(with session: ChargeSession) -> [ChargeSession] {
        // This session has to be in the comparison for the comparison to be about it.
        // Without a fit of its own it would be a list of other sessions under a
        // heading that claims to say something about this one.
        guard let adapter = session.adapterName, !session.isWireless,
              session.pathMilliohms != nil else { return [] }
        let matching = sessions.filter {
            $0.adapterName == adapter && !$0.isWireless && $0.pathMilliohms != nil
        }
        // One row is not a comparison; it is the same number again.
        guard matching.count > 1 else { return [] }
        return matching.sorted { ($0.pathMilliohms ?? 0) < ($1.pathMilliohms ?? 0) }
    }

    func deleteAllSessions() {
        discardedStoredSessions = true
        sessions.removeAll()
        currentSession = nil
        energy.reset()
        sessionTotals = EnergyTotals()
        lastThermalObservationDate = nil
        store.deleteAll()
    }

    // MARK: Charge hold state

    /// Apply a short hysteresis window to the inferred hold state. A single HID
    /// sample can lose the battery-current rail while the phone is still charging;
    /// requiring the opposite state to persist avoids flickering between “hold” and
    /// “not charging”. Explicit unplug/charge/full transitions clear immediately.
    ///
    /// The first reading of a run is taken as it stands; only a change from it has
    /// to persist. Making the first one settle as well put thirty seconds of “hold
    /// status unknown” on every cold launch during a real hold — which, with an 80 %
    /// charge limit, is most launches — and `.unknown` is reserved for a missing
    /// current sensor, which that was not: the sensor was answering, with zero.
    private func stabilizedHoldSnapshot(_ snapshot: PowerSnapshot) -> PowerSnapshot {
        let observed = snapshot.measuredHoldState

        if stableHoldState == nil {
            stableHoldState = observed
            holdCandidate = nil
            holdCandidateSince = nil
        } else if !snapshot.externalConnected || snapshot.isCharging || snapshot.fullyCharged {
            stableHoldState = .notHeld
            holdCandidate = nil
            holdCandidateSince = nil
        } else if observed == .unknown {
            // Preserve the last known state while the current sensor is absent.
            holdCandidate = nil
            holdCandidateSince = nil
        } else if observed == stableHoldState {
            holdCandidate = nil
            holdCandidateSince = nil
        } else if holdCandidate != observed {
            holdCandidate = observed
            holdCandidateSince = snapshot.date
        } else if let since = holdCandidateSince,
                  snapshot.date.timeIntervalSince(since) >= Self.holdDebounceInterval {
            stableHoldState = observed
            holdCandidate = nil
            holdCandidateSince = nil
        }

        var adjusted = snapshot
        adjusted.setHoldStateOverride(stableHoldState ?? observed)
        return adjusted
    }

    // MARK: Rate estimate

    /// True when the phone is in the final top-off / adaptive charge-limit zone,
    /// which would otherwise inject a fake jump or plateau into %-rate math.
    func isExcludedByChargeLimit(_ snapshot: PowerSnapshot) -> Bool {
        guard snapshot.isCharging else { return false }
        if snapshot.isFinishingCharge || snapshot.isChargingOnHold { return true }
        guard chargeLimitPercent < 100 else { return false }
        let level = snapshot.percent ?? 0
        if chargeLimitMapsTo100 {
            return level >= 95
        }
        return level >= chargeLimitPercent
    }

    /// Tracks level transitions and converts the slope into watts. Two transitions
    /// are needed because the first sample lands mid-percent. Returns `true` when
    /// a new transition was recorded on this tick.
    @discardableResult
    private func updateRateEstimate(_ snapshot: PowerSnapshot) -> Bool {
        integrateCellEnergy(snapshot)
        levelRateExcludedByLimit = isExcludedByChargeLimit(snapshot)

        if !snapshot.externalConnected {
            lastSplitPathHardwareState = .unknown
            lastSplitTransitionDate = nil
        } else {
            let currentState = resolveSplitPath(snapshot).state
            if currentState != .unknown {
                if lastSplitPathHardwareState != .unknown && currentState != lastSplitPathHardwareState {
                    lastSplitTransitionDate = snapshot.date
                    levelRateCheck = nil
                }
                lastSplitPathHardwareState = currentState
            }
        }

        guard let percent = snapshot.percent else {
            rateEstimateWatts = nil
            levelRateCheck = nil
            chargeForecast = nil
            lastRateObservationDate = nil
            return false
        }

        // What a hole in the observations costs depends on what happened in it, so
        // the log is not thrown away on every `pause()`: two transitions take
        // minutes to arrive, and someone who only ever glances at the app would
        // never see an estimate at all.
        if let previousDate = lastRateObservationDate {
            let gap = snapshot.date.timeIntervalSince(previousDate)
            if gap > Self.maximumRateObservationGap || gap < 0 {
                // The app was suspended or the source clock moved. A slope across
                // that hole would look like a near-zero discharge rate.
                percentLog.removeAll()
                rateEstimateWatts = nil
                levelRateCheck = nil
                chargeForecast = nil
            } else if gap > Self.rateContinuityInterval, percentLog.last?.percent != percent {
                // A short hole, and the level moved somewhere inside it. When is
                // not known — only that it was before now — and stamping it now
                // would shorten the next step and overstate the rate. Start again
                // from this level: a log's first entry is never used as a time.
                // The last estimate stays up; it is at most two minutes old.
                percentLog.removeAll()
                levelRateCheck = nil
            }
            // A short hole the level sat still through has lost nothing: the log
            // only holds the moments the level changed.
        }
        lastRateObservationDate = snapshot.date

        if lastChargingFlag != snapshot.isCharging {
            lastChargingFlag = snapshot.isCharging
            percentLog.removeAll()
            rateEstimateWatts = nil
            levelRateCheck = nil
            chargeForecast = nil
        }

        if snapshot.isCharging && levelRateExcludedByLimit {
            return false
        }

        var percentJustChanged = false
        if percentLog.last?.percent != percent {
            percentLog.append((snapshot.date, percent, cellWattHours, cellSeconds))
            if percentLog.count > 7 { percentLog.removeFirst(percentLog.count - 7) }
            percentJustChanged = true
        }
        let transitions = percentLog.dropFirst()
        guard transitions.count >= 2, let first = transitions.first, let last = transitions.last else {
            return percentJustChanged
        }
        let hours = last.date.timeIntervalSince(first.date) / 3600
        guard hours > 0 else { return percentJustChanged }
        let estimate = Double(last.percent - first.percent) / 100 * effectiveBatteryWattHours / hours
        rateEstimateWatts = estimate
        chargeForecast = snapshot.isCharging
            ? ChargeForecast(levelChanges: transitions.map { ($0.date, $0.percent) })
            : nil
        let transitionCutoff = lastSplitTransitionDate ?? .distantPast
        let postTransition = transitions.filter { $0.date >= transitionCutoff }
        if postTransition.count >= 2, let cFirst = postTransition.first, let cLast = postTransition.last {
            let cHours = cLast.date.timeIntervalSince(cFirst.date) / 3600
            if cHours > 0 {
                let cWatts = Double(cLast.percent - cFirst.percent) / 100 * effectiveBatteryWattHours / cHours
                updateLevelRateCheck(levelWatts: cWatts, from: cFirst, to: cLast, charging: snapshot.isCharging)
            }
        }
        return percentJustChanged
    }

    private func resolveSplitPath(_ snapshot: PowerSnapshot) -> (state: SplitPathHardwareState, source: String) {
        if impedanceStatus.state == .split {
            return (.split, "ohm")
        }
        if impedanceStatus.state == .single {
            return (.single, "ohm-single")
        }
        if snapshot.splitPathHardwareState == .split {
            if (snapshot.inputWatts ?? 0) >= 11.0 {
                return (.split, "pmu")
            }
            return (.single, "pmu-low")
        }
        if snapshot.splitPathHardwareState == .single {
            if levelRateCheck?.verdict == .sensorsShort,
               lastSplitTransitionDate == nil,
               snapshot.mayReadHalfInput,
               (snapshot.inputWatts ?? 0) >= 14.0 {
                return (.split, "level")
            }
            return (.single, "pmu-single")
        }
        if levelRateCheck?.verdict == .sensorsShort,
           snapshot.mayReadHalfInput,
           (snapshot.inputWatts ?? 0) >= 14.0 {
            return (.split, "level")
        }
        return (.unknown, "none")
    }

    /// Updates the two power estimators:
    /// 1. Dual-path + live PMU SoC load (`2 * Q0 - P_sys`) driven by `PMUConfiguration`,
    ///    Ohm's Law `R_app / R_base` impedance jump, and `LevelRateCheck`.
    /// 2. Plan B coulomb-integrated + 5%-anchor calibrated rate estimator.
    private func updatePowerEstimates(_ snapshot: PowerSnapshot, percentJustChanged: Bool) {
        if !snapshot.externalConnected {
            smoothedChargeEfficiency = nil
        } else if snapshot.isCharging,
                  let rIn = snapshot.inputWatts, rIn > 2,
                  let rCell = snapshot.batteryWatts, rCell > 1,
                  rCell <= rIn {
            // Skip transient system-load bursts (e.g. app switching drawing CPU/GPU/display
            // power off Q0) so heavy bursts do not poison steady-state conversion efficiency.
            let ratio = rCell / rIn
            if ratio >= 0.78 {
                let sampleEff = min(max(ratio, 0.78), 0.95)
                smoothedChargeEfficiency = smoothedChargeEfficiency.map { $0 * 0.8 + sampleEff * 0.2 } ?? sampleEff
            }
        }

        let (splitState, splitSource) = resolveSplitPath(snapshot)
        resolvedSplitState = splitState
        splitDetectionSource = splitSource

        let suppressDual = (levelRateCheck?.verdict == .agrees && splitState != .split)
        if splitState == .split && !suppressDual {
            dualPathEstimate = snapshot.dualPathEstimate(forceActive: true)
        } else {
            dualPathEstimate = nil
        }

        guard snapshot.isCharging, !levelRateExcludedByLimit else {
            coulombPercent = nil
            lastCoulombTickDate = nil
            coulombAnchorPercent = nil
            coulombAnchorRealPercent = nil
            coulombIsFivePercentStepped = false
            coulombGaugeCalibrated = false
            lastGainSplitState = .unknown
            estimatedBatteryPercent = nil
            levelRateCalibrationGain = nil
            levelRateIsGaugeAnchored = false
            levelRateBatteryWatts = nil
            levelRateInputWatts = nil
            return
        }

        if splitState != .unknown {
            if lastGainSplitState != .unknown && splitState != lastGainSplitState {
                if coulombGaugeCalibrated {
                    // Preserve calibrated coulomb continuity across 2x <-> 1x transitions
                    // by rescaling the proven cell gain rather than blanking out for minutes.
                    coulombGain = (splitState == .split)
                        ? min(max(coulombGain * 2.0, 1.65), 2.15)
                        : min(max(coulombGain / 2.0, 0.85), 1.15)
                } else {
                    coulombGain = (splitState == .split) ? 2.0 : 1.0
                }
            }
            lastGainSplitState = splitState
        }

        if coulombAnchorPercent == nil {
            coulombAnchorPercent = snapshot.percent
            coulombAnchorRealPercent = snapshot.percent.map(Double.init)
            coulombPercent = coulombAnchorRealPercent
            lastCoulombTickDate = snapshot.date
            coulombGain = (splitState == .split) ? 2.0 : 1.0
            coulombGaugeCalibrated = false
        }

        if percentJustChanged, let p = snapshot.percent {
            let step = coulombAnchorPercent.map { p - $0 }
            if step == 5 && p % 5 == 0 {
                coulombIsFivePercentStepped = true
            } else if step == 1 {
                coulombIsFivePercentStepped = false
            }
            // iOS powerd rounds Current Capacity to the nearest 5% (e.g. 47.5% -> 50%).
            // Anchoring an upward 5% step at `p - 2.5` removes the systematic +2.5% offset
            // so `EstPercent` matches the 1%-resolution status bar.
            let realAnchor: Double = (coulombIsFivePercentStepped && (step ?? 0) > 0 && p % 5 == 0 && p < 100)
                ? (Double(p) - 2.5)
                : Double(p)
            coulombAnchorPercent = p
            coulombAnchorRealPercent = realAnchor
            coulombPercent = realAnchor
            let transitions = Array(percentLog.dropFirst())
            let transitionCutoff = lastSplitTransitionDate ?? .distantPast
            let postTransition = transitions.filter { $0.date >= transitionCutoff }
            if postTransition.count >= 2 {
                let window = Array(postTransition.suffix(3))
                if let first = window.first, let last = window.last {
                    let span = last.date.timeIntervalSince(first.date)
                    let rise = last.percent - first.percent
                    let sensorWh = last.cellWattHours - first.cellWattHours
                    if span >= 20, rise >= 2, sensorWh > 0.01,
                       (last.cellSeconds - first.cellSeconds) >= span * 0.8 {
                        let gaugeWh = Double(rise) / 100.0 * effectiveBatteryWattHours
                        let rawGain = gaugeWh / sensorWh
                        let bounds: ClosedRange<Double> = {
                            switch splitState {
                            case .single: return 0.75...1.30
                            case .split: return 1.50...2.35
                            case .unknown: return 0.75...2.35
                            }
                        }()
                        let clampedGain = min(max(rawGain, bounds.lowerBound), bounds.upperBound)
                        coulombGain = coulombGaugeCalibrated ? (coulombGain * 0.4 + clampedGain * 0.6) : clampedGain
                        coulombGaugeCalibrated = true
                    }
                }
            }
        }

        let cadence = max(estimationUpdateInterval, 1)
        let shouldPublish = (tick % cadence == 0) || percentJustChanged || levelRateBatteryWatts == nil

        if let rawCell = snapshot.batteryWatts, rawCell > 0 {
            if splitState == .single && coulombGain > 1.35 {
                coulombGain = coulombGaugeCalibrated
                    ? min(max(coulombGain / 2.0, 0.85), 1.15)
                    : 1.0
            }

            guard coulombGaugeCalibrated else {
                // Plan B: wait until real battery-level transitions calibrate k
                // rather than publishing an uncalibrated sensor-cloned curve.
                lastCoulombTickDate = snapshot.date
                estimatedBatteryPercent = nil
                levelRateCalibrationGain = nil
                levelRateIsGaugeAnchored = false
                levelRateBatteryWatts = nil
                levelRateInputWatts = nil
                return
            }

            let efficiency = smoothedChargeEfficiency ?? 0.88
            var liveCellW: Double
            var liveInW: Double
            if let rawIn = snapshot.inputWatts, rawIn > 2.0 {
                let liveOverhead = max(rawIn - rawCell, 0)
                let idleOverhead = rawIn * (1.0 - efficiency)
                let burstSys = max(liveOverhead - idleOverhead, 0)
                if coulombGain > 1.25 {
                    let isCurrentPinned: Bool = {
                        guard let current = snapshot.usbInputCurrent,
                              let contract = snapshot.adapterCurrentMilliamps, contract > 0 else { return true }
                        return current >= Double(contract) / 1000.0 * 0.48
                    }()
                    // When current is pinned (CC plateau), Q0's drop is purely a CPU/GPU burst
                    // so Q1 keeps charging steadily (~rawCell + burstSys). During un-pinned taper,
                    // a CPU burst pushes Q0 up while Q1 follows rawCell instead of doubling the spike.
                    let q1BaseCell = isCurrentPinned ? (rawCell + burstSys) : rawCell
                    let q1CellW = (coulombGain - 1.0) * q1BaseCell
                    liveCellW = rawCell + q1CellW
                    let q1Eff = min(max(efficiency + 0.05, 0.88), 0.94)
                    liveInW = rawIn + q1CellW / q1Eff
                } else {
                    // Single-path: total input equals calibrated cell power plus live overhead.
                    liveCellW = rawCell * coulombGain
                    liveInW = liveCellW + liveOverhead
                }
            } else {
                liveCellW = rawCell * coulombGain
                liveInW = liveCellW / efficiency
            }

            if let ceiling = snapshot.adapterCeilingWatts ?? snapshot.adapterRatedWatts, ceiling > 0 {
                liveCellW = min(liveCellW, ceiling * 1.02)
                liveInW = min(liveInW, ceiling * 1.05)
            }

            if let prevDate = lastCoulombTickDate {
                let dt = snapshot.date.timeIntervalSince(prevDate)
                if dt > 0, dt <= 10, effectiveBatteryWattHours > 0 {
                    let deltaPct = (liveCellW * dt / 3600.0) / effectiveBatteryWattHours * 100.0
                    let anchor = coulombAnchorRealPercent ?? Double(coulombAnchorPercent ?? snapshot.percent ?? 0)
                    let nextPct = (coulombPercent ?? anchor) + deltaPct
                    coulombPercent = min(max(nextPct, max(anchor - 0.5, 0.0)), min(anchor + 4.95, 100.0))
                }
            }
            lastCoulombTickDate = snapshot.date
            estimatedBatteryPercent = coulombPercent
            levelRateCalibrationGain = coulombGain
            levelRateIsGaugeAnchored = true

            if shouldPublish {
                let isRailSwitchingTransient = (snapshot.inputWatts ?? 0) >= 10.0
                    && rawCell < (snapshot.inputWatts ?? 0) * 0.30
                if !isRailSwitchingTransient || levelRateInputWatts == nil {
                    levelRateBatteryWatts = liveCellW
                    levelRateInputWatts = liveInW
                }
            }
            return
        }

        // Sensorless fallback (e.g., when batteryWatts is unavailable): cut cold-start
        // in half by emitting a provisional estimate on the 1st transition (`percentLog.count == 2`),
        // then upgrading to exact boundary-to-boundary rate at `transitions.count >= 2`.
        if shouldPublish {
            let transitions = Array(percentLog.dropFirst())
            var resolvedCellWatts: Double?
            var isAnchored = false

            if transitions.count >= 2 {
                let window = Array(transitions.suffix(3))
                if let wFirst = window.first, let wLast = window.last {
                    let wHours = wLast.date.timeIntervalSince(wFirst.date) / 3600
                    let wRise = wLast.percent - wFirst.percent
                    if wHours > 0, wRise > 0 {
                        let anchorCellWatts = Double(wRise) / 100.0 * effectiveBatteryWattHours / wHours
                        let stepPercent = max(wLast.percent - window[window.count - 2].percent, 1)
                        let elapsedSinceLast = snapshot.date.timeIntervalSince(wLast.date)
                        if elapsedSinceLast > 15 {
                            let maxPossibleWatts = Double(stepPercent) / 100.0 * effectiveBatteryWattHours / (elapsedSinceLast / 3600.0)
                            resolvedCellWatts = min(anchorCellWatts, maxPossibleWatts)
                        } else {
                            resolvedCellWatts = anchorCellWatts
                        }
                        isAnchored = true
                    }
                }
            } else if percentLog.count == 2 {
                let first = percentLog[0]
                let last = percentLog[1]
                let rise = last.percent - first.percent
                let hours = last.date.timeIntervalSince(first.date) / 3600
                if rise > 0, hours > 0 {
                    let expectedRise = rise >= 5 ? Double(rise) * 0.6 : Double(rise)
                    let provisionalCellWatts = expectedRise / 100.0 * effectiveBatteryWattHours / hours
                    let elapsedSinceLast = snapshot.date.timeIntervalSince(last.date)
                    if elapsedSinceLast > 15 {
                        let maxPossibleWatts = Double(rise) / 100.0 * effectiveBatteryWattHours / (elapsedSinceLast / 3600.0)
                        resolvedCellWatts = min(provisionalCellWatts, maxPossibleWatts)
                    } else {
                        resolvedCellWatts = provisionalCellWatts
                    }
                    isAnchored = false
                }
            }

            if let cellW = resolvedCellWatts {
                let efficiency = smoothedChargeEfficiency ?? 0.88
                levelRateBatteryWatts = cellW
                levelRateInputWatts = cellW / efficiency
                levelRateIsGaugeAnchored = isAnchored
            } else {
                levelRateBatteryWatts = nil
                levelRateInputWatts = nil
                levelRateIsGaugeAnchored = false
            }
        }

        if let prevDate = lastCoulombTickDate, let cellW = levelRateBatteryWatts {
            let dt = snapshot.date.timeIntervalSince(prevDate)
            if dt > 0, dt <= 10, effectiveBatteryWattHours > 0 {
                let deltaPct = (cellW * dt / 3600.0) / effectiveBatteryWattHours * 100.0
                let anchor = coulombAnchorRealPercent ?? Double(coulombAnchorPercent ?? snapshot.percent ?? 0)
                let nextPct = (coulombPercent ?? anchor) + deltaPct
                coulombPercent = min(max(nextPct, max(anchor - 0.5, 0.0)), min(anchor + 4.95, 100.0))
            }
        }
        lastCoulombTickDate = snapshot.date
        estimatedBatteryPercent = coulombPercent
        levelRateCalibrationGain = nil
    }

    /// Adds this tick's cell-sensor watts to the running integral, trapezoid by
    /// trapezoid. Only intervals that were watched continuously and read at both
    /// ends count; `cellSeconds` records how much that was, so a stretch the sensors
    /// were missing from is visible as missing rather than read as zero.
    private func integrateCellEnergy(_ snapshot: PowerSnapshot) {
        guard snapshot.isCharging, let watts = snapshot.batteryWatts else {
            lastCellSample = nil
            return
        }
        if let previous = lastCellSample {
            let step = snapshot.date.timeIntervalSince(previous.date)
            if step > 0, step <= Self.rateContinuityInterval {
                cellWattHours += (previous.watts + watts) / 2 * step / 3600
                cellSeconds += step
            }
        }
        lastCellSample = (snapshot.date, watts)
    }

    /// Sets the level against the cell sensors over the stretch the %-rate estimate
    /// was just taken from. Leaves the last result up when this stretch cannot say
    /// anything — too short, too little rise, or too much of it unwatched.
    private func updateLevelRateCheck(levelWatts: Double,
                                      from first: (date: Date, percent: Int, cellWattHours: Double, cellSeconds: TimeInterval),
                                      to last: (date: Date, percent: Int, cellWattHours: Double, cellSeconds: TimeInterval),
                                      charging: Bool) {
        guard charging else {
            levelRateCheck = nil
            return
        }
        if let transition = lastSplitTransitionDate, first.date < transition {
            return
        }
        let span = last.date.timeIntervalSince(first.date)
        let rise = last.percent - first.percent
        let watched = last.cellSeconds - first.cellSeconds
        let energy = last.cellWattHours - first.cellWattHours
        guard rise >= LevelRateCheck.minimumRise, span >= LevelRateCheck.minimumSpan,
              watched >= span * 0.9, energy > 0 else { return }
        let cellWatts = energy / (watched / 3600)
        guard cellWatts >= LevelRateCheck.minimumCellWatts, levelWatts > 0 else { return }
        levelRateCheck = LevelRateCheck(levelWatts: levelWatts,
                                        cellWatts: cellWatts,
                                        packWattHours: effectiveBatteryWattHours,
                                        percentRise: rise,
                                        span: span)
    }

    // MARK: Headline

    /// Resolved input power from the Dual-path + SoC model: doubled estimate during
    /// split-path charging, or live 1× port power when confirmed single-path.
    var resolvedDualPathInputWatts: Double? {
        if let est = dualPathEstimate { return est.inputWatts }
        if resolvedSplitState == .single { return snapshot.inputWatts }
        return nil
    }

    /// Resolved cell power matching `resolvedDualPathInputWatts`.
    var resolvedDualPathBatteryWatts: Double? {
        if let est = dualPathEstimate { return est.batteryWatts }
        if resolvedSplitState == .single { return snapshot.batteryWatts }
        return nil
    }

    /// Input power matching the user's selected `powerDisplayMode`, falling back to
    /// raw readings when an estimator is inactive or unavailable.
    var displayedInputWatts: Double? {
        switch powerDisplayMode {
        case .raw:
            return snapshot.inputWatts
        case .dualPath:
            return dualPathEstimate?.inputWatts ?? snapshot.inputWatts
        case .levelRate:
            return snapshot.isCharging ? (levelRateInputWatts ?? snapshot.inputWatts) : snapshot.inputWatts
        }
    }

    /// Cell power matching the user's selected `powerDisplayMode`.
    var displayedBatteryWatts: Double? {
        switch powerDisplayMode {
        case .raw:
            return snapshot.batteryWatts
        case .dualPath:
            return dualPathEstimate?.batteryWatts ?? snapshot.batteryWatts
        case .levelRate:
            return snapshot.isCharging ? (levelRateBatteryWatts ?? snapshot.batteryWatts) : snapshot.batteryWatts
        }
    }

    /// True when the primary headline readout is displaying a derived estimate rather
    /// than a raw uncompensated sensor reading.
    var isShowingEstimatedPower: Bool {
        guard snapshot.externalConnected else { return false }
        switch powerDisplayMode {
        case .raw:
            return false
        case .dualPath:
            return dualPathEstimate != nil
        case .levelRate:
            return snapshot.isCharging && levelRateInputWatts != nil
        }
    }

    /// Adapter utilisation based on the displayed input power, 0…1.
    var displayedAdapterUtilisation: Double? {
        guard let input = displayedInputWatts, let rated = snapshot.adapterRatedWatts, rated > 0 else { return nil }
        return min(input / rated, 1)
    }

    /// The number on the dial and the caption under it.
    ///
    /// This lives here rather than in `PowerSnapshot` because the last fallback —
    /// the %-rate estimate — is the monitor's, not the snapshot's: it is derived
    /// from how the percentage moved across several snapshots. `PowerSnapshot` used
    /// to carry a `primaryWatts` that answered a simpler version of the same
    /// question, which nothing called, while `DashboardView` open-coded this. One
    /// answer, in the layer that can actually give it.
    var headline: (watts: Double, caption: LocalizedStringResource)? {
        if snapshot.externalConnected {
            if powerDisplayMode == .dualPath, let est = dualPathEstimate {
                return (est.inputWatts, "at phone port (dual-path est.)")
            }
            if powerDisplayMode == .levelRate, snapshot.isCharging, let estIn = levelRateInputWatts {
                return (estIn, "estimated input (%-rate)")
            }
            if let watts = snapshot.inputWatts {
                // Written out rather than as a ternary in the tuple. `LocalizedStringResource`
                // literals want to be at their own return site so both transport labels
                // reach the catalog.
                if snapshot.isWirelessInput { return (watts, "at charging coil") }
                return (watts, "at phone port")
            }
            // Wireless charging has no input-current sensor — the PMU exposes the
            // coil voltage and nothing to multiply it by — so rather than reading
            // "no reading" while the phone is visibly charging, the dial drops to
            // the battery side and says so. A measured zero is still a reading: a
            // phone sitting at 100 % on a charger is genuinely taking nothing.
            if let watts = snapshot.batteryWatts { return (max(watts, 0), "into battery") }
            return nil
        }
        if let watts = snapshot.batteryWatts, watts != 0 { return (abs(watts), "drawn from battery") }
        if let watts = rateEstimateWatts { return (abs(watts), "from battery (%-rate estimate)") }
        return nil
    }

    // MARK: Diagnostics

    private func collectDiagnostics() {
        var lines: [String] = []
        lines.append("IOKit: \(probeService.batteryAvailable ? "loaded" : "unavailable")")
        lines.append("HID sensors: \(probeService.hidAvailable ? "\(sensorServiceCount) services" : "unavailable")")
        lines.append("BatteryCenter: \(batteryCenter.status) via \(batteryCenter.controllerOrigin)")
        lines.append("Device: \(deviceModelIdentifier)")
        #if targetEnvironment(simulator)
        lines.append("Simulator: IOKit reads the Mac's battery, HID sensors are absent.")
        #endif
        if let storeWarning { lines.append(storeWarning) }
        diagnostics = lines
    }

    /// Why the accessory list is empty, in the app's voice, for the Devices screen.
    var batteryCenterStatus: LocalizedStringResource? { batteryCenter.status.userMessage }

    /// The same thing with the failing step named, for Raw data.
    var batteryCenterDiagnostic: LocalizedStringResource? { batteryCenter.status.diagnostic }

    /// Every HID service in the system, for the debug view.
    func hidInventory() async -> [HIDSensors.ServiceInfo] {
        await probeService.fullInventory()
    }

    /// What the accessory-manager registry family will admit to, for the debug view.
    /// Built on demand rather than held: it is a one-shot scan behind a button, and
    /// nothing outside Raw data reads it. See `AccessoryProbe` for what it asks and why.
    func accessoryProbe() -> AccessoryProbe.Report? {
        AccessoryProbe()?.run()
    }
}
