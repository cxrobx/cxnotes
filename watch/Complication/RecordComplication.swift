import WidgetKit
import SwiftUI

struct RecordEntry: TimelineEntry { let date: Date }

struct RecordProvider: TimelineProvider {
    func placeholder(in context: Context) -> RecordEntry { RecordEntry(date: Date()) }
    func getSnapshot(in context: Context, completion: @escaping (RecordEntry) -> Void) {
        completion(placeholder(in: context))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<RecordEntry>) -> Void) {
        completion(Timeline(entries: [RecordEntry(date: Date())], policy: .never))
    }
}

struct RecordComplicationView: View {
    @Environment(\.widgetFamily) private var family
    var body: some View {
        Group {
            switch family {
            case .accessoryInline: Label("Record", systemImage: "mic.fill")
            case .accessoryRectangular:
                Label {
                    VStack(alignment: .leading) {
                        Text("Record").font(.headline)
                        Text("CXNotes").font(.caption)
                    }
                } icon: { Image(systemName: "mic.fill") }
            default:
                Image(systemName: "mic.fill")
                    .font(.title2)
                    .widgetLabel { Text("Record") }
            }
        }
        .containerBackground(.fill.tertiary, for: .widget)
        .widgetURL(URL(string: "cxnoteswatch://record"))
        .accessibilityLabel("Record with CXNotes")
    }
}

@main
struct RecordComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "CXNotesRecord", provider: RecordProvider()) { _ in
            RecordComplicationView()
        }
        .configurationDisplayName("Record")
        .description("Tap to start a recording on your watch.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryInline, .accessoryRectangular])
    }
}
