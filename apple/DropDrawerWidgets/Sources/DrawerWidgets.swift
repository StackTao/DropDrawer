import ActivityKit
import SwiftUI
import WidgetKit

@main
struct DrawerWidgets: WidgetBundle {
    var body: some Widget {
        RecentDrawer()
        TransferActivity()
    }
}

private struct RecentEntry: TimelineEntry {
    let date = Date()
    let items: [DrawerSnapshot.Entry]
}

private struct RecentProvider: TimelineProvider {
    func placeholder(in context: Context) -> RecentEntry { RecentEntry(items: [.text, .encrypted]) }

    func getSnapshot(in context: Context, completion: @escaping (RecentEntry) -> Void) {
        guard !context.isPreview, let url = DrawerSnapshot.url else {
            return completion(placeholder(in: context))
        }
        let items = try? JSONDecoder().decode(DrawerSnapshot.self, from: Data(contentsOf: url)).recent
        completion(RecentEntry(items: items ?? []))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<RecentEntry>) -> Void) {
        getSnapshot(in: context) { completion(Timeline(entries: [$0], policy: .never)) }
    }
}

private struct RecentDrawer: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "DrawerRecent", provider: RecentProvider()) { entry in
            let content = VStack(alignment: .leading, spacing: 5) {
                Text("DropDrawer").font(.headline)
                if entry.items.isEmpty { Text("暂无条目").foregroundStyle(.secondary) }
                ForEach(entry.items.indices, id: \.self) { index in
                    Group {
                        switch entry.items[index] {
                        case .encrypted: Label("加密条目", systemImage: "lock")
                        case .text: Label("一段文字", systemImage: "text.alignleft")
                        case .file(let name): Label(name, systemImage: "doc")
                        }
                    }
                    .privacySensitive()
                    .lineLimit(1)
                }
                Spacer(minLength: 0)
                Label("快速发送", systemImage: "plus.circle.fill").foregroundStyle(.tint)
            }
            .font(.caption)
            .frame(maxWidth: .infinity, alignment: .leading)
            .widgetURL(URL(string: "dropdrawer://quick-send"))
            if #available(iOS 17, *) {
                content.containerBackground(.background, for: .widget)
            } else {
                content.padding()
            }
        }
        .configurationDisplayName("最近条目")
        .description("查看最近条目，轻点选择文件发送。")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

private struct TransferActivity: Widget {
    private func progress(_ state: DrawerTransfer.ContentState) -> some View {
        ProgressView(value: Double(state.percent), total: 100) {
            Label("DropDrawer", systemImage: "arrow.up.arrow.down")
        } currentValueLabel: {
            Text(verbatim: "\(state.count) · \(state.percent)%")
        }
    }

    var body: some WidgetConfiguration {
        ActivityConfiguration(for: DrawerTransfer.self) { context in
            progress(context.state).padding()
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.center) { progress(context.state) }
            } compactLeading: {
                Image(systemName: "arrow.up.arrow.down")
            } compactTrailing: {
                Text(verbatim: "\(context.state.percent)%")
            } minimal: {
                ProgressView(value: Double(context.state.percent), total: 100)
                    .progressViewStyle(.circular)
            }
        }
    }
}
