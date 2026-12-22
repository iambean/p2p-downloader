import AppKit
import CoreImage
import P2PCore
import SwiftUI

struct MoraDriveAccountSettings: View {
    struct Connection {
        let configured: Bool
        let connected: Bool
        let hasSession: Bool
        let reconnect: Bool
        let email: String?

        init(_ value: [String: Any]) {
            configured = value["configured"] as? Bool == true
            connected = value["connected"] as? Bool == true
            hasSession = value["hasSession"] as? Bool == true || connected
            reconnect = value["reconnect"] as? Bool == true
            email = value["email"] as? String
        }
    }

    enum Action { case connect, configure, signOut }

    struct Editor {
        var connection: Connection?
        var action: Action?
        var error: String?
    }

    @Binding var editor: Editor
    let l: L10n
    let demo: Bool
    let presentation: Int?

    var body: some View {
        MoraPreferenceGroup("Google Drive") {
            if let connection = editor.connection {
                Text(connection.email ?? l.text(connection.connected ? "已连接" : "未连接"))
                if connection.reconnect {
                    Text(l.text("Google Drive 登录已失效，请重新连接。")).foregroundStyle(MoraStyle.muted)
                }
                if editor.action == .connect {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(l.text("在浏览器中完成 Google 授权。")).foregroundStyle(MoraStyle.muted)
                        Spacer()
                        Button(l.text("取消")) { FrameCloudDrive.shared.cancelSignIn() }
                            .buttonStyle(MoraButtonStyle())
                    }
                } else {
                    HStack {
                        if !connection.connected {
                            if connection.configured {
                                Button(l.text(connection.reconnect ? "重新连接 Google Drive" : "连接 Google Drive")) {
                                    Task { await perform(.connect) }
                                }
                            } else {
                                Button(l.text("导入桌面 OAuth 配置…")) { Task { await perform(.configure) } }
                            }
                        }
                        if connection.hasSession {
                            Button(l.text("退出登录")) { Task { await perform(.signOut) } }
                        }
                    }
                    .buttonStyle(MoraButtonStyle())
                    .disabled(editor.action != nil || demo)
                }
            } else {
                ProgressView().controlSize(.small)
            }
            if let error = editor.error { Text(error).foregroundStyle(MoraStyle.coral) }
        }
        .task(id: presentation) {
            guard presentation != nil, editor.action == nil else { return }
            editor.connection = Connection(demo ? ["configured": true] : FrameCloudDrive.shared.status())
        }
    }

    @MainActor private func perform(_ action: Action) async {
        guard !demo, editor.action == nil else { return }
        editor.action = action
        editor.error = nil
        defer { editor.action = nil }
        do {
            let drive = FrameCloudDrive.shared
            let value: [String: Any]
            switch action {
            case .connect: value = try await drive.signIn()
            case .configure: value = try await drive.configure()
            case .signOut: value = try await drive.signOut()
            }
            editor.connection = Connection(value)
            FrameLibraryWindowManager.shared.cloudAccountChanged()
        } catch FrameCloudDrive.Failure.cancelled {
            editor.connection = Connection(FrameCloudDrive.shared.status())
        } catch {
            editor.connection = Connection(FrameCloudDrive.shared.status())
            editor.error = l.text(error.localizedDescription)
        }
    }
}

struct MoraSharingSettings: View {
    struct Status {
        let running: Bool
        let serverRunning: Bool
        let address: String?
        let localAddress: String?
        let privateLink: String?
        let qr: CGImage?

        init(_ value: [String: Any]) throws {
            guard let running = value["running"] as? Bool else {
                throw FrameArchive.Failure(detail: "无法读取共享状态")
            }
            self.running = running
            serverRunning = value["server_running"] as? Bool ?? running
            address = running ? value["address"] as? String : nil
            localAddress = serverRunning ? value["local_url"] as? String : nil
            privateLink = running ? (value["url"] as? String ?? value["share_url"] as? String) : nil
            qr = privateLink.flatMap(Self.makeQR)
        }

        private static let context = CIContext()

        private static func makeQR(_ link: String) -> CGImage? {
            let filter = CIFilter(name: "CIQRCodeGenerator")
            filter?.setValue(Data(link.utf8), forKey: "inputMessage")
            guard let output = filter?.outputImage else { return nil }
            return context.createCGImage(output, from: output.extent)
        }
    }

    enum Action: String {
        case status, start, stop, copy, openWebsite

        var command: String {
            self == .start || self == .stop ? rawValue : "status"
        }
    }

    struct Editor {
        var status: Status?
        var action: Action?
        var error: String?
        var copied = false
        var revision = 0
    }

    @Binding var editor: Editor
    let l: L10n
    let demo: Bool
    let presentation: Int?

