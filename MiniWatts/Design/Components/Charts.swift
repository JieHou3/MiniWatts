import Charts
import SwiftUI

/// One plotted reading, and the unbroken run of readings it belongs to.
///
/// A rail with no reading for a sample is left out of the chart rather than drawn
/// at zero. A single line through what is left would run straight across each
/// hole as though it had been measured, so every run is a series of its own: the
/// line stops at a missing reading and starts again at the next one.
private nonisolated struct RunPoint<X: Plottable & Hashable>: Identifiable {
    let x: X
    let value: Double
    let run: Int
    /// The only reading in its run. A line needs two points, so it is drawn as a dot.
    var isAlone = false
    var id: X { x }
}

private nonisolated func runPoints<Sample, X: Plottable & Hashable>(_ samples: [Sample],
                                                                     x: (Sample) -> X,
                                                                     value: (Sample) -> Double?) -> [RunPoint<X>] {
    var points: [RunPoint<X>] = []
    var run = 0
    var runStart = 0
    func close() {
        if points.count - runStart == 1 { points[runStart].isAlone = true }
        runStart = points.count
    }
    for sample in samples {
        guard let reading = value(sample), reading.isFinite else {
            if points.count > runStart {
                close()
                run += 1
            }
            continue
        }
        points.append(RunPoint(x: x(sample), value: reading, run: run))
    }
    close()
    return points
}

/// The runs of one rail as broken lines. `name` is the series the legend and
/// VoiceOver would give; later runs carry their number so they stay apart.
@ChartContentBuilder
private func runLines<X: Plottable & Hashable>(_ points: [RunPoint<X>],
                                               axis: String,
                                               name: String,
                                               color: Color,
                                               style: StrokeStyle) -> some ChartContent {
    ForEach(points) { point in
        if point.isAlone {
            PointMark(x: .value(axis, point.x),
                      y: .value("Watts", point.value))
                .symbolSize(style.lineWidth * style.lineWidth * 4)
                .foregroundStyle(color)
        } else {
            LineMark(x: .value(axis, point.x),
                     y: .value("Watts", point.value),
                     series: .value("Series", point.run == 0 ? name : "\(name) \(point.run + 1)"))
                .foregroundStyle(color)
                .lineStyle(style)
                .interpolationMethod(.monotone)
        }
    }
}

/// The adapter's runs as filled areas under the line.
@ChartContentBuilder
private func runAreas<X: Plottable & Hashable>(_ points: [RunPoint<X>],
                                               axis: String,
                                               topOpacity: Double) -> some ChartContent {
    ForEach(points) { point in
        // Unstacked: these are stretches of one quantity, not parts of a whole.
        AreaMark(x: .value(axis, point.x),
                 y: .value("Watts", point.value),
                 series: .value("Run", point.run),
                 stacking: .unstacked)
            .foregroundStyle(LinearGradient(colors: [Color.mwAccent.opacity(topOpacity), Color.mwAccent.opacity(0.02)],
                                            startPoint: .top,
                                            endPoint: .bottom))
            .interpolationMethod(.monotone)
    }
}

/// Rolling three-minute view of adapter power against battery power. The area is
/// what comes in; the line is what reaches the cell.
struct LivePowerChart: View {
    let samples: [LiveSample]
    var useDualPath: Bool = false
    var height: CGFloat = 130

    private var inputPoints: [RunPoint<Date>] {
        runPoints(samples, x: \.date) { useDualPath ? ($0.dualPathInputWatts ?? $0.inputWatts) : $0.inputWatts }
    }
    private var batteryPoints: [RunPoint<Date>] {
        runPoints(samples, x: \.date) { useDualPath ? ($0.dualPathBatteryWatts ?? $0.batteryWatts) : $0.batteryWatts }
    }

    private var ceiling: Double {
        let peak = (inputPoints.map(\.value) + batteryPoints.map(\.value))
            .filter(\.isFinite).max() ?? 0
        return max(peak * 1.25, 5)
    }

