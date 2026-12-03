import SwiftUI
import Charts
import WalkingPadCore

struct GlassNavigation: View {
    @Binding var showHistory: Bool
    var body: some View {
        GlassEffectContainer(spacing: 8) {
            HStack(spacing: 12) {
                tab("Walking pad", symbol: "figure.walk", history: false)
                tab("History", symbol: "clock", history: true)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Popup view")
    }
    private func tab(_ title: String, symbol: String, history: Bool) -> some View {
        let selected = showHistory == history
        return Button { showHistory = history } label: {
            Label(title, systemImage: symbol)
                .font(.callout.weight(selected ? .semibold : .regular))
                .frame(maxWidth: .infinity).padding(.vertical, 7)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .glassEffect(.regular.tint(selected ? Color.accentColor.opacity(0.15) : .clear).interactive(), in: .capsule)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

struct MetricReadout: View {
    let title: String
    let value: String
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(.title3, design: .rounded).weight(.medium))
                .lineLimit(1).minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

struct InlineNotice<Actions: View>: View {
    let message: String
    let symbol: String
    @ViewBuilder let actions: () -> Actions
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Label(message, systemImage: symbol).fixedSize(horizontal: false, vertical: true)
            actions().buttonStyle(.borderless)
        }
        .font(.caption)
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: .rect(cornerRadius: 12))
        .accessibilityElement(children: .contain)
    }
}

struct HistoryView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Your walks").font(.system(.title3, design: .rounded).weight(.semibold))
                    Text("Saved on this Mac").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button { model.exportCSV() } label: { Image(systemName: "square.and.arrow.up") }
                    .buttonStyle(.glass).help("Export CSV").accessibilityLabel("Export walks as CSV")
            }
            if !model.storageReady {
                Text("Statistics aren't ready yet.").font(.callout).foregroundStyle(.secondary)
            } else if model.sessions.isEmpty {
                ContentUnavailableView("Your first walk starts here", systemImage: "figure.walk",
                                       description: Text("Connect your pad to start recording activity."))
                    .padding(.vertical, 16)
            } else {
                WeekChart(sessions: model.sessions, imperial: model.imperial)
            }
            WalkDays(sessions: model.sessions, imperial: model.imperial)
        }
    }
}

/// Walks grouped under day headings with each day's totals, newest day first.
struct WalkDays: View {
    let sessions: [WalkingSession]
    let imperial: Bool

    private var days: [(day: Date, sessions: [WalkingSession])] {
        let calendar = Calendar.current
        return Dictionary(grouping: sessions) { calendar.startOfDay(for: $0.startedAt) }
            .map { ($0.key, $0.value.sorted { $0.startedAt > $1.startedAt }) }
            .sorted { $0.day > $1.day }
    }

    var body: some View {
        LazyVStack(alignment: .leading, spacing: 18) {
            ForEach(days, id: \.day) { day in
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(Self.title(for: day.day)).font(.callout.weight(.semibold))
                        Spacer()
                        Text(totals(day.sessions)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                    ForEach(day.sessions) { session in row(session) }
                }
                .accessibilityElement(children: .contain)
            }
        }
    }

    private func row(_ session: WalkingSession) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text("\(session.startedAt.formatted(date: .omitted, time: .shortened))–\(session.endedAt.formatted(date: .omitted, time: .shortened))")
                .font(.callout)
            Spacer()
            Text([session.hasSteps ? "\(session.steps.formatted()) steps" : nil,
                  DisplayFormat.distance(session.distanceMeters, imperial: imperial),
                  DisplayFormat.minutes(session.seconds, estimated: session.estimatedTime)]
                .compactMap { $0 }.joined(separator: " · "))
                .font(.system(.callout, design: .rounded)).foregroundStyle(.secondary).monospacedDigit()
        }
        .padding(.vertical, 8).padding(.horizontal, 12)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 10))
        .accessibilityElement(children: .combine)
    }

    private func totals(_ sessions: [WalkingSession]) -> String {
        let steps = sessions.contains(where: \.hasSteps) ? "\(sessions.reduce(0) { $0 + $1.steps }.formatted()) steps · " : ""
        return steps + DisplayFormat.distance(sessions.reduce(0) { $0 + $1.distanceMeters }, imperial: imperial)
            + " · " + DisplayFormat.minutes(sessions.reduce(0) { $0 + $1.seconds })
    }

    static func title(for day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.wide).day().month(.abbreviated))
    }
}

/// Steps per day for the last seven days, like the phone app's weekly view.
/// Uses distance when no walk this week has steps.
struct WeekChart: View {
    let sessions: [WalkingSession]
    let imperial: Bool

    private struct Day: Identifiable {
        let date: Date
        let value: Double
        var id: Date { date }
    }
    private var useSteps: Bool { week.contains(where: \.hasSteps) }
    private var week: [WalkingSession] {
        let first = Calendar.current.date(byAdding: .day, value: -6, to: Calendar.current.startOfDay(for: Date()))!
        return sessions.filter { $0.startedAt >= first }
    }
    private var days: [Day] {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        return (0..<7).reversed().map { offset in
            let date = calendar.date(byAdding: .day, value: -offset, to: today)!
            let walks = week.filter { calendar.isDate($0.startedAt, inSameDayAs: date) }
            let value = useSteps ? Double(walks.reduce(0) { $0 + $1.steps })
                : Double(walks.reduce(0) { $0 + $1.distanceMeters }) / (imperial ? 1609.344 : 1000)
            return Day(date: date, value: value)
        }
    }
    private var total: String {
        useSteps ? "\(Int(days.reduce(0) { $0 + $1.value }).formatted()) steps"
            : DisplayFormat.distance(week.reduce(0) { $0 + $1.distanceMeters }, imperial: imperial)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Last 7 days").font(.callout.weight(.semibold))
                Spacer()
                Text(total).font(.caption).foregroundStyle(.secondary).monospacedDigit()
            }
            Chart(days) { day in
                BarMark(x: .value("Day", day.date, unit: .day), y: .value(useSteps ? "Steps" : "Distance", day.value))
                    .foregroundStyle(Calendar.current.isDateInToday(day.date) ? Color.accentColor : Color.accentColor.opacity(0.45))
                    .clipShape(.rect(cornerRadius: 4))
            }
            .chartXAxis {
                AxisMarks(values: .stride(by: .day)) { _ in
                    AxisValueLabel(format: .dateTime.weekday(.narrow), centered: true)
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in
                    AxisGridLine(); AxisValueLabel()
                }
            }
            .frame(height: 110)
            .accessibilityLabel("\(useSteps ? "Steps" : "Distance") per day for the last 7 days, \(total) in total")
        }
        .padding(14)
        .background(.quaternary.opacity(0.4), in: .rect(cornerRadius: 14))
    }
}

extension Metric {
    var symbol: String {
        switch self {
        case .speed: "speedometer"
        case .steps: "shoeprints.fill"
        case .distance: "arrow.left.and.right"
        case .duration: "timer"
        }
    }
}