    var body: some View {
        MoraPreferenceGroup(l.text("局域网共享")) {
            #if !PLAYERQA
            Text(l.text("同一局域网内，持有私密链接的设备可以浏览和播放已收录的媒体。"))
                .foregroundStyle(MoraStyle.muted)
            #else
            Text("隔离版仅提供本机预览。关闭后私密链接立即失效。").foregroundStyle(MoraStyle.muted)
            #endif
            if let status = editor.status {
                Text(l.text(status.running ? "正在共享此 Mac 的片库" : status.serverRunning
                            ? "Frame 正在本机运行，局域网共享已关闭" : "共享已关闭"))
                    .fontWeight(.medium)
                HStack(spacing: 8) {
                    Button(l.text(status.running ? "停止共享" : "开启共享")) {
                        Task { await perform(status.running ? .stop : .start) }
                    }
                    .buttonStyle(MoraButtonStyle(prominent: !status.running))
                    if status.serverRunning {
                        Button(l.text("打开 Frame 网页")) { Task { await perform(.openWebsite) } }
                            .buttonStyle(MoraButtonStyle())
                    }
                    if status.privateLink != nil {
                        Button(l.text("复制私密链接")) { Task { await perform(.copy) } }
                            .buttonStyle(MoraButtonStyle())
                    }
                    if editor.action != nil { ProgressView().controlSize(.small) }
                }
                .disabled(editor.action != nil || demo)
                addresses(status)
            } else if editor.error == nil {
                ProgressView(l.text("正在读取状态…")).controlSize(.small)
            } else {
                Button(l.text("重试")) { Task { await perform(.status) } }
                    .buttonStyle(MoraButtonStyle())
                    .disabled(editor.action != nil)
            }
            if editor.copied { Text(l.text("已复制私密链接")).foregroundStyle(MoraStyle.muted) }
            if let error = editor.error { Text(error).foregroundStyle(MoraStyle.coral) }
        }
        .task(id: presentation) {
            guard presentation != nil else { return }
            while !Task.isCancelled {
                await readStatus()
                do { try await Task.sleep(nanoseconds: 8_000_000_000) }
                catch { return }
            }
        }
    }

    private func addresses(_ status: Status) -> some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 12) {
                if let address = status.address { addressRow(l.text("局域网地址"), address) }
                if let address = status.localAddress { addressRow(l.text("本机地址"), address) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if let qr = status.qr {
                Image(decorative: qr, scale: 1)
                    .interpolation(.none).resizable().scaledToFit()
                    .frame(width: 106, height: 106)
                    .padding(8).background(Color.white)
                    .accessibilityLabel(l.text("手机扫码打开片库"))
            }
        }
    }

    private func addressRow(_ title: String, _ address: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title).font(.caption).foregroundStyle(MoraStyle.muted)
            Text(address).font(.system(.caption, design: .monospaced)).lineLimit(2)
                .truncationMode(.middle)
        }
    }

    @MainActor private func perform(_ action: Action) async {
        guard editor.action == nil else { return }
        editor.revision += 1
        editor.action = action
        editor.error = nil
        editor.copied = false
        defer { editor.action = nil }
        do {
            let status = try await requestStatus(action)
            editor.status = status
            switch action {
            case .copy:
                guard let link = status.privateLink else {
                    throw FrameArchive.Failure(detail: "当前没有可复制的局域网私密链接。")
                }
                NSPasteboard.general.clearContents()
                editor.copied = NSPasteboard.general.setString(link, forType: .string)
            case .openWebsite:
                guard let address = status.localAddress, let url = URL(string: address),
                      url.scheme == "http", (url.host == "127.0.0.1" || (address==status.privateLink && url.host.map{ $0+":"+String(url.port ?? 0)==status.address }==true)), url.port != nil,
                      NSWorkspace.shared.open(url) else {
                    throw FrameArchive.Failure(detail: "无法打开 Frame 网页。请检查服务状态。")
                }
            case .status, .start, .stop: break
            }
        } catch {
            editor.error = l.text(error.localizedDescription)
        }
    }

    @MainActor private func readStatus() async {
        guard editor.action == nil else { return }
        let revision = editor.revision
        do {
            let next = try await requestStatus(.status)
            guard !Task.isCancelled, editor.revision == revision else { return }
            if editor.status == nil { editor.error = nil }
            editor.status = next
        } catch {
            guard !Task.isCancelled, editor.revision == revision, editor.status == nil else { return }
            editor.error = l.text(error.localizedDescription)
        }
    }

    @MainActor private func requestStatus(_ action: Action) async throws -> Status {
        if demo { return try Status(["running": false, "server_running": false]) }
        return try Status(await FrameCommand.request(action.command))
    }
}
