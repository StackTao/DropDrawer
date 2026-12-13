import ActivityKit
import Foundation

struct DrawerSnapshot: Codable, Equatable {
    // Never write text contents, decrypted metadata or keys into widget timelines.
    enum Entry: Codable, Equatable {
        case text, encrypted, file(String)
    }

    let recent: [Entry]
    static var url: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.dropdrawer.shared")?
            .appendingPathComponent("drawer-widget.json")
    }
}

struct DrawerTransfer: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        let count: Int
        let percent: Int
    }
}
