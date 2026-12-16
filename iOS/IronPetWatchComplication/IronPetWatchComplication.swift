import IronPetKit
import SwiftUI
import WidgetKit

@main
struct IronPetWatchComplicationBundle: WidgetBundle {
    var body: some Widget {
        IronPetWatchComplication()
    }
}

struct WatchComplicationEntry: TimelineEntry {
    let date: Date
}

struct WatchComplicationProvider: TimelineProvider {
    func placeholder(in context: Context) -> WatchComplicationEntry {
        WatchComplicationEntry(date: Date())
    }

    func getSnapshot(in context: Context, completion: @escaping (WatchComplicationEntry) -> Void) {
        completion(WatchComplicationEntry(date: Date()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<WatchComplicationEntry>) -> Void) {
        completion(Timeline(entries: [WatchComplicationEntry(date: Date())], policy: .never))
    }
}

struct IronPetWatchComplication: Widget {
    static let kind = "dev.ironpet.watch.complication"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: WatchComplicationProvider()) { entry in
            WatchComplicationView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
                .widgetURL(WatchComplicationRoute.voiceURL)
        }
        .configurationDisplayName("IronPet Voice")
        .description("Tap to open IronPet and start listening.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryInline, .accessoryRectangular])
    }
}

struct WatchComplicationView: View {
    let entry: WatchComplicationEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryCircular:
            ZStack {
                AccessoryWidgetBackground()
                Image(systemName: SharedSymbols.microphoneActive)
                    .font(.title3)
            }
            .accessibilityLabel("Talk to IronPet")
        case .accessoryCorner:
            Image(systemName: SharedSymbols.microphoneActive)
                .font(.title3)
                .widgetLabel {
                    Text("IronPet")
                }
                .accessibilityLabel("Talk to IronPet")
        case .accessoryInline:
            Label("IronPet", systemImage: SharedSymbols.microphoneActive)
        case .accessoryRectangular:
            HStack(spacing: 8) {
                Image(systemName: SharedSymbols.microphoneActive)
                    .font(.title3)
                VStack(alignment: .leading, spacing: 2) {
                    Text("IronPet").font(.headline)
                    Text("Tap to talk").font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .accessibilityLabel("Talk to IronPet")
        default:
            Image(systemName: SharedSymbols.microphoneActive)
                .accessibilityLabel("Talk to IronPet")
        }
    }
}
