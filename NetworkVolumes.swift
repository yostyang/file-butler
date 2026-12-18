import SwiftUI
import AppKit
import Security
import NetFS

// MARK: - v1.2.0 原生网络卷连接管理（SMB / WebDAV）
// 零第三方依赖、零后台轮询；凭据安全存入 macOS 系统钥匙串（Security.framework），
// 挂载走系统原生 NetFS.framework，卸载复用安全释放流程（先切离占用标签页再卸载）。

enum NetworkProtocol: String, Codable, CaseIterable, Identifiable {
    case smb = "smb"
    case webdavHTTPS = "https"
    case webdavHTTP = "http"

    var id: String { rawValue }
    var title: String {
        switch self {
        case .smb: return "SMB（局域网 / NAS）"
        case .webdavHTTPS: return "WebDAV (HTTPS)"
        case .webdavHTTP: return "WebDAV (HTTP)"
        }
    }
    var shortBadge: String {
        switch self {
        case .smb: return "SMB"
        case .webdavHTTPS: return "WebDAVS"
        case .webdavHTTP: return "WebDAV"
        }
    }
    var defaultPort: Int {
        switch self {
        case .smb: return 445
        case .webdavHTTPS: return 443
        case .webdavHTTP: return 80
        }
    }
}

struct NetworkServer: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var proto: NetworkProtocol
    var host: String
    var port: Int?
    var sharePath: String
    var username: String
    var savePassword: Bool = true
    var lastMountPath: String?

    var displayName: String {
        let n = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !n.isEmpty { return n }
        let share = sharePath.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        return share.isEmpty ? host : "\(host)/\(share)"
    }

    var displayAddress: String {
        buildURL(includeUsername: false)?.absoluteString ?? "\(proto.rawValue)://\(host)"
    }

    /// 构造标准 SMB / WebDAV URL（可选注入用户名用于 NetFS 挂载；密码始终通过 NetFS 参数传递而不拼入明文展示地址）
    func buildURL(includeUsername: Bool = false) -> URL? {
        let rawHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawHost.isEmpty else { return nil }
        // 若用户直接粘贴了带协议头的完整地址，自动剥离重复协议头
        var cleanHost = rawHost
        for prefix in ["smb://", "https://", "http://"] {
            if cleanHost.lowercased().hasPrefix(prefix) {
                cleanHost = String(cleanHost.dropFirst(prefix.count))
                break
            }
        }
        var extraPath = ""
        if let slash = cleanHost.firstIndex(of: "/") {
            extraPath = String(cleanHost[slash...])
            cleanHost = String(cleanHost[..<slash])
        }
        var comps = URLComponents()
        comps.scheme = proto.rawValue
        comps.host = cleanHost
        if let p = port, p > 0, p != proto.defaultPort {
            comps.port = p
        }
        let user = username.trimmingCharacters(in: .whitespacesAndNewlines)
        if includeUsername, !user.isEmpty {
            comps.user = user
        }
        let trimmedShare = sharePath.trimmingCharacters(in: .whitespacesAndNewlines)
        let combinedPath: String
        if !trimmedShare.isEmpty {
            combinedPath = trimmedShare.hasPrefix("/") ? trimmedShare : "/" + trimmedShare
        } else {
            combinedPath = extraPath
        }
        if !combinedPath.isEmpty {
            comps.path = combinedPath
        }
        return comps.url
    }

    /// 匹配当前已挂载卷（纯字符串 / 卷 remount URL 比较，不触发网络 IO）
    func matchedVolume(in volumes: [VolumeInfo]) -> VolumeInfo? {
        if let lp = lastMountPath, !lp.isEmpty {
            if let hit = volumes.first(where: { $0.url.standardizedFileURL.path == lp }) {
                return hit
            }
        }
        let targetHost = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !targetHost.isEmpty else { return nil }
        let targetShare = sharePath.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).lowercased()
        for v in volumes where v.url.path.hasPrefix("/Volumes/") {
            if let remount = (try? v.url.resourceValues(forKeys: [.volumeURLForRemountingKey]))?.volumeURLForRemounting {
                let rHost = (remount.host ?? "").lowercased()
                let rPath = remount.path.trimmingCharacters(in: CharacterSet(charactersIn: "/ ")).lowercased()
                if rHost == targetHost && (targetShare.isEmpty || rPath == targetShare || rPath.hasPrefix(targetShare + "/")) {
                    return v
                }
            }
        }
        return nil
    }
}