    var body: some View {
        let input = inputPoints
        return Chart {
            runAreas(input, axis: "Time", topOpacity: 0.45)
            runLines(input, axis: "Time",
                     name: String(localized: "From charger"),
                     color: .mwAccent,
                     style: StrokeStyle(lineWidth: 2, lineJoin: .round))
            runLines(batteryPoints, axis: "Time",
                     name: String(localized: "Into battery"),
                     color: .mwBattery,
                     style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
        }
        .chartYScale(domain: 0...ceiling)
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine().foregroundStyle(Color.mwGrid)
                AxisValueLabel {
                    if let watts = value.as(Double.self) {
                        Text(verbatim: "\(Int(watts))W").mwMono(size: 9).foregroundStyle(Color.mwMuted)
                    }
                }
            }
        }
        .chartLegend(.hidden)
        .frame(height: height)
        .padding(.vertical, 6)
        .clipped()
    }
}

/// Rolling three-minute comparison of raw port power vs dual-path + SoC load
/// and battery-level rate estimation.
struct LiveEstimatedPowerChart: View {
    let samples: [LiveSample]
    var height: CGFloat = 130

    private var rawPoints: [RunPoint<Date>] { runPoints(samples, x: \.date, value: \.inputWatts) }
    private var dualPoints: [RunPoint<Date>] { runPoints(samples, x: \.date, value: \.dualPathInputWatts) }
    private var levelPoints: [RunPoint<Date>] { runPoints(samples, x: \.date, value: \.levelRateInputWatts) }

    private var ceiling: Double {
        let peak = (samples.compactMap(\.inputWatts)
            + samples.compactMap(\.dualPathInputWatts)
            + samples.compactMap(\.levelRateInputWatts))
            .filter(\.isFinite).max() ?? 0
        return max(peak * 1.2, 10)
    }

    var body: some View {
        Chart {
            runLines(rawPoints, axis: "Time",
                     name: String(localized: "Raw sensors"),
                     color: .mwMuted,
                     style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
            runLines(dualPoints, axis: "Time",
                     name: String(localized: "Dual-path + SoC"),
                     color: .mwAccent,
                     style: StrokeStyle(lineWidth: 2, lineJoin: .round))
            runLines(levelPoints, axis: "Time",
                     name: String(localized: "%-rate est."),
                     color: .mwBattery,
                     style: StrokeStyle(lineWidth: 1.8, lineJoin: .round))
        }
        .chartYScale(domain: 0...ceiling)
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine().foregroundStyle(Color.mwGrid)
                AxisValueLabel {
                    if let watts = value.as(Double.self) {
                        Text(verbatim: "\(Int(watts))W").mwMono(size: 9).foregroundStyle(Color.mwMuted)
                    }
                }
            }
        }
        .chartLegend(.hidden)
        .frame(height: height)
        .padding(.vertical, 6)
        .clipped()
    }
}

/// Session-long comparison of raw input power, dual-path + SoC estimate, and
/// battery-level rate estimate, with an optional cell temperature overlay on
/// its own leading Y-axis and interactive touch scrubbing.
struct EstimatedPowerChart: View {
    let samples: [ChargeSample]
    var unit: TemperatureDisplayUnit = .celsius
    var showCellTemperature: Bool = true
    var height: CGFloat = 155
    @State private var selectedOffset: TimeInterval?

    /// Leave headroom at the top of the plot so leading temperature labels
    /// sit comfortably inside the frame rather than clipping at the top edge.
    private static let overlayCeilingRatio = 0.88

    private var rawPoints: [RunPoint<TimeInterval>] { runPoints(samples, x: \.offset, value: \.inputWatts) }
    private var dualPoints: [RunPoint<TimeInterval>] { runPoints(samples, x: \.offset, value: \.dualPathInputWatts) }
    private var levelPoints: [RunPoint<TimeInterval>] { runPoints(samples, x: \.offset, value: \.levelRateInputWatts) }

    private var ceiling: Double {
        let peak = (samples.compactMap(\.inputWatts)
            + samples.compactMap(\.dualPathInputWatts)
            + samples.compactMap(\.levelRateInputWatts))
            .filter(\.isFinite).max() ?? 0
        return max(peak * 1.2, 10)
    }

