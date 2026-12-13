import ActivityKit
import DropDrawerCore
import SwiftUI
import WidgetKit

struct DrawerWidgetsModifier: ViewModifier {
    @ObservedObject var store: DropDrawerStore

    private var snapshot: DrawerSnapshot {
        guard store.isLoggedIn else { return DrawerSnapshot(recent: []) }
        return DrawerSnapshot(recent: store.items.lazy.filter { $0.teamId == nil }.prefix(3).map {
            if $0.encryption != nil { return .encrypted }
            return $0.isText ? .text : .file($0.name)
        })
    }

    private var destinations: [String: String] {
        guard store.isLoggedIn else { return [:] }
        return Dictionary(store.sendableDevices.map { ($0.id, $0.displayName) }, uniquingKeysWith: { a, _ in a })
    }

    func body(content: Content) -> some View {
        content
            .onAppear { SendToDropDrawer.store = store }
            .task(id: snapshot) {
                guard let url = DrawerSnapshot.url else { return }
                do {
                    try JSONEncoder().encode(snapshot).write(to: url, options: [.atomic, .completeFileProtection])
                } catch {
                    try? FileManager.default.removeItem(at: url)
                }
                WidgetCenter.shared.reloadTimelines(ofKind: "DrawerRecent")
            }
            .task(id: destinations) {
                UserDefaults(suiteName: SessionStorage.appGroupId)?.set(destinations, forKey: "shareDestinations")
            }
            .task(id: store.isLoggedIn && (!store.activeTransfers.isEmpty || !store.outgoingTransfers.isEmpty)) {
                await trackTransfers()
            }
    }

    // TransferProgressState publishes separately from the store. Sample only
    // while transferring, and avoid sending a Live Activity update per chunk.
    private func trackTransfers() async {
        var previous: DrawerTransfer.ContentState?
        while !Task.isCancelled {
            let transfers = (Array(store.activeTransfers.values) + Array(store.outgoingTransfers.values))
                .map(\.progress).filter { !$0.finished && $0.error == nil }
            guard store.isLoggedIn, !transfers.isEmpty, ActivityAuthorizationInfo().areActivitiesEnabled else {
                for activity in Activity<DrawerTransfer>.activities {
                    await activity.end(nil, dismissalPolicy: .immediate)
                }
                return
            }
            let total = transfers.reduce(0.0) { $0 + Double($1.total) }
            let done = transfers.reduce(0.0) { $0 + Double($1.transferred) }
            let state = DrawerTransfer.ContentState(count: transfers.count,
                percent: total > 0 ? Int(min(100, max(0, done / total * 100))) : 0)
            let value = ActivityContent(state: state, staleDate: Date().addingTimeInterval(120))
            if let activity = Activity<DrawerTransfer>.activities.first {
                if state != previous { await activity.update(value) }
            } else if previous == nil {
                _ = try? Activity.request(attributes: DrawerTransfer(), content: value)
            }
            previous = state
            try? await Task.sleep(for: .seconds(1))
        }
    }
}
