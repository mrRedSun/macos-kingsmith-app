import SwiftUI
import WalkingPadCore

/// Belt controls. Speed commands are only sent while the belt moves: on A1-style pads
/// "speed 0" is Stop, so a speed command could otherwise start the belt. A preset tapped
/// while the belt is stopped starts it and changes speed once it moves.
struct ControlPanel<Metrics: View>: View {
    struct Live { var moving: Bool; var busy: Bool }

    let actualKmh: Double?
    let canControl: Bool
    let canStop: Bool
    let imperial: Bool
    let range: FTMS.SpeedRange
    let presets: [Double]
    /// Auto or manual, for KingSmith pads; nil hides the choice. In auto the pad sets the speed.
    let mode: Binding<LegacyProtocol.Mode>?
    /// Read at send time, so a debounced change never fires after the belt stopped.
    let live: () -> Live
    let start: () -> Void
    let stop: () -> Void
    let setSpeed: (Double) -> Void
    let metrics: Metrics

    @State private var starting = false
    @State private var target: Double?
    @State private var pending: Task<Void, Never>?
    /// A preset tapped while stopped: applied once the belt moves.
    @State private var startAt: Double?
    /// Stop was pressed and the belt is still slowing down.
    @State private var stopping = false
    /// Which way the belt's speed moved in the last sample: up, down, or 0 when steady.
    /// The pad doesn't report its own target, so after a plain Start or a remote press
    /// this is all the popup can say about where the belt is heading.
    @State private var trend = 0

    init(actualKmh: Double?, canControl: Bool, canStop: Bool, imperial: Bool, range: FTMS.SpeedRange,
         presets: [Double], mode: Binding<LegacyProtocol.Mode>? = nil, live: @escaping () -> Live,
         start: @escaping () -> Void, stop: @escaping () -> Void, setSpeed: @escaping (Double) -> Void,
         @ViewBuilder metrics: () -> Metrics) {
        self.actualKmh = actualKmh; self.canControl = canControl; self.canStop = canStop
        self.imperial = imperial; self.range = range; self.presets = presets; self.mode = mode
        self.live = live; self.start = start; self.stop = stop; self.setSpeed = setSpeed; self.metrics = metrics()
    }