    private var hasCellTemperature: Bool {
        samples.contains { ($0.batteryTemperature ?? .nan).isFinite }
    }

    private var temperatureRange: ClosedRange<Double> {
        let values = samples.compactMap(\.batteryTemperature)
            .filter(\.isFinite)
            .map(unit.value(fromCelsius:))
        guard let rawMin = values.min(), let rawMax = values.max() else {
            return unit.value(fromCelsius: 26)...unit.value(fromCelsius: 44)
        }
        let span = rawMax - rawMin
        let minSpan = unit == .celsius ? 4.0 : 8.0
        let pad = max(span * 0.12, unit == .celsius ? 0.8 : 1.5)
        var low = rawMin - pad
        var high = rawMax + pad
        if high - low < minSpan {
            let mid = (rawMin + rawMax) * 0.5
            low = mid - minSpan * 0.5
            high = mid + minSpan * 0.5
        }
        let roundedLow = floor(low / 2.0) * 2.0
        var roundedHigh = ceil(high / 2.0) * 2.0
        if roundedHigh <= roundedLow {
            roundedHigh = roundedLow + 4.0
        }
        return roundedLow...roundedHigh
    }

    private var temperaturePoints: [RunPoint<TimeInterval>] {
        let overlayTop = ceiling * Self.overlayCeilingRatio
        let range = temperatureRange
        let span = max(range.upperBound - range.lowerBound, 1)
        return runPoints(samples, x: \.offset) { sample in
            guard let celsius = sample.batteryTemperature, celsius.isFinite else { return nil }
            let display = unit.value(fromCelsius: celsius)
            return min(max((display - range.lowerBound) / span, 0), 1) * overlayTop
        }
    }

    private var selectedSample: ChargeSample? {
        guard let target = selectedOffset else { return nil }
        return samples.min { abs($0.offset - target) < abs($1.offset - target) }
    }

    var body: some View {
        let selected = selectedSample
        let powerTop = ceiling
        let displaysTemp = showCellTemperature && hasCellTemperature
        let tempRange = temperatureRange

        return VStack(alignment: .leading, spacing: 6) {
            if let selected {
                FlowRow(spacing: 10) {
                    Text(verbatim: Formatting.duration(selected.offset))
                        .mwMono(size: 11, weight: .semibold)
                        .foregroundStyle(.primary)
                    if let raw = selected.inputWatts {
                        Text(verbatim: "\(Formatting.watts(raw)) W")
                            .mwMono(size: 11, weight: .semibold)
                            .foregroundStyle(Color.mwMuted)
                    }
                    if let dual = selected.dualPathInputWatts {
                        Text(verbatim: "\(Formatting.watts(dual)) W")
                            .mwMono(size: 11, weight: .semibold)
                            .foregroundStyle(Color.mwAccent)
                    }
                    if let level = selected.levelRateInputWatts {
                        Text(verbatim: "\(Formatting.watts(level)) W")
                            .mwMono(size: 11, weight: .semibold)
                            .foregroundStyle(Color.mwBattery)
                    }
                    if displaysTemp, let temp = selected.batteryTemperature, temp.isFinite {
                        Text(verbatim: unit.reading(temp))
                            .mwMono(size: 11, weight: .semibold)
                            .foregroundStyle(Color.mwLoss)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.mwMuted.opacity(0.10))
                )
            }

            Chart {
                runLines(rawPoints, axis: "Elapsed",
                         name: "Raw sensors",
                         color: .mwMuted,
                         style: StrokeStyle(lineWidth: 1.5, dash: [4, 3]))
                runLines(dualPoints, axis: "Elapsed",
                         name: "Dual-path + SoC",
                         color: .mwAccent,
                         style: StrokeStyle(lineWidth: 2, lineJoin: .round))
                runLines(levelPoints, axis: "Elapsed",
                         name: "%-rate est.",
                         color: .mwBattery,
                         style: StrokeStyle(lineWidth: 1.8, lineJoin: .round))
                if displaysTemp {
                    runLines(temperaturePoints, axis: "Elapsed",
                             name: String(localized: "Cell temp"),
                             color: .mwLoss,
                             style: StrokeStyle(lineWidth: 1.6, lineJoin: .round))
                }
                if let selected {
                    RuleMark(x: .value("Elapsed", selected.offset))
                        .foregroundStyle(Color.mwMuted.opacity(0.65))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 2]))
                }
            }
            .chartYScale(domain: 0...powerTop)
            .chartXSelection(value: $selectedOffset)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { value in
                    AxisGridLine().foregroundStyle(Color.mwGrid)
                    AxisValueLabel {
                        if let seconds = value.as(Double.self) {
                            Text(Formatting.duration(seconds)).mwMono(size: 9).foregroundStyle(Color.mwMuted)
                        }
                    }
                }
            }
            .chartYAxis {
                if displaysTemp {
                    let overlayTop = powerTop * Self.overlayCeilingRatio
                    let span = max(tempRange.upperBound - tempRange.lowerBound, 1)
                    AxisMarks(position: .leading, values: [0.0, overlayTop * 0.5, overlayTop]) { value in
                        AxisValueLabel {
                            if let mapped = value.as(Double.self) {
                                let degrees = Int((tempRange.lowerBound + (mapped / overlayTop) * span).rounded())
                                Text(verbatim: "\(degrees)\(unit.symbol)")
                                    .mwMono(size: 9)
                                    .foregroundStyle(Color.mwLoss)
                            }
                        }
                    }
                }
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                    AxisGridLine().foregroundStyle(Color.mwGrid)
                    AxisValueLabel {
                        if let watts = value.as(Double.self) {
                            Text(verbatim: "\(Int(watts))W").mwMono(size: 9).foregroundStyle(Color.mwMuted)
                        }
                    }
                }
            }
            .chartLegend(.hidden)
            .frame(height: height)
            .padding(.top, 4)
            .clipped()
        }
    }
}

