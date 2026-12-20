import DropDrawerCore
import SwiftUI

/// The account's teams: open one, create one, or join with an invite.
struct TeamsView: View {
    @ObservedObject var store: DropDrawerStore
    /// Called after a team drawer is chosen, to go back to the list.
    var onOpenDrawer: (() -> Void)?

    @State private var creating = false
    @State private var joining = false
    @State private var text = ""

    var body: some View {
        List {
            Section {
                if store.teams.isEmpty {
                    Text(String(localized: "还没有团队。新建一个，或用邀请链接加入。"))
                        .foregroundStyle(.secondary)
                }
                ForEach(store.teams) { team in
                    NavigationLink {
                        TeamDetailView(store: store, teamId: team.id, onOpenDrawer: onOpenDrawer)
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(team.name).lineLimit(1)
                                Text(String(localized: "\(team.memberCount) 位成员 · \(team.role.label)"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: team.id == store.teamId ? "checkmark.circle.fill" : "person.2")
                        }
                    }
                }
            } footer: {
                Text(String(localized: "团队抽屉里的条目所有成员都能看到、下载和移出。文件占用放入者的云盘和空间。"))
            }
            Section {
                Button(String(localized: "新建团队")) { text = ""; creating = true }
                Button(String(localized: "加入团队")) { text = ""; joining = true }
            }
        }
        .navigationTitle(String(localized: "团队"))
        .refreshable { await store.refreshTeams() }
        .task { await store.refreshTeams() }
        .alert(String(localized: "新建团队"), isPresented: $creating) {
            TextField(String(localized: "团队名称"), text: $text)
            Button(String(localized: "取消"), role: .cancel) {}
            Button(String(localized: "创建")) {
                let name = text
                Task { await store.createTeam(name: name) }
            }
        }
        .alert(String(localized: "加入团队"), isPresented: $joining) {
            TextField(String(localized: "粘贴邀请链接或邀请码"), text: $text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button(String(localized: "取消"), role: .cancel) {}
            Button(String(localized: "加入")) {
                let link = text
                Task {
                    if let team = await store.joinTeam(link) {
                        store.showToast(String(localized: "已加入「\(team.name)」"))
                    }
                }
            }
        }
    }
}

extension TeamRole {
    var label: String {
        switch self {
        case .owner: String(localized: "所有者")
        case .admin: String(localized: "管理员")
        case .member: String(localized: "成员")
        }
    }
}

/// What an audit entry's action did, e.g. `item.add`.
func teamAuditLabel(_ action: String) -> String {
    switch action {
    case "team.create": String(localized: "创建了团队")
    case "key.enable": String(localized: "开启了团队加密")
    case "key.approve": String(localized: "授权了团队设备")
    case "key.rotate": String(localized: "更换了团队密钥")
    case "team.rename": String(localized: "重命名了团队")
    case "invite.create": String(localized: "创建了邀请")
    case "member.join": String(localized: "加入了团队")
    case "member.leave": String(localized: "退出了团队")
    case "member.remove": String(localized: "移出了成员")
    case "member.role": String(localized: "修改了成员角色")
    case "item.add": String(localized: "放入了条目")
    case "item.remove": String(localized: "移出了条目")
    case "share.create": String(localized: "创建了外链")
    case "storage.create": String(localized: "添加了团队存储")
    case "storage.delete": String(localized: "移除了团队存储")
    case "branding.update": String(localized: "修改了分享页品牌")
    case "branding.logo": String(localized: "修改了分享页 Logo")
    default: String(localized: "进行了操作")
    }
}

/// Asks before joining a team from an opened invite link.
struct TeamInviteAlert: ViewModifier {
    @ObservedObject var store: DropDrawerStore

    func body(content: Content) -> some View {
        content.alert(
            String(localized: "加入团队？"),
            isPresented: Binding(
                get: { store.pendingTeamInvite != nil },
                set: { if !$0 { store.pendingTeamInvite = nil } }
            ),
            presenting: store.pendingTeamInvite
        ) { invite in
            Button(String(localized: "取消"), role: .cancel) {}
            Button(String(localized: "加入")) {
                Task {
                    if let team = await store.joinTeam(invite.code) {
                        store.showToast(String(localized: "已加入「\(team.name)」"))
                    }
                }
            }
        } message: { _ in
            Text(String(localized: "加入后你能看到这个团队抽屉里的条目，你放进去的条目其他成员也能看到。"))
        }
    }
}

/// The navigation-bar title on the home list: which drawer is on screen,
/// with the others and team management in its menu.
struct SpaceMenu: View {
    @ObservedObject var store: DropDrawerStore
    let manage: () -> Void

    var body: some View {
        Menu {
            Picker(String(localized: "抽屉"), selection: Binding(
                get: { store.teamId ?? "" },
                set: { id in Task { await store.selectSpace(id.isEmpty ? nil : id) } }
            )) {
                Label(String(localized: "个人抽屉"), systemImage: "tray").tag("")
                ForEach(store.teams) { team in
                    Label(team.name, systemImage: "person.2").tag(team.id)
                }
            }
            Divider()
            Button(action: manage) {
                Label(String(localized: "管理团队…"), systemImage: "gearshape")
            }
        } label: {
            HStack(spacing: 4) {
                Text(store.currentTeam?.name ?? String(localized: "个人抽屉"))
                    .font(.headline)
                    .lineLimit(1)
                Image(systemName: "chevron.down.circle.fill")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .foregroundStyle(.primary)
        }
        .accessibilityLabel(String(localized: "切换抽屉"))
    }
}