    private var moving: Bool { (actualKmh ?? 0) > 0 }
    private var auto: Bool { mode?.wrappedValue == .auto }
    private var speedEnabled: Bool { canControl && moving && !auto }
    /// Presets also start a stopped belt, except in auto mode.
    private var presetsEnabled: Bool { canControl && !auto && (moving || !starting) }
    /// What the step buttons and preset highlight work from: the pending target, else the belt.
    private var workingKmh: Double? { target ?? (moving ? actualKmh : nil) }
    private var unit: String { imperial ? "mph" : "km/h" }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            speedRow
            metrics
            Divider()
            presetRow
            if mode != nil { modeRow }
            beltButtons
        }
        .animation(.snappy(duration: 0.2), value: moving)
        .onChange(of: actualKmh) { previous, actual in
            trend = previous.flatMap { old in actual.map { $0 > old + 0.05 ? 1 : $0 < old - 0.05 ? -1 : 0 } } ?? 0
            guard let actual, actual > 0 else { cancelPending(); target = nil; stopping = false; return }
            starting = false
            if let kmh = startAt {
                startAt = nil
                if abs(actual - kmh) >= 0.05 { change(to: kmh, delay: .zero) }
            }
            if let target, abs(actual - target) < 0.05 { self.target = nil }
        }
        .onChange(of: canControl) { _, can in if !can { starting = false; startAt = nil; cancelPending() } }
        .task(id: starting) {
            // The pad takes a few seconds to spin up; give up waiting if it never reports motion.
            guard starting else { return }
            try? await Task.sleep(for: .seconds(8))
            if !Task.isCancelled { starting = false; startAt = nil }
        }
        .task(id: stopping) {
            // The belt takes about 5 s to stop; stop claiming so if it never does.
            guard stopping else { return }
            try? await Task.sleep(for: .seconds(10))
            if !Task.isCancelled { stopping = false }
        }
    }

    /// The belt's real speed is the hero. Where it's heading shows underneath until it gets there.
    private var speedRow: some View {
        HStack {
            stepButton(-1, symbol: "minus", name: "Slower", key: .downArrow)
            Spacer(minLength: 8)
            VStack(spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text(actualKmh.map { SpeedControl.label($0, imperial: imperial) } ?? "—")
                        .font(.system(size: 52, weight: .medium, design: .rounded))
                        .monospacedDigit().contentTransition(.numericText())
                    Text(unit).font(.callout).foregroundStyle(.secondary)
                }
                SpeedHeading(actualKmh: actualKmh, target: target, starting: starting, startAt: startAt,
                             stopping: stopping, trend: trend, auto: auto, imperial: imperial)
                    .contentTransition(.opacity)
            }
            .accessibilityElement(children: .combine)
            Spacer(minLength: 8)
            stepButton(1, symbol: "plus", name: "Faster", key: .upArrow)
        }
        .animation(.snappy(duration: 0.25), value: actualKmh)
        .animation(.snappy(duration: 0.2), value: target)
        .animation(.snappy(duration: 0.2), value: stopping)
    }

    private func stepButton(_ steps: Int, symbol: String, name: String, key: KeyEquivalent) -> some View {
        let base = workingKmh ?? range.minimum
        let next = SpeedControl.adjust(base, by: steps, imperial: imperial, range: range)
        return Button { change(to: next, delay: .milliseconds(450)) } label: {
            Image(systemName: symbol).font(.title3.weight(.semibold)).frame(width: 34, height: 34)
        }
        .buttonStyle(.glass).buttonBorderShape(.circle)
        .disabled(!speedEnabled || abs(next - base) < 0.01)
        .keyboardShortcut(key, modifiers: [])
        .help("\(name) (\(steps > 0 ? "↑" : "↓"))")
        .accessibilityLabel(name)
    }

    private var presetRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    ForEach(Array(presets.enumerated()), id: \.offset) { _, kmh in
                        let selected = (workingKmh ?? startAt).map { abs($0 - kmh) < 0.05 } ?? false
                        Button { moving ? change(to: kmh, delay: .zero) : startBelt(at: kmh) } label: {
                            Text(SpeedControl.label(kmh, imperial: imperial))
                                .font(.callout.weight(selected ? .semibold : .regular)).monospacedDigit()
                                .frame(maxWidth: .infinity).padding(.vertical, 8)
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .glassEffect(.regular.tint(selected ? Color.accentColor.opacity(0.3) : .clear).interactive(),
                                     in: .capsule)
                        .disabled(!presetsEnabled)
                        .accessibilityLabel("\(moving ? "Set speed" : "Start") at \(SpeedControl.label(kmh, imperial: imperial)) \(unit)")
                        .accessibilityAddTraits(selected ? [.isSelected] : [])
                    }
                }
            }
            if canControl, let hint {
                Text(hint).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
    private var hint: String? {
        if auto { return "Auto: the pad speeds up as you walk toward the front and stops when you step off." }
        return moving ? nil : "Tap a speed to start at it."
    }

    /// Like the phone app: auto or manual, switched while the belt is stopped.
    private var modeRow: some View {
        HStack {
            Text("Mode").font(.callout)
            Spacer()
            if let mode {
                Picker("Mode", selection: mode) {
                    Text("Manual").tag(LegacyProtocol.Mode.manual)
                    Text("Auto").tag(LegacyProtocol.Mode.auto)
                }
                .labelsHidden().pickerStyle(.segmented).fixedSize()
                .disabled(!canControl || moving || starting)
                .help(moving ? "Stop the belt to change mode" : "Auto lets the pad set the speed from where you walk")
            }
        }
    }

    private func startBelt(at kmh: Double?) {
        startAt = kmh
        starting = true
        start()
    }

    /// One primary action for the belt's state. If the state is unknown, Stop is offered
    /// alongside Start, because stopping is the safe choice.
    @ViewBuilder private var beltButtons: some View {
        GlassEffectContainer(spacing: 12) {
            HStack(spacing: 12) {
                if moving {
                    Button {
                        cancelPending()
                        target = nil; stopping = true
                        stop()
                    } label: { Label("Stop belt", systemImage: "stop.fill") }
                    .buttonStyle(BeltButtonStyle(tint: .beltStop))
                    .disabled(!canStop)
                    .keyboardShortcut(.space, modifiers: [])
                } else {
                    Button { startBelt(at: nil) } label: {
                        if starting {
                            Label { Text("Starting…") } icon: { ProgressView().controlSize(.small) }
                        } else {
                            Label("Start", systemImage: "play.fill")
                        }
                    }
                    .buttonStyle(BeltButtonStyle(tint: .beltStart))
                    .disabled(!canControl || starting)
                    if actualKmh == nil {
                        Button { stop() } label: { Label("Stop", systemImage: "stop.fill") }
                            .buttonStyle(BeltButtonStyle(tint: .beltStop))
                            .disabled(!canStop)
                    }
                }
            }
        }
        .animation(.snappy(duration: 0.2), value: starting)
    }

    private func change(to kmh: Double, delay: Duration) {
        target = kmh
        pending?.cancel()
        pending = Task { @MainActor in
            try? await Task.sleep(for: delay)
            // Wait out an in-flight command instead of failing as busy.
            for _ in 0..<30 where live().busy { try? await Task.sleep(for: .milliseconds(100)) }
            guard !Task.isCancelled else { return }
            guard live().moving, !live().busy else {
                if target == kmh { target = nil }
                return
            }
            setSpeed(kmh)
            // Ramps take up to about 7 s (2 to 6 km/h); a target still unreached after this was lost.
            try? await Task.sleep(for: .seconds(15))
            if !Task.isCancelled, target == kmh { target = nil }
        }
    }

    private func cancelPending() { pending?.cancel(); pending = nil }
}