/// Power, input voltage, and battery level over a session, plotted against elapsed
/// time so AVS voltage shifts and charge-rate drops line up at every second.
struct SessionPowerChart: View {
    let samples: [ChargeSample]
    var height: CGFloat = 150
    var useDualPath: Bool = true
    var showVoltage: Bool = true
    var showBatteryLevel: Bool = true
    @State private var selectedOffset: TimeInterval?

    private var inputPoints: [RunPoint<TimeInterval>] {
        runPoints(samples, x: \.offset) { useDualPath ? $0.effectiveInputWatts : $0.inputWatts }
    }
    private var batteryPoints: [RunPoint<TimeInterval>] {
        runPoints(samples, x: \.offset) { useDualPath ? $0.effectiveBatteryWatts : $0.batteryWatts }
    }

    private var ceiling: Double {
        let peak = (inputPoints.map(\.value) + batteryPoints.map(\.value))
            .filter(\.isFinite).max() ?? 0
        return max(peak * 1.2, 5)
    }

    private var hasVoltage: Bool {
        samples.contains { ($0.inputVoltage ?? .nan).isFinite }
    }

    private var voltageCeiling: Double {
        let peak = samples.compactMap(\.inputVoltage).filter(\.isFinite).max() ?? 20
        return max(ceil(peak / 5) * 5, 20)
    }

    /// Leave headroom at the top of the plot so leading `20V` / `100%` labels
    /// sit comfortably inside the frame rather than clipping at the top edge.
    private static let overlayCeilingRatio = 0.88

    private var voltagePoints: [RunPoint<TimeInterval>] {
        let overlayTop = ceiling * Self.overlayCeilingRatio
        let voltTop = voltageCeiling
        return runPoints(samples, x: \.offset) { sample in
            guard let voltage = sample.inputVoltage, voltage.isFinite else { return nil }
            return min(max(voltage / voltTop, 0), 1) * overlayTop
        }
    }

    private var percentPoints: [RunPoint<TimeInterval>] {
        let overlayTop = ceiling * Self.overlayCeilingRatio
        return runPoints(samples, x: \.offset) { sample in
            min(max(Double(sample.percent) / 100, 0), 1) * overlayTop
        }
    }

