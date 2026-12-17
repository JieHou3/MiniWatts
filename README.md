# MiniWatts

**English** · [简体中文](README.zh-Hans.md)

[![Build](https://github.com/JieHou3/MiniWatts/actions/workflows/build.yml/badge.svg)](https://github.com/JieHou3/MiniWatts/actions/workflows/build.yml)

An iPhone and iPad battery and charging monitor built on Apple's private APIs. It reads the
device's own power-management sensors — the ones iOS uses to run the charge — and shows
what the charger is delivering, how much of it reaches the cell, where the rest goes as
heat, and what every temperature sensor in the device is doing while it happens.

| Power | Thermal | Adapter | History |
|:-:|:-:|:-:|:-:|
| <img src="docs/screenshots/power.jpg" width="200" alt="Power"> | <img src="docs/screenshots/thermal.jpg" width="200" alt="Thermal"> | <img src="docs/screenshots/adapter.jpg" width="200" alt="Adapter"> | <img src="docs/screenshots/history.jpg" width="200" alt="History"> |

> **Sideload only.** Private APIs mean this can never be on the App Store — you sign
> and install it yourself. There is no network code of any kind: nothing it reads
> leaves your phone.

## What's New (vs. Upstream)

Forked from [ResistanceTo/MiniWatts](https://github.com/ResistanceTo/MiniWatts) (v1.7.1) with enhanced USB Power Delivery protocol detection, Apple SPR/EPR AVS recognition, and high-current fixed PDO handling:

- **USB-PD SPR/EPR AVS & Protocol Identification**:
  - Identifies `SPR AVS` (`9–15 V` / `9–20 V`) and `EPR AVS` (`15–28/36/48 V`) slots decoded by iOS in `UsbHvcMenu` via USB-PD `Source_Capabilities` ordering and live `AdapterVoltage`, instead of displaying them as duplicate fixed `20.0 V × 3.00 A` entries.
  - Retains and labels undecoded APDO placeholders (`65535 × 65535`, such as PPS) as `Adjustable profile (APDO)` rather than silently dropping them.
  - Adds a **Protocol** row in **Handshake** (`USB-PD · SPR AVS`, `USB-PD · EPR AVS`, `USB-PD 3.1 · EPR Fixed`, `USB-PD · Fixed`, `USB-PD · APDO`, `Legacy USB`, `Wireless`).
- **Live Negotiated Contract vs. Selected Profile**:
  - Displays the actual negotiated `AdapterVoltage × Current` (for example, `18.0 V × 3.00 A (54 W)` under SPR AVS) in **Handshake**, and shows an `Operating at …` line directly on the active adjustable profile row.
  - Adds a **Selected profile** row when the selected menu ceiling differs from the live negotiated contract.
- **High-Current & EPR Fixed PDO Support (`20 V × 3.25 A`, `20 V × 3.35 A`, `20 V × 3.50 A`, `28 V × 5.00 A`)**:
  - Sorts advertised profiles cleanly by category, voltage, current, and index; formats non-integer wattages with decimal precision (e.g. `52.5 W`, `65 W`, `67 W`).
  - Adds per-profile protocol badges (`PD`, `EPR`, `AVS`, `EPR AVS`, `APDO`) and explains when fixed profiles above `3.00 A` are capped to `3.00 A` without a 5 A E-Marker cable.
- **AVS-Aware Sag Protection, Diagnostics & Localization**:
  - Skips fixed-PDO 5% voltage-sag warnings (`isInputSagging`) while AVS/APDO dynamic voltage stepping is active.
  - Includes protocol, negotiated contract, and active menu index summaries in **Raw data** dumps.
  - Full English and Simplified Chinese localization for all new UI copy.
- **Session History Voltage & Battery Level Curves (Configurable)**:
  - Plots **Voltage (V)** (amber, leading axis) and **Battery Level (%)** (purple dashed) directly on the charging power history chart (`In progress` and `Charge curve`), with interactive touch scrubbing to inspect exact watts, voltage, and battery % at any second `n`.
  - Both curves can be toggled independently in **Settings → History chart** or by tapping their legend items directly below the chart.
- **Uncompensated Sensor Integrity & Extended HID Diagnostics**:
  - Keeps all displayed power, current, and energy values strictly uncompensated (no heuristic `2×` guessing), while expanding **Raw data → HID service inventory** to report SMC `LocationID` keys, `Transport` properties, and `kIOHIDEventTypePower` subfields across all HID usage pages for investigating dual-path sensors on `iPhone19,x`.
- **Dual-Path + SoC System Load Model & Plan B Coulomb Estimator (Selectable)**:
  - **Multi-Layer Split-Path Detection (Ohm's Law Impedance Jump + `PMUConfiguration` + Rate Check)**: On `iPhone19,x` above 30 W, combines `PMUConfiguration` split ratios with a bidirectional **Ohm's Law Impedance-Jump Detector (`ImpedanceSplitDetector`)**: fits the wire's baseline resistance `R_base` from either the initial single-path ramp (`V = V₀ − R_base · I`) or a dual-path taper (`V = V₀ − 2·R_base · I`, bucketed at `0.05 A` → `R_base = R_dual / 2`), detects dual-path onset (`R_app / R_base ≥ 1.48–1.65×`), and immediately detects dual → single exit (`R_app / R_base ≤ 1.32×` or `IQ0u` up + `VQ0u` up, overriding lazy `PMUConfiguration = 1500` and enforcing a `≥ 10–11 W` floor against low-power thermal throttles). Subtracts live PMU SoC & LDO system load (`P_in ≈ 2 × P_in_Q0 − P_sys`) with current/contract ceiling guards.
  - Adds a **Plan B Strictly Calibrated Coulomb Estimator** (`Δ% / Δt ÷ η`): waits until real battery-level checkpoints calibrate gain `k`, aligns `powerd` 5%-rounded jumps to their `-2.5%` boundary midpoint so `EstPercent` matches the 1% status bar, and resets cleanly across split ↔ single transitions.
  - Adds **Apple iPhone & iPad battery presets**, 2-decimal **battery health / actual capacity %** (e.g. `100.66%`), **charge-limit (`80%–95%`) exclusion**, **"UI maps limit to 100%"** scaling, and one-tap **Session History CSV Export** (including fractional SOC, PMU system load, split state, and calibration gain `k`).
  - Adds **Raw / Dual-path / %-rate** mode switching on the Power tab and Settings, plus dedicated **Power estimation** comparison charts (`LiveEstimatedPowerChart` and interactive `EstimatedPowerChart` in History).
- **Continuous Background Charging Recording & Glance Mode Sync**:
  - Uses an inaudible, mixed background audio session (`.playback` + `[.mixWithOthers]`, strictly active only while plugged in — never interrupts music/calls or touches Now Playing) so switching apps or locking the screen keeps 1 Hz sensor polling, estimation curves, and Live Activity running continuously without requiring a visible PiP window, and automatically stops on unplug (with an independent toggle in **Settings → Recording** and a 25–30 s short-switch grace task when disabled).
  - Syncs **Live Activity / Dynamic Island** and the **Floating Meter** to the active **Dual-path** or **%-rate** estimated power mode when selected.

## Install

Download the latest `MiniWatts-unsigned.ipa` from
[Releases](https://github.com/JieHou3/MiniWatts/releases) and sign it with your own
Apple ID — [Sideloadly](https://sideloadly.io), [AltStore](https://altstore.io),
[SideStore](https://sidestore.io) and Xcode all do this. A free Apple ID works; the app
then expires after seven days and you re-sign it.

Requires iPhone or iPad, iOS 17 or later.

Or add the source to SideStore or AltStore — including the SideStore bundled with
LiveContainer — and install from there, so new versions show up as updates:

```
https://github.com/JieHou3/MiniWatts/releases/latest/download/apps.json
```

LiveContainer cannot run app extensions, so installed inside it MiniWatts has no widget
and no Live Activity.

MiniWatts includes a Home Screen and Lock Screen widget, and a Live Activity while
charging. The widget extension is one more App ID when you sign — a free Apple ID gets
ten a week — and if your signing tool offers to remove extensions, doing so removes the
widget.

## What it can't do

Sensor names, scales and even which sensors exist differ by device model, and none of
it is documented. This build was written and verified on an iPhone Air; on another
model a reading can be missing or mean something other than its name suggests.
Impossible values — a charge IC at −9199 °C, which someone really did see — stay in Raw
data for diagnosis but are left out of derived temperatures; a wrong value that looks
plausible cannot be caught that way.
Please report anything surprising with your model identifier.

Only what iOS actually hands a sandboxed app. Battery health and cycle count are
filtered out of the registry; accessory batteries (Watch, AirPods) come back empty;
wireless charging exposes no input current, so on MagSafe you only see what reaches the
cell; discharge power has no sensor and is estimated from the percentage. Charging holds
can only be inferred, and the app labels them `inferred` when that is what happened.

For wired charging, the live input number is measured at the phone's USB-C rail
(`VQ0u × IQ0u`). The adapter's advertised watts are a negotiated ceiling, while a wall
meter includes the adapter and cable losses, so those figures describe different points
in the power path and should not be expected to match.

Widgets refresh when iOS decides to, usually every 15 to 60 minutes, and each one shows
when its numbers were taken. The Live Activity only updates while MiniWatts is running;
once the app is suspended it shows the reading as paused. Neither can be made to update
once a second — that budget is the system's to spend, not the app's.

For a reading that does move once a second while you are in another app, open the
floating meter from Settings: a small Picture in Picture window that keeps MiniWatts
running, so it also records the charge with the screen locked. It costs battery, and
you close it yourself. It plays no sound — Picture in Picture is a video feature, which
is the only reason the app declares audio playback at all.

## Build

Xcode 26 or later, iOS 17 deployment target, no dependencies.

```bash
./scripts/build-ipa.sh                             # unsigned, what Releases ships
TEAM_ID=ABCDE12345 ./scripts/build-ipa.sh signed   # signed, for your own device
```

[`CLAUDE.md`](CLAUDE.md) is the engineering notebook: which APIs the sandbox blocks and
how that was established, what each sensor turned out to be, and the Swift 6 isolation
traps this project has already fallen into.

## Licence

Apache 2.0 — see [LICENSE](LICENSE). Forked from
[ResistanceTo/MiniWatts](https://github.com/ResistanceTo/MiniWatts). The method for reading the PMU is derived from
[ios-charging-monitor](https://github.com/gregsramblings/ios-charging-monitor) (MIT);
`BatteryCenterBridge` owes two details to [Batsie](https://github.com/leptos-null/Batsie).
Both are credited in [NOTICE](NOTICE), which carries the upstream MIT notice.

Private APIs can change or disappear in any iOS update.