// MARK: - macOS 系统钥匙串凭据管理（零明文落盘）

enum NetworkKeychain {
    static let service = "com.yost.filebutler.network"

    @discardableResult
    static func savePassword(_ password: String, for serverID: UUID) -> OSStatus {
        let account = serverID.uuidString
        guard let data = password.data(using: .utf8) else { return errSecParam }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attrs: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlock
        ]
        let status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var add = query
            add[kSecValueData as String] = data
            add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            return SecItemAdd(add as CFDictionary, nil)
        }
        return status
    }

    static func loadPassword(for serverID: UUID) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: serverID.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    @discardableResult
    static func deletePassword(for serverID: UUID) -> OSStatus {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: serverID.uuidString
        ]
        return SecItemDelete(query as CFDictionary)
    }
}

// MARK: - 原生 NetFS 挂载引擎

enum NetworkVolumeEngine {
    /// 后台同步调用系统原生 NetFSMountURLSync 挂载 SMB / WebDAV，返回挂载后的本地目录 URL
    static func mount(server: NetworkServer, password: String?) -> Result<URL, FBError> {
        guard let url = server.buildURL(includeUsername: false) else {
            return .failure(FBError("服务器地址格式无效，请检查主机名与路径。"))
        }
        let user = server.username.trimmingCharacters(in: .whitespacesAndNewlines)
        let openOpts: NSMutableDictionary = [
            kNetFSAllowSubMountsKey: true
        ]
        if user.isEmpty {
            openOpts[kNetFSUseGuestKey] = true
        }
        let mountOpts: NSMutableDictionary = [
            kNetFSMountAtMountDirKey: false
        ]
        var mountPoints: Unmanaged<CFArray>?
        let status = NetFSMountURLSync(
            url as CFURL,
            nil,
            user.isEmpty ? nil : user as CFString,
            (password?.isEmpty == false) ? password! as CFString : nil,
            openOpts as CFMutableDictionary,
            mountOpts as CFMutableDictionary,
            &mountPoints
        )
        if status == 0, let arr = mountPoints?.takeRetainedValue() as? [String], let first = arr.first, !first.isEmpty {
            return .success(URL(fileURLWithPath: first).standardizedFileURL)
        }
        let msg: String
        switch status {
        case Int32(EAUTH), -6600: msg = "身份验证失败，请检查用户名与密码。"
        case Int32(ENOTCONN), Int32(EHOSTUNREACH), Int32(ENETUNREACH): msg = "无法连接到服务器，请确认网络连通与主机地址。"
        case Int32(ETIMEDOUT): msg = "连接服务器超时。"
        case Int32(ENOENT): msg = "找不到指定的共享目录，请检查共享路径。"
        case Int32(ECANCELED): msg = "已取消连接。"
        default: msg = "挂载失败（错误码 \(status)）。"
        }
        return .failure(FBError(msg))
    }
}

// MARK: - 网络卷管理弹窗（⇧⌘K）

struct NetworkVolumesSheet: View {
    @EnvironmentObject var app: AppState
    @Environment(\.dismiss) var dismiss

    @State private var selectedID: UUID?
    @State private var name = ""
    @State private var proto: NetworkProtocol = .smb
    @State private var host = ""
    @State private var portText = ""
    @State private var sharePath = ""
    @State private var username = ""
    @State private var password = ""
    @State private var savePassword = true
    @State private var connectingID: UUID?
    @State private var quickConnecting = false
    @State private var statusMessage: String?
    @State private var statusIsError = false