    private var selectedSample: ChargeSample? {
        guard let target = selectedOffset else { return nil }
        return samples.min { abs($0.offset - target) < abs($1.offset - target) }
    }

    var body: some View {
        let input = inputPoints
        let powerTop = ceiling
        let voltTop = voltageCeiling
        let displaysVoltage = showVoltage && hasVoltage
        let displaysBatteryLevel = showBatteryLevel
        let selected = selectedSample

        return VStack(alignment: .leading, spacing: 6) {
            if let selected {
                FlowRow(spacing: 10) {
                    Text(verbatim: Formatting.duration(selected.offset))
                        .mwMono(size: 11, weight: .semibold)
                        .foregroundStyle(.primary)
                    if let inputWatts = (useDualPath ? selected.effectiveInputWatts : selected.inputWatts) {
                        Text(verbatim: "\(Formatting.watts(inputWatts)) W")
                            .mwMono(size: 11, weight: .semibold)
                            .foregroundStyle(Color.mwAccent)
                    }
                    if let batteryWatts = (useDualPath ? selected.effectiveBatteryWatts : selected.batteryWatts) {
                        Text(verbatim: "\(Formatting.watts(max(batteryWatts, 0))) W")
                            .mwMono(size: 11, weight: .semibold)
                            .foregroundStyle(Color.mwBattery)
                    }
                    if displaysVoltage, let voltage = selected.inputVoltage {
                        Text(verbatim: String(format: "%.2f V", voltage))
                            .mwMono(size: 11, weight: .semibold)
                            .foregroundStyle(Color.mwLoss)
                    }
                    if displaysBatteryLevel {
                        Text(verbatim: "\(selected.percent)%")
                            .mwMono(size: 11, weight: .semibold)
                            .foregroundStyle(Color.mwWireless)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.mwMuted.opacity(0.10))
                )
            }

            Chart {
                runAreas(input, axis: "Elapsed", topOpacity: 0.4)
                runLines(input, axis: "Elapsed",
                         name: "From charger",
                         color: .mwAccent,
                         style: StrokeStyle(lineWidth: 1.8))
                runLines(batteryPoints, axis: "Elapsed",
                         name: "Into battery",
                         color: .mwBattery,
                         style: StrokeStyle(lineWidth: 1.4, dash: [4, 3]))
                if displaysVoltage {
                    runLines(voltagePoints, axis: "Elapsed",
                             name: "Voltage",
                             color: .mwLoss,
                             style: StrokeStyle(lineWidth: 1.5))
                }
                if displaysBatteryLevel {
                    runLines(percentPoints, axis: "Elapsed",
                             name: "Charge %",
                             color: .mwWireless,
                             style: StrokeStyle(lineWidth: 1.4, dash: [2, 2]))
                }
                // Shade the stretches where iOS was thermally throttling, which is
                // where the curve usually falls off a cliff.
                ForEach(samples.filter(\.throttled)) { sample in
                    RectangleMark(x: .value("Elapsed", sample.offset),
                                  yStart: .value("Watts", 0),
                                  yEnd: .value("Watts", powerTop),
                                  width: .fixed(2))
                        .foregroundStyle(Color.mwDanger.opacity(0.12))
                }
                if let selected {
                    RuleMark(x: .value("Elapsed", selected.offset))
                        .foregroundStyle(Color.mwMuted.opacity(0.65))
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 2]))
                }
            }
            .chartYScale(domain: 0...powerTop)
            .chartXSelection(value: $selectedOffset)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { value in
                    AxisGridLine().foregroundStyle(Color.mwGrid)
                    AxisValueLabel {
                        if let seconds = value.as(Double.self) {
                            Text(Formatting.duration(seconds)).mwMono(size: 9).foregroundStyle(Color.mwMuted)
                        }
                    }
                }
            }
            .chartYAxis {
                if displaysVoltage || displaysBatteryLevel {
                    let overlayTop = powerTop * Self.overlayCeilingRatio
                    AxisMarks(position: .leading, values: [0.0, overlayTop * 0.5, overlayTop]) { value in
                        AxisValueLabel {
                            if let mapped = value.as(Double.self) {
                                if displaysVoltage {
                                    let volts = Int((mapped / overlayTop * voltTop).rounded())
                                    Text(verbatim: "\(volts)V").mwMono(size: 9).foregroundStyle(Color.mwLoss)
                                } else {
                                    let pct = Int((mapped / overlayTop * 100).rounded())
                                    Text(verbatim: "\(pct)%").mwMono(size: 9).foregroundStyle(Color.mwWireless)
                                }
                            }
                        }
                    }
                }
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                    AxisGridLine().foregroundStyle(Color.mwGrid)
                    AxisValueLabel {
                        if let watts = value.as(Double.self) {
                            Text(verbatim: "\(Int(watts))W").mwMono(size: 9).foregroundStyle(Color.mwMuted)
                        }
                    }
                }
            }
            .chartLegend(.hidden)
            .frame(height: height)
            .padding(.top, 4)
            .clipped()
        }
    }
}

