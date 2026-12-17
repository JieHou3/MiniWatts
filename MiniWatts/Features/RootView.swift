import SwiftUI
import UIKit

struct RootView: View {
    @Environment(PowerMonitor.self) private var monitor
    @Environment(FloatingMeterController.self) private var floatingMeter
    @Environment(\.scenePhase) private var scenePhase
    @State private var liveActivity = ChargeActivityController()
    @State private var widgets = WidgetPublisher()
    @State private var backgroundKeepAlive = BackgroundKeepAlive()

    var body: some View {
        TabView {
            TabPage { DashboardView() }
                .tabItem { Label("Power", systemImage: "bolt.fill") }
            TabPage { ThermalView() }
                .tabItem { Label("Thermal", systemImage: "thermometer.medium") }
            TabPage { AdapterView() }
                .tabItem { Label("Adapter", systemImage: "powerplug.fill") }
            TabPage { DevicesView() }
                .tabItem { Label("Devices", systemImage: "square.stack.3d.up.fill") }
            TabPage { SessionsView() }
                .tabItem { Label("History", systemImage: "chart.xyaxis.line") }
        }
        .tint(.mwAccent)
        .background { ScreenAwakeHolder() }
        // The layer Picture in Picture draws from has to be on screen for the system
        // to open a window from it, so it sits here, a few points across, for the
        // life of the app. Nothing is ever read off it here.
        .background(alignment: .topLeading) {
            FloatingMeterStage(controller: floatingMeter)
                .frame(width: 16, height: 9)
                .opacity(0.02)
                .allowsHitTesting(false)
        }
        .task {
            UIDevice.current.isBatteryMonitoringEnabled = true
            floatingMeter.shouldDeactivateAudioSession = { [backgroundKeepAlive] in
                !backgroundKeepAlive.isActive
            }
            // Every glance is fed from the tick rather than from `onChange`: SwiftUI
            // stops updating views once the app is off screen, and off screen is
            // exactly where the floating meter and background recorder earn their keep.
            monitor.onTick = { [liveActivity, widgets, floatingMeter, backgroundKeepAlive] snapshot in
                monitor.updateUIDeviceBatteryLevel(UIDevice.current.batteryLevel)
                backgroundKeepAlive.sync(enabled: monitor.keepRecordingInBackground,
                                         externalConnected: snapshot.externalConnected,
                                         floatingMeterRunning: floatingMeter.isRunning)
                let overrideWatts: Double? = monitor.isShowingEstimatedPower ? monitor.displayedInputWatts : nil
                let reading = ChargeReading(snapshot, overrideInputWatts: overrideWatts)
                floatingMeter.render(snapshot: snapshot,
                                     thermalState: monitor.thermal.state,
                                     temperatureUnit: monitor.temperatureUnit,
                                     overrideInputWatts: overrideWatts)
                liveActivity.sync(snapshot,
                                  selectedMetric: monitor.liveActivityMetric,
                                  temperatureUnit: monitor.temperatureUnit,
                                  enabled: monitor.showsLiveActivityWhileCharging,
                                  isForeground: UIApplication.shared.applicationState == .active,
                                  overrideInputWatts: overrideWatts)
                widgets.publish(reading, lastSession: monitor.sessions.first)
                // Stop the tick automatically once unplugged while running in the background.
                if UIApplication.shared.applicationState == .background
                    && !snapshot.externalConnected
                    && !floatingMeter.isRunning {
                    monitor.pause()
                }
            }
        }
        .onChange(of: monitor.keepRecordingInBackground) {
            backgroundKeepAlive.sync(enabled: monitor.keepRecordingInBackground,
                                     externalConnected: monitor.snapshot.externalConnected,
                                     floatingMeterRunning: floatingMeter.isRunning)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            case .active:
                backgroundKeepAlive.endShortGrace()
                monitor.start()
                backgroundKeepAlive.sync(enabled: monitor.keepRecordingInBackground,
                                         externalConnected: monitor.snapshot.externalConnected,
                                         floatingMeterRunning: floatingMeter.isRunning)
            case .background:
                backgroundKeepAlive.sync(enabled: monitor.keepRecordingInBackground,
                                         externalConnected: monitor.snapshot.externalConnected,
                                         floatingMeterRunning: floatingMeter.isRunning)
                // Keep ticking continuously when silent audio keep-alive or PiP is running;
                // otherwise grant a short background grace task while plugged in so brief app
                // switches do not fracture a live charge session.
                if !floatingMeter.isRunning && !backgroundKeepAlive.isActive {
                    if monitor.snapshot.externalConnected {
                        backgroundKeepAlive.beginShortGrace {
                            monitor.pause()
                        }
                    } else {
                        monitor.pause()
                    }
                }
                // Last chance to leave the widget something fresh to fall back on.
                let overrideWatts: Double? = monitor.isShowingEstimatedPower ? monitor.displayedInputWatts : nil
                widgets.flush(ChargeReading(monitor.snapshot, overrideInputWatts: overrideWatts),
                              lastSession: monitor.sessions.first)
            default:
                // `.inactive` is transient and the app is still on screen for most
                // of it: a pulled-down Control Center, the app switcher, an
                // incoming call. Nothing to do.
                break
            }
        }
    }
}

