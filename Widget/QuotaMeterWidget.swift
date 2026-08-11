import WidgetKit
import SwiftUI
import QuotaMeterDomain
import QuotaMeterWidgetCore

struct QuotaEntry: TimelineEntry {
    enum State { case ready, notConfigured, settingsError }
    let date: Date
    let instances: [ProviderInstance]
    let state: State
}

struct QuotaProvider: TimelineProvider {
    func placeholder(in context: Context) -> QuotaEntry { .init(date: .now, instances: [], state: .notConfigured) }
    func getSnapshot(in context: Context, completion: @escaping (QuotaEntry) -> Void) { completion(load()) }
    func getTimeline(in context: Context, completion: @escaping (Timeline<QuotaEntry>) -> Void) {
        completion(Timeline(entries: [load()], policy: .after(.now.addingTimeInterval(15 * 60))))
    }
    private func load() -> QuotaEntry {
        guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: ProductConstants.appGroupIdentifier) else {
            return .init(date: .now, instances: [], state: .notConfigured)
        }
        let reader = WidgetSettingsReader(fileURL: container.appendingPathComponent(ProductConstants.settingsFileName))
        do { return .init(date: .now, instances: try reader.selectedInstances(), state: .ready) }
        catch WidgetReadError.notConfigured { return .init(date: .now, instances: [], state: .notConfigured) }
        catch { return .init(date: .now, instances: [], state: .settingsError) }
    }
}

struct QuotaWidgetView: View {
    var entry: QuotaEntry
    var body: some View {
        VStack(alignment: .leading) {
            Text("QuotaMeter").font(.headline)
            if entry.state == .settingsError { Text("Settings need attention").foregroundStyle(.secondary) }
            else if entry.instances.isEmpty { Text("Open QuotaMeter to configure").foregroundStyle(.secondary) }
            ForEach(entry.instances.prefix(4)) { instance in
                VStack(alignment: .leading, spacing: 1) {
                    HStack {
                        Text(instance.displayName).lineLimit(1)
                        Spacer()
                        if instance.latestError != nil { Image(systemName: "exclamationmark.triangle").accessibilityLabel("Last refresh failed") }
                    }
                    if let metric = instance.latestSnapshot?.metrics.first {
                        Text("\(metric.label): \(metric.value.widgetSummary)")
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    } else {
                        Text("No reading yet").font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }.containerBackground(.fill.tertiary, for: .widget)
    }
}

private extension MetricValue {
    var widgetSummary: String {
        switch self {
        case let .percentage(points): "\(Double(points) / 100)%"
        case let .money(decimal, currency, _): "\(decimal) \(currency)"
        case let .count(decimal, unit): "\(decimal) \(unit)"
        }
    }
}

@main
struct QuotaMeterWidget: Widget {
    let kind = "QuotaMeterWidget"
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: QuotaProvider()) { QuotaWidgetView(entry: $0) }
            .configurationDisplayName("QuotaMeter")
            .description("Shows selected quota instances.")
            .supportedFamilies([.systemSmall, .systemMedium])
    }
}