/// Battery percentage and temperature over a session, as two panes on one shared
/// time axis.
///
/// They used to share a Y axis as well, which was wrong: the axis was labelled
/// 0–100 for the percentage, so a 38 °C cell was drawn at the "38 %" gridline, and
/// a whole charge's worth of temperature — thirty-something to forty-something —
/// was squeezed into a tenth of the plot and read as a flat line. Two panes cost a
/// little height and let the temperature have a scale it can actually move on.
struct SessionClimateChart: View {
    let samples: [ChargeSample]
    /// The samples are Celsius; the pane is drawn in this scale, so its axis can be
    /// labelled with plain numbers.
    var unit: TemperatureDisplayUnit = .celsius
    var height: CGFloat = 150

    private var xDomain: ClosedRange<Double> {
        let last = samples.last?.offset ?? 0
        return 0...max(last, 1)
    }

    private var temperatures: [ChargeSample] {
        samples.filter { $0.batteryTemperature != nil }
    }

    private var temperatureDomain: ClosedRange<Double> {
        let values = temperatures.compactMap(\.batteryTemperature).map(unit.value(fromCelsius:))
        guard let low = values.min(), let high = values.max() else {
            return unit.value(fromCelsius: 20)...unit.value(fromCelsius: 45)
        }
        let padding = max((high - low) * 0.2, 1)
        return (low - padding)...(high + padding)
    }

    var body: some View {
        VStack(spacing: 4) {
            Chart(samples) { sample in
                LineMark(x: .value("Elapsed", sample.offset),
                         y: .value("Percent", Double(sample.percent)))
                    .foregroundStyle(Color.mwWireless)
                    .lineStyle(StrokeStyle(lineWidth: 1.8))
                    .interpolationMethod(.monotone)
            }
            .chartYScale(domain: 0...112)
            .chartXScale(domain: xDomain)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                    AxisGridLine().foregroundStyle(Color.mwGrid)
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: [0, 50, 100]) { value in
                    AxisGridLine().foregroundStyle(Color.mwGrid)
                    AxisValueLabel {
                        if let number = value.as(Double.self) {
                            Text(verbatim: "\(Int(number))%").mwMono(size: 9).foregroundStyle(Color.mwMuted)
                        }
                    }
                }
            }
            .frame(height: height * 0.55)

            if temperatures.isEmpty {
                EmptyNote(text: "No cell temperature was recorded for this session.")
            } else {
                Chart(temperatures) { sample in
                    LineMark(x: .value("Elapsed", sample.offset),
                             y: .value("Temperature", unit.value(fromCelsius: sample.batteryTemperature ?? 0)))
                        .foregroundStyle(Color.mwLoss)
                        .lineStyle(StrokeStyle(lineWidth: 1.4))
                        .interpolationMethod(.monotone)
                }
                .chartYScale(domain: temperatureDomain)
                .chartXScale(domain: xDomain)
                .chartXAxis {
                    AxisMarks(values: .automatic(desiredCount: 4)) { value in
                        AxisGridLine().foregroundStyle(Color.mwGrid)
                        AxisValueLabel {
                            if let seconds = value.as(Double.self) {
                                Text(Formatting.duration(seconds)).mwMono(size: 9).foregroundStyle(Color.mwMuted)
                            }
                        }
                    }
                }
                .chartYAxis {
                    AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                        AxisGridLine().foregroundStyle(Color.mwGrid)
                        AxisValueLabel {
                            if let degrees = value.as(Double.self) {
                                Text(verbatim: String(format: "%.0f°", degrees)).mwMono(size: 9).foregroundStyle(Color.mwMuted)
                            }
                        }
                    }
                }
                .frame(height: height * 0.45)
            }
        }
        .chartLegend(.hidden)
        .clipped()
    }
}

