import DropDrawerCore
import SwiftUI

/// One team: open its drawer, members and roles, invites, activity, and
/// renaming, leaving or deleting it. What is offered follows the caller's
/// role; the server checks every action again.
struct TeamDetailView: View {
    @ObservedObject var store: DropDrawerStore
    let teamId: String
    var onOpenDrawer: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var members: [TeamMember] = []
    @State private var activity: [TeamAuditEntry] = []
    @State private var renaming = false
    @State private var newName = ""
    @State private var confirming: Confirmation?

    private enum Confirmation: Identifiable {
        case transfer(TeamMember), remove(TeamMember), leave, delete
        var id: String {
            switch self {
            case .transfer(let m): "transfer-\(m.userId)"
            case .remove(let m): "remove-\(m.userId)"
            case .leave: "leave"
            case .delete: "delete"
            }
        }
    }

    private var team: TeamInfo? { store.teams.first { $0.id == teamId } }

    var body: some View {
        Group {
            if let team {
                content(team)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "person.2.slash").font(.largeTitle).foregroundStyle(.secondary)
                    Text(String(localized: "你已不在这个团队")).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(team?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .task(id: "\(team?.role.rawValue ?? "")-\(team?.memberCount ?? 0)") { await reload() }
        .refreshable { await reload() }
    }

    private func content(_ team: TeamInfo) -> some View {
        List {
            Section {
                if store.teamId == team.id {
                    Label(String(localized: "正在查看这个团队抽屉"), systemImage: "tray.full")
                        .foregroundStyle(.secondary)
                } else {
                    Button {
                        Task { await store.selectSpace(team.id) }
                        onOpenDrawer?()
                    } label: {
                        Label(String(localized: "打开团队抽屉"), systemImage: "tray.full")
                    }
                }
            }
            if team.isOwner || team.keyEpoch > 0 {
                TeamEncryptionSection(store: store, team: team)
            }
            Section(String(localized: "成员")) {
                ForEach(members) { memberRow($0, team: team) }
                if team.canManage {
                    Button(String(localized: "邀请成员")) { invite(team, role: .member) }
                }
                if team.isOwner {
                    Button(String(localized: "邀请管理员")) { invite(team, role: .admin) }
                }
            }
            if !activity.isEmpty {
                Section(String(localized: "动态")) {
                    ForEach(activity.prefix(50)) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: "\(entry.actor ?? "—") \(teamAuditLabel(entry.action))")
                            Text([entry.at.formatted(date: .abbreviated, time: .shortened), entry.targetUsername, entry.detail]
                                .compactMap { $0 }.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Section {
                if team.canManage {
                    Button(String(localized: "重命名团队")) { newName = team.name; renaming = true }
                }
                if team.canManage {
                    NavigationLink(String(localized: "分享页品牌")) { TeamBrandingView(store: store, team: team) }
                }
                if team.isOwner {
                    Button(String(localized: "删除团队"), role: .destructive) { confirming = .delete }
                } else {
                    Button(String(localized: "退出团队"), role: .destructive) { confirming = .leave }
                }
            }
        }
        .alert(String(localized: "重命名团队"), isPresented: $renaming) {
            TextField(String(localized: "团队名称"), text: $newName)
            Button(String(localized: "取消"), role: .cancel) {}
            Button(String(localized: "完成")) {
                let name = newName
                Task { await store.renameTeam(team.id, name: name) }
            }
        }
        .confirmationDialog(
            confirmTitle(team),
            isPresented: Binding(get: { confirming != nil }, set: { if !$0 { confirming = nil } }),
            titleVisibility: .visible,
            presenting: confirming
        ) { choice in
            Button(confirmAction(choice), role: .destructive) { Task { await perform(choice, team: team) } }
        } message: { choice in
            Text(confirmMessage(choice, team: team))
        }
    }

    @ViewBuilder
    private func memberRow(_ m: TeamMember, team: TeamInfo) -> some View {
        let me = m.userId == store.user?.id
        // Owners manage everyone else; admins manage plain members.
        let manageable = !me && m.role != .owner && (team.isOwner || (team.canManage && m.role == .member))
        LabeledContent {
            if manageable {
                Menu {
                    if team.isOwner && m.role == .member {
                        Button(String(localized: "设为管理员")) { setRole(m, .admin) }
                    }
                    if team.isOwner && m.role == .admin {
                        Button(String(localized: "设为普通成员")) { setRole(m, .member) }
                    }
                    if team.isOwner {
                        Button(String(localized: "转让所有权")) { confirming = .transfer(m) }
                    }
                    Button(String(localized: "移出团队"), role: .destructive) { confirming = .remove(m) }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel(String(localized: "更多"))
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(me ? String(localized: "\(m.username)（你）") : m.username).lineLimit(1)
                Text(m.role.label).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func reload() async {
        guard let team else { return }
        members = await store.teamMembers(team.id)
        activity = team.canManage ? await store.teamActivity(team.id) : []
    }

    private func setRole(_ m: TeamMember, _ role: TeamRole) {
        Task {
            await store.setTeamMemberRole(teamId, userId: m.userId, role: role)
            await reload()
        }
    }

    private func invite(_ team: TeamInfo, role: TeamRole) {
        Task {
            guard let link = await store.createTeamInviteLink(team.id, role: role) else { return }
            UIPasteboard.general.string = link
            store.showToast(String(localized: "邀请链接已复制，可使用一次，72 小时内有效"))
            await reload()
        }
    }

    private func confirmTitle(_ team: TeamInfo) -> String {
        switch confirming {
        case .transfer: String(localized: "转让所有权")
        case .remove: String(localized: "移出团队")
        case .leave: String(localized: "退出团队")
        case .delete: String(localized: "删除团队")
        case nil: team.name
        }
    }

    private func confirmAction(_ choice: Confirmation) -> String {
        switch choice {
        case .transfer: String(localized: "转让所有权")
        case .remove: String(localized: "移出团队")
        case .leave: String(localized: "退出团队")
        case .delete: String(localized: "删除团队")
        }
    }

    private func confirmMessage(_ choice: Confirmation, team: TeamInfo) -> String {
        switch choice {
        case .transfer(let m): String(localized: "\(m.username) 将成为所有者，你会变成管理员。")
        case .remove(let m): String(localized: "\(m.username) 将看不到这个团队抽屉。他们放进来的条目会保留。")
        case .leave: String(localized: "你将看不到「\(team.name)」的团队抽屉。你放进去的条目会保留。")
        case .delete: String(localized: "「\(team.name)」和其中的所有条目都会删除，云盘上的文件也会删除。此操作无法撤销。")
        }
    }

    private func perform(_ choice: Confirmation, team: TeamInfo) async {
        switch choice {
        case .transfer(let m): await store.setTeamMemberRole(team.id, userId: m.userId, role: .owner)
        case .remove(let m): await store.removeTeamMember(team.id, userId: m.userId)
        case .leave:
            await store.leaveTeam(team.id)
            dismiss()
            return
        case .delete:
            await store.deleteTeam(team.id)
            dismiss()
            return
        }
        await reload()
    }
}

private struct TeamEncryptionSection: View {
    @ObservedObject var store: DropDrawerStore
    let team: TeamInfo
    @State private var devices: [TeamKeyDevice] = []
    @State private var selected: TeamKeyDevice?
    @State private var confirming = false
    @State private var working = false

    private func refresh(enable: Bool = false, approve: TeamKeyDevice? = nil) async {
        guard !working else { return }
        working = true
        defer { working = false }
        devices = await store.loadTeamKeys(team.id, enable: enable, approve: approve)?.devices ?? []
    }

    var body: some View {
        Section(String(localized: "团队端到端加密")) {
            if store.e2ee.accountKey == nil {
                Text(String(localized: "请先在本机开启并解锁个人端到端加密。"))
            } else if team.keyEpoch == 0 {
                Button(String(localized: "开启团队加密")) { selected = nil; confirming = true }
            } else {
                if team.rotationPending {
                    Text(String(localized: "正在更换团队密钥。请让已授权的管理员设备上线，完成后才能添加条目。"))
                } else if store.e2ee.hasTeamKey(team) {
                    Text(String(localized: "本机已获授权"))
                } else {
                    Text(String(localized: "本机尚无可用的团队密钥，请联系管理员授权或刷新设备列表。"))
                }
                if let keys = store.e2ee.keys, let fp = try? E2eeCrypto.fingerprint(publicKey: keys.publicKey) {
                    Text(verbatim: fp).font(.caption.monospaced()).textSelection(.enabled)
                }
                if team.canManage && store.e2ee.hasTeamKey(team) && !team.rotationPending {
                    ForEach(devices.filter { !$0.approved && $0.fingerprint != nil }) { d in
                        Button { selected = d; confirming = true } label: {
                            Label(d.username + " · " + d.name, systemImage: "person.badge.key")
                        }
                    }
                }
                Button(String(localized: "刷新设备列表")) { Task { await refresh() } }
            }
        }
        .disabled(working)
        .task(id: team) { if team.keyEpoch > 0 { await refresh() } }
        .alert(selected == nil ? String(localized: "开启团队加密") : String(localized: "授权此设备"), isPresented: $confirming) {
            Button(String(localized: "取消"), role: .cancel) {}
            Button(selected == nil ? String(localized: "开启团队加密") : String(localized: "授权此设备")) {
                let device = selected
                Task { await refresh(enable: device == nil, approve: device) }
            }
        } message: {
            if let d = selected {
                Text(verbatim: "\(d.username) · \(d.name)\n\(d.fingerprint ?? "")\n" +
                     String(localized: "请与成员核对设备指纹。授权后，该设备也能读取团队以往的加密条目。"))
            } else {
                Text(String(localized: "开启后无法关闭。只加密新条目，旧条目保留原状。请先保管好个人恢复码，并尽快授权另一台管理员设备。"))
            }
        }
    }
}