/// Where the belt is heading: a known target as a tinted chip, else what it's doing.
struct SpeedHeading: View {
    let actualKmh: Double?
    let target: Double?
    let starting: Bool
    let startAt: Double?
    let stopping: Bool
    let trend: Int
    let auto: Bool
    let imperial: Bool
    private var unit: String { imperial ? "mph" : "km/h" }
    private var moving: Bool { (actualKmh ?? 0) > 0 }

    var body: some View {
        if stopping {
            chip("Stopping", symbol: "arrow.down", tint: .beltStop)
        } else if let target, moving {
            chip("Target \(SpeedControl.label(target, imperial: imperial)) \(unit)",
                 symbol: target > (actualKmh ?? 0) ? "arrow.up" : "arrow.down", tint: .accentColor)
        } else if starting {
            chip(startAt.map { "Starting, then \(SpeedControl.label($0, imperial: imperial)) \(unit)" } ?? "Starting",
                 symbol: "play.fill", tint: .beltStart)
        } else {
            let text = actualKmh == nil ? "Waiting for the pad"
                : !moving ? "Belt stopped"
                : trend > 0 ? "Speeding up" : trend < 0 ? "Slowing down"
                : auto ? "Set by the pad" : "Current speed"
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func chip(_ text: String, symbol: String, tint: Color) -> some View {
        Label(text, systemImage: symbol)
            .font(.callout.weight(.semibold)).monospacedDigit()
            .foregroundStyle(tint)
            .padding(.horizontal, 10).padding(.vertical, 3)
            .background(tint.opacity(0.14), in: .capsule)
    }
}

/// The belt's primary actions. Glass tint loses its color in inactive windows, so the
/// color is a solid fill under clear glass: Start and Stop always read as green and red.
struct BeltButtonStyle: ButtonStyle {
    let tint: Color
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(tint.gradient, in: .capsule)
            .contentShape(Capsule())
            .glassEffect(.clear.interactive(), in: .capsule)
            .opacity(isEnabled ? 1 : 0.4)
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .animation(.snappy(duration: 0.15), value: configuration.isPressed)
    }
}

extension Color {
    /// Deep enough for white semibold labels in light and dark appearance.
    static let beltStart = Color(.sRGB, red: 0.13, green: 0.58, blue: 0.27)
    static let beltStop = Color(.sRGB, red: 0.82, green: 0.19, blue: 0.17)
}