/// Compact inline sparkline, used in the session list.
struct Sparkline: View {
    let values: [Double]
    var tint: Color = .mwAccent

    /// Points actually drawn. A session holds up to 1,500 samples and this is
    /// 26 points tall in a list row, so nearly all of them would land on the same
    /// pixel column. Peak-preserving: each bucket keeps its largest value, so
    /// thinning cannot hide a spike, which plain striding would.
    private static let resolution = 64

    private var thinned: [Double] {
        guard values.count > Self.resolution else { return values }
        let bucket = Double(values.count) / Double(Self.resolution)
        return (0..<Self.resolution).compactMap { index in
            let start = Int(Double(index) * bucket)
            let end = max(start + 1, Int(Double(index + 1) * bucket))
            return values[start..<min(end, values.count)].max()
        }
    }

    var body: some View {
        GeometryReader { geometry in
            let points = thinned
            let peak = max(points.max() ?? 1, 0.001)
            Path { path in
                guard points.count > 1 else { return }
                for (index, value) in points.enumerated() {
                    let x = geometry.size.width * CGFloat(index) / CGFloat(points.count - 1)
                    let y = geometry.size.height * (1 - CGFloat(value / peak))
                    if index == 0 { path.move(to: CGPoint(x: x, y: y)) }
                    else { path.addLine(to: CGPoint(x: x, y: y)) }
                }
            }
            .stroke(tint, style: StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
        }
    }
}

/// Rolling three-minute view of the hottest sensor in the phone.
struct LiveTemperatureChart: View {
    let samples: [LiveSample]
    /// Drawn in this scale; the samples themselves are Celsius.
    var unit: TemperatureDisplayUnit = .celsius
    var height: CGFloat = 110

    private var points: [LiveSample] {
        samples.filter { ($0.hottestTemperature ?? .nan).isFinite }
    }

    private var domain: ClosedRange<Double> {
        let values = points.compactMap(\.hottestTemperature).map(unit.value(fromCelsius:))
        guard let low = values.min(), let high = values.max(), low.isFinite, high.isFinite else {
            return unit.value(fromCelsius: 20)...unit.value(fromCelsius: 50)
        }
        let padding = max((high - low) * 0.3, 1.5)
        return (low - padding)...(high + padding)
    }

    var body: some View {
        Chart(points) { sample in
            AreaMark(x: .value("Time", sample.date),
                     y: .value("Temperature", unit.value(fromCelsius: sample.hottestTemperature ?? 0)))
                .foregroundStyle(LinearGradient(colors: [Color.mwLoss.opacity(0.35), Color.mwLoss.opacity(0.02)],
                                                startPoint: .top,
                                                endPoint: .bottom))
                .interpolationMethod(.monotone)
            LineMark(x: .value("Time", sample.date),
                     y: .value("Temperature", unit.value(fromCelsius: sample.hottestTemperature ?? 0)))
                .foregroundStyle(Color.mwLoss)
                .lineStyle(StrokeStyle(lineWidth: 2))
                .interpolationMethod(.monotone)
        }
        .chartYScale(domain: domain)
        .chartXAxis(.hidden)
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine().foregroundStyle(Color.mwGrid)
                AxisValueLabel {
                    if let degrees = value.as(Double.self) {
                        Text(verbatim: String(format: "%.0f°", degrees)).mwMono(size: 9).foregroundStyle(Color.mwMuted)
                    }
                }
            }
        }
        .frame(height: height)
        .padding(.vertical, 6)
        .clipped()
    }
}
