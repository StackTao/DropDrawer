import DropDrawerCore
import SwiftUI

enum MainTab: Hashable {
    case files
    case shares
    case settings
    case search
}

struct MainTabView: View {
    @ObservedObject var store: DropDrawerStore
    @State private var selectedTab: MainTab = .files

    var body: some View {
        tabContent
            .modifier(MinimizeTabBarOnScroll())
    }

    @ViewBuilder private var tabContent: some View {
        if #available(iOS 18, *) {
            modernTabs
        } else {
            TabView(selection: $selectedTab) {
                HomeView(store: store)
                    .tabItem { Label("文件", systemImage: "tray.full") }.tag(MainTab.files)
                shares
                    .tabItem { Label("外链", systemImage: "link") }.tag(MainTab.shares)
                settings
                    .tabItem { Label("设置", systemImage: "gearshape") }.tag(MainTab.settings)
                SearchTabView(store: store)
                    .tabItem { Label("搜索", systemImage: "magnifyingglass") }.tag(MainTab.search)
            }
        }
    }

    private var shares: some View {
        NavigationStack { ShareLinksView(store: store, targetItems: []) }
    }

    private var settings: some View {
        NavigationStack { PreferencesView(store: store) }
    }

    @available(iOS 18, *)
    private var modernTabs: some View {
        TabView(selection: $selectedTab) {
            Tab(String(localized: "文件"), systemImage: "tray.full", value: MainTab.files) {
                HomeView(store: store)
            }

            Tab(String(localized: "外链"), systemImage: "link", value: MainTab.shares) {
                shares
            }

            Tab(String(localized: "设置"), systemImage: "gearshape", value: MainTab.settings) {
                settings
            }

            Tab(String(localized: "搜索"), systemImage: "magnifyingglass", value: MainTab.search, role: .search) {
                SearchTabView(store: store)
            }
        }
    }
}

private struct MinimizeTabBarOnScroll: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content.tabBarMinimizeBehavior(.onScrollDown)
        } else {
            content
        }
    }
}