    private var isEditingExisting: Bool { selectedID != nil }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()
            HSplitView {
                serverListPane
                    .frame(minWidth: 250, idealWidth: 270, maxWidth: 320)
                editorPane
                    .frame(minWidth: 380)
            }
            Divider()
            footerBar
        }
        .frame(width: 720, height: 470)
        .onAppear {
            if let first = app.networkServers.first {
                loadIntoForm(first)
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "externaldrive.connected.to.line.below")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(accentGrad)
            VStack(alignment: .leading, spacing: 2) {
                Text("网络卷连接管理").font(.system(size: 14, weight: .semibold))
                Text("支持 SMB 与 WebDAV · 密码仅存于 macOS 系统钥匙串，不落盘明文")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            Button("新增服务器") { resetFormForNew() }.controlSize(.small)
            Button("关闭") { dismiss() }.keyboardShortcut(.cancelAction)
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
    }

    private var serverListPane: some View {
        VStack(spacing: 0) {
            if app.networkServers.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "network").font(.system(size: 28)).foregroundStyle(.tertiary)
                    Text("还没有保存的网络服务器").font(.callout).foregroundStyle(.secondary)
                    Text("在右侧填写 NAS / SMB 或 WebDAV 地址即可一键连接并收藏")
                        .font(.caption).foregroundStyle(.tertiary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(app.networkServers, selection: $selectedID) { srv in
                    let mounted = srv.matchedVolume(in: app.volumes)
                    HStack(spacing: 8) {
                        Circle()
                            .fill(mounted != nil ? Color.green : Color.secondary.opacity(0.3))
                            .frame(width: 7, height: 7)
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 5) {
                                Text(srv.displayName)
                                    .font(.system(size: 12.5, weight: .medium))
                                    .lineLimit(1).truncationMode(.middle)
                                Text(srv.proto.shortBadge)
                                    .font(.system(size: 9, weight: .semibold))
                                    .padding(.horizontal, 4).padding(.vertical, 1)
                                    .background(Capsule().fill(accentA.opacity(0.14)))
                                    .foregroundStyle(accentA)
                            }
                            Text(mounted != nil ? "已挂载 · \(mounted!.url.lastPathComponent)" : srv.displayAddress)
                                .font(.caption2).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                        }
                        Spacer(minLength: 4)
                        if connectingID == srv.id {
                            ProgressView().controlSize(.small)
                        } else if let vol = mounted {
                            Button {
                                app.go(vol.url)
                                dismiss()
                            } label: {
                                Image(systemName: "folder.fill").font(.system(size: 11))
                            }
                            .buttonStyle(.borderless).help("打开已挂载卷")
                            Button {
                                app.ejectVolume(vol)
                            } label: {
                                Image(systemName: "eject.fill").font(.system(size: 10)).foregroundStyle(.secondary)
                            }
                            .buttonStyle(.borderless).help("卸载网络卷")
                        } else {
                            Button {
                                connectServer(srv)
                            } label: {
                                Image(systemName: "bolt.horizontal.circle").font(.system(size: 13))
                            }
                            .buttonStyle(.borderless).help("挂载并打开")
                        }
                    }
                    .padding(.vertical, 3)
                    .tag(srv.id)
                    .contentShape(Rectangle())
                    .onTapGesture { loadIntoForm(srv) }
                    .onTapGesture(count: 2) {
                        if let vol = mounted { app.go(vol.url); dismiss() }
                        else { connectServer(srv) }
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private var editorPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(isEditingExisting ? "编辑服务器配置" : "新建网络服务器")
                .font(.system(size: 13, weight: .semibold))

            Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow {
                    Text("名称").font(.caption).foregroundStyle(.secondary).frame(width: 64, alignment: .trailing)
                    TextField("如：家里 NAS / 公司共享（选填）", text: $name).textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("协议").font(.caption).foregroundStyle(.secondary).frame(width: 64, alignment: .trailing)
                    Picker("", selection: $proto) {
                        ForEach(NetworkProtocol.allCases) { p in Text(p.title).tag(p) }
                    }
                    .labelsHidden().pickerStyle(.segmented)
                }
                GridRow {
                    Text("主机地址").font(.caption).foregroundStyle(.secondary).frame(width: 64, alignment: .trailing)
                    HStack(spacing: 8) {
                        TextField("192.168.1.10 或 nas.local", text: $host).textFieldStyle(.roundedBorder)
                        TextField("端口(\(proto.defaultPort))", text: $portText)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 88)
                    }
                }
                GridRow {
                    Text("共享路径").font(.caption).foregroundStyle(.secondary).frame(width: 64, alignment: .trailing)
                    TextField("如：media 或 /dav/files（选填）", text: $sharePath).textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("用户名").font(.caption).foregroundStyle(.secondary).frame(width: 64, alignment: .trailing)
                    TextField("留空将以访客身份连接", text: $username).textFieldStyle(.roundedBorder)
                }
                GridRow {
                    Text("密码").font(.caption).foregroundStyle(.secondary).frame(width: 64, alignment: .trailing)
                    SecureField("将安全保存到 macOS 钥匙串", text: $password).textFieldStyle(.roundedBorder)
                }
            }

            HStack {
                Spacer().frame(width: 74)
                Toggle("将密码保存到 macOS 系统钥匙串", isOn: $savePassword)
                    .font(.caption)
            }

            if let msg = statusMessage {
                HStack(spacing: 6) {
                    Image(systemName: statusIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(statusIsError ? Color.orange : Color.green)
                    Text(msg).font(.caption).foregroundStyle(statusIsError ? Color.orange : .secondary)
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05)))
            }

            Spacer()

            HStack(spacing: 8) {
                if let id = selectedID, let existing = app.networkServers.first(where: { $0.id == id }) {
                    Button("删除收藏", role: .destructive) {
                        app.removeNetworkServer(existing)
                        resetFormForNew()
                    }
                    .controlSize(.small)
                }
                Spacer()
                Button("仅保存配置") { saveCurrentForm() }
                    .disabled(host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button(quickConnecting ? "正在挂载…" : "保存并挂载") {
                    if let saved = saveCurrentForm() {
                        connectServer(saved, explicitPassword: password)
                    }
                }
                .buttonStyle(.borderedProminent).tint(accentA)
                .disabled(host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || quickConnecting)
            }
        }
        .padding(16)
    }

    private var footerBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.shield").font(.caption).foregroundStyle(.secondary)
            Text("断线保护：若网络卷意外断开，标签页会自动释放监听并安全回退，避免主界面卡死。")
                .font(.caption2).foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 16).frame(height: 30)
    }

    private func loadIntoForm(_ srv: NetworkServer) {
        selectedID = srv.id
        name = srv.name
        proto = srv.proto
        host = srv.host
        portText = srv.port.map(String.init) ?? ""
        sharePath = srv.sharePath
        username = srv.username
        savePassword = srv.savePassword
        password = srv.savePassword ? (NetworkKeychain.loadPassword(for: srv.id) ?? "") : ""
        statusMessage = nil
    }

    private func resetFormForNew() {
        selectedID = nil
        name = ""
        proto = .smb
        host = ""
        portText = ""
        sharePath = ""
        username = ""
        password = ""
        savePassword = true
        statusMessage = nil
    }

    @discardableResult
    private func saveCurrentForm() -> NetworkServer? {
        let h = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty else { return nil }
        let portNum = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines))
        let existing = selectedID.flatMap { id in app.networkServers.first(where: { $0.id == id }) }
        var srv = NetworkServer(
            id: existing?.id ?? UUID(),
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            proto: proto,
            host: h,
            port: (portNum != nil && portNum! > 0) ? portNum : nil,
            sharePath: sharePath.trimmingCharacters(in: .whitespacesAndNewlines),
            username: username.trimmingCharacters(in: .whitespacesAndNewlines),
            savePassword: savePassword,
            lastMountPath: existing?.lastMountPath
        )
        if srv.buildURL() == nil {
            statusIsError = true
            statusMessage = "主机地址或路径格式无效。"
            return nil
        }
        app.saveNetworkServer(srv, password: savePassword ? password : nil)
        selectedID = srv.id
        statusIsError = false
        statusMessage = "已保存「\(srv.displayName)」。"
        return srv
    }

    private func connectServer(_ srv: NetworkServer, explicitPassword: String? = nil) {
        if let vol = srv.matchedVolume(in: app.volumes) {
            app.go(vol.url)
            dismiss()
            return
        }
        connectingID = srv.id
        quickConnecting = true
        statusIsError = false
        statusMessage = "正在通过系统 NetFS 挂载 \(srv.displayName)…"
        let pwd = explicitPassword ?? (srv.savePassword ? NetworkKeychain.loadPassword(for: srv.id) : nil)
        app.mountNetworkServer(srv, password: pwd) { result in
            connectingID = nil
            quickConnecting = false
            switch result {
            case .success(let mountURL):
                statusIsError = false
                statusMessage = "已挂载到 \(mountURL.path)"
                dismiss()
            case .failure(let err):
                statusIsError = true
                statusMessage = err.localizedDescription
            }
        }
    }
}