/// A tab's page, built only while the tab is on screen.
///
/// A `TabView` keeps every tab that has been visited alive, and keeps updating it:
/// each page reads the monitor, so each one was re-evaluated on every tick, on
/// screen or not. With all five visited that was five pages rebuilt once a second,
/// and scrolling the one in front hitched at exactly that rhythm. The price is that
/// a tab comes back scrolled to the top.
///
/// The switch has to live inside the tab. Deciding it in `RootView` from the
/// selection does not work: a tab that is not showing never receives its parent's
/// update, so it kept the page it had and went on updating it.
private struct TabPage<Content: View>: View {
    @ViewBuilder let content: () -> Content
    @State private var isOnScreen = true

    var body: some View {
        ZStack {
            if isOnScreen {
                content()
            } else {
                Color.clear
            }
        }
        .onAppear { isOnScreen = true }
        .onDisappear { isOnScreen = false }
    }
}

/// Holds the screen on, but only while it is actually earning something: the app
/// is in front and the phone is plugged in. Keeping a battery instrument awake on
/// battery would be a poor joke.
///
/// A view of its own because deciding needs the snapshot, which changes every
/// second. Read in `RootView`'s body, it re-ran that body — and the tab view under
/// it — on every tick; here it re-runs an empty view.
private struct ScreenAwakeHolder: View {
    @Environment(PowerMonitor.self) private var monitor
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Color.clear
            .onChange(of: shouldStayAwake, initial: true) { _, awake in
                UIApplication.shared.isIdleTimerDisabled = awake
            }
    }

    private var shouldStayAwake: Bool {
        monitor.keepScreenAwakeWhileCharging
            && monitor.snapshot.externalConnected
            && scenePhase == .active
    }
}

/// Shared page chrome: the instrument backdrop behind a scrolling column of panels —
/// two columns on a wide iPad, see `PanelScroll`.
///
/// The page's content and glow are closures, called by small views of their own
/// rather than here. Every page reads the monitor, and whatever a body reads
/// during evaluation re-runs that body when it changes: called here, a page's
/// reads made this scaffold re-run every tick, and with it the navigation stack,
/// the title, the toolbar and the scroll view. Now only `PageContent` and
/// `PageBackdrop` re-run, and the chrome stays as it is. For the same reason a
/// page must not read the monitor in its own body outside these closures.
struct PageScaffold<Content: View>: View {
    let title: LocalizedStringResource
    var glow: () -> Color
    var toolbar: AnyView?
    var layout: PanelLayout
    @ViewBuilder var content: () -> Content

    init(_ title: LocalizedStringResource,
         glow: @autoclosure @escaping () -> Color = .mwAccent,
         toolbar: AnyView? = nil,
         layout: PanelLayout = .panels,
         @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.glow = glow
        self.toolbar = toolbar
        self.layout = layout
        self.content = content
    }

    var body: some View {
        NavigationStack {
            ZStack {
                PageBackdrop(glow: glow)
                PanelScroll(layout: layout, content: content)
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                if let toolbar {
                    ToolbarItem(placement: .topBarTrailing) { toolbar }
                }
            }
        }
    }
}

/// The backdrop, with its glow read here for the same reason.
private struct PageBackdrop: View {
    let glow: () -> Color

    var body: some View {
        Backdrop(glow: glow())
    }
}

/// Used wherever a probe legitimately has nothing to report.
/// Shown where the input figure would be, when the input sensors answered but more
/// power is reaching the cell than they account for. See `PowerSnapshot.partialInputWatts`.
struct PartialInputNote: View {
    let sensedWatts: Double
    let cellWatts: Double

    var body: some View {
        EmptyNote(text: "The input sensors read \(Formatting.watts(sensedWatts)) W while \(Formatting.watts(cellWatts)) W is reaching the cell, so on this model they see only part of what comes in. That figure is not shown as the input, and nothing is worked out from it.",
                  systemImage: "exclamationmark.triangle")
    }
}

struct EmptyNote: View {
    let text: LocalizedStringResource
    var systemImage: String = "info.circle"

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.mwMuted)
            Text(text)
                .font(.footnote)
                .foregroundStyle(Color.mwMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
