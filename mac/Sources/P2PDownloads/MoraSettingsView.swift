import AppKit
import P2PCore
import SwiftUI

enum MoraSettingsPane: String, CaseIterable {
    case general, library, downloads, accounts, sharing

    var title: String {
        switch self {
        case .general: "通用"
        case .library: "片库"
        case .downloads: "下载"
        case .accounts: "账号"
        case .sharing: "共享"
        }
    }

    var icon: String {
        switch self {
        case .general: "gearshape"
        case .library: "books.vertical"
        case .downloads: "arrow.down.to.line"
        case .accounts: "person.crop.circle"
        case .sharing: "network"
        }
    }
}

@MainActor
final class MoraSettingsNavigation: ObservableObject {
    @Published var pane: MoraSettingsPane = .general
    @Published var showsAI = false
    @Published var presentation: Int?
    private var openCount = 0

    func didOpen() {
        openCount += 1
        presentation = openCount
    }
}

struct MoraSettingsView: View {
    @ObservedObject var model: AppModel
    @ObservedObject var navigation: MoraSettingsNavigation
    let setWindowTitle: (String) -> Void
    @AppStorage(SlideshowEffect.preferenceKey) private var slideshowEffect = SlideshowEffect.defaultPreference
    @State private var googleDrive = MoraDriveAccountSettings.Editor()
    @State private var sharing = MoraSharingSettings.Editor()
    @State private var showVersions=false
    private func route(_ panel:String){
        NSApp.windows.first{$0.identifier?.rawValue=="MoraSettings"}?.orderOut(nil)
        model.frame.panel(panel)
    }
    @State private var transferError: String?
    @State private var youtubeError: String?
    private var l: L10n { model.l }

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(MoraStyle.rule).frame(width: 1)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) { content }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24).padding(.vertical, 18)
            }
            .id(navigation.pane)
        }
        .frame(minWidth: 650, minHeight: 410)
        .background(MoraStyle.ink)
        .foregroundStyle(MoraStyle.paper)
        .tint(MoraStyle.coral)
        .labeledContentStyle(MoraPreferenceRowStyle())
        .sheet(isPresented:$showVersions){ArchiveVersions(model:model)}
        .onChange(of: l.language) { _ in setWindowTitle(l.text("Mora 设置")) }
    }

    private var sidebar: some View {
        VStack(spacing: 5) {
            ForEach(MoraSettingsPane.allCases, id: \.self) { pane in
                let selected = navigation.pane == pane
                Button {
                    navigation.pane = pane
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: pane.icon).frame(width: 18)
                        Text(pane == .downloads && l.language == .english ? "Downloads" : l.text(pane.title))
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 13, weight: selected ? .semibold : .medium))
                    .padding(.horizontal, 9).frame(height: 34)
                    .contentShape(Rectangle())
                    .foregroundStyle(selected ? MoraStyle.coral : MoraStyle.paper)
                    .background(selected ? MoraStyle.coral.opacity(0.13) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .frame(width: 138)
        .background(MoraStyle.island)
    }

    @ViewBuilder private var content: some View {
        switch navigation.pane {
        case .general: general
        case .library: library
        case .downloads: downloads
        case .accounts: accounts
        case .sharing:
            MoraPreferenceGroup("多盘资料") {
                Text("收藏和分类只同步到已选择参与的磁盘。换机时可先从现有清单预演恢复。").font(.callout)
                HStack {
                    Button("管理存储位置"){route("diskButton")}
                    Button("换机与恢复"){route("recoverLibrary")}
                }.disabled(model.archiveStatus.frozen)
            }
            MoraSharingSettings(editor: $sharing, l: l, demo: model.demo, presentation: navigation.presentation)
        }
    }

    private var general: some View {
        VStack(alignment: .leading, spacing: 16) {
            MoraPreferenceGroup(l.text("语言")) {
                MoraPreferencePicker(l.text("界面语言"), selection: Binding(get: { model.language }, set: model.setLanguage)) {
                    Text(l.text("跟随系统")).tag(AppLanguage.system)
                    Text("简体中文").tag(AppLanguage.chinese)
                    Text("English").tag(AppLanguage.english)
                }
                Text(l.text("系统对话框将在下次启动时使用所选语言。"))
                    .font(.caption).foregroundStyle(MoraStyle.muted)
            }
            #if !PLAYERQA
            MoraUpdateSettings(updater:model.updater,l:l)
            #endif
            MoraPreferenceGroup(FrameProfile.version) {
                #if !PLAYERQA
                Text("Frame V2 · 本机片库").foregroundStyle(MoraStyle.muted)
                #else
                Text("隔离试用 · 独立片库、账号和下载队列。不会修改已安装的 Mora。")
                    .foregroundStyle(MoraStyle.muted)
                #endif
                Button("片库版本与回退…"){showVersions=true}
            }
        }
    }

    private var library: some View {
        VStack(alignment: .leading, spacing: 16) {
            MoraPreferenceGroup(l.text("封面与图片")) {
                LabeledContent(l.text("封面模糊强度")) {
                    Slider(value: Binding(get: { Double(model.coverBlur.radius) },
                                          set: { model.setCoverBlurRadius(Int($0.rounded())) }),
                           in: Double(CoverBlurSettings.range.lowerBound)...Double(CoverBlurSettings.range.upperBound), step: 1)
                    .frame(width: 150)
                    .accessibilityLabel(l.text("封面模糊强度"))
                    .accessibilityValue("\(model.coverBlur.radius) px")
                    Text("\(model.coverBlur.radius) px")
                        .monospacedDigit().frame(width: 40, alignment: .trailing)
                        .accessibilityHidden(true)
                }
                Divider()
                MoraPreferencePicker(l.text("幻灯片切换效果"), selection: $slideshowEffect) {
                    ForEach(SlideshowEffect.preferences, id: \.self) { option in
                        Text(l.text(option)).tag(option)
                    }
                }
            }
            MoraPreferenceGroup("Frame V2") {
                Toggle("模糊封面",isOn:Binding(get:{model.coverBlur.enabled},set:model.setCoverBlurEnabled))
                HStack {
                    Button("片源管理…"){route("diskButton")}
                    Button("AI 服务与授权…"){route("aiButton")}
                    Button("片库版本…"){showVersions=true}
                }.buttonStyle(MoraButtonStyle()).disabled(model.archiveStatus.frozen)
                Text("扫描和播放可离线使用。AI 需单独启用，图像、字幕和转录逐批确认。")
                    .font(.caption).foregroundStyle(MoraStyle.muted)
            }
        }
    }

    private func downloadPathLabel(_ path:String)->String {
        return model.visibleText(path.isEmpty ? model.defaultDownloadPath : path)
    }

    private var downloads: some View {
        let path = model.directoryMode == .fixed ? model.fixedDirectory : model.recentDirectory
        let transfers = model.snapshot.transferSettings
        return VStack(alignment: .leading, spacing: 16) {
            MoraPreferenceGroup(l.text("保存位置")) {
                MoraPreferencePicker(l.text("默认下载位置"), selection: Binding(
                    get: { model.directoryMode }, set: model.setDirectoryMode
                ), width: 230) {
                    Text(l.text("跟随最近一次下载目录")).tag(DownloadDirectoryMode.recent)
                    Text(l.text("固定下载目录")).tag(DownloadDirectoryMode.fixed)
                }
                HStack(spacing: 12) {
                    Text(downloadPathLabel(path))
                        .foregroundStyle(MoraStyle.muted)
                        .lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 0)
                    if model.directoryMode == .fixed {
                        Button(l.text("选择固定目录…")) { model.chooseFixedDirectory() }
                            .buttonStyle(MoraButtonStyle())
                    }
                }
            }
            MoraPreferenceGroup(l.text("并发与连接")) {
                MoraPreferencePicker(l.text("同时下载文件数"), selection: Binding(
                    get: { transfers?["max_concurrent"] ?? 2 },
                    set: { model.configureTransfers(maxConcurrent: $0) { transferError = $0 } }
                ), width: 125) {
                    ForEach([1, 2, 4, 8], id: \.self) { count in
                        Text(count == 1 ? l.text("1 个文件") : l.format("%d 个文件", count)).tag(count)
                    }
                }
                .disabled(model.isBusy || (!model.demo && model.lastUpdated == nil))
                Divider()
                MoraPreferencePicker(l.text("单文件 HTTP 连接数"), selection: Binding(
                    get: { transfers?["http_connections"] ?? 4 },
                    set: { model.configureTransfers(httpConnections: $0) { transferError = $0 } }
                ), width: 125) {
                    ForEach([1, 2, 4, 8, 16], id: \.self) { count in
                        Text(count == 1 ? l.text("1 个连接") : l.format("%d 个连接", count)).tag(count)
                    }
                }
                .disabled(model.isBusy || (!model.demo && model.lastUpdated == nil))
                Text(l.text("YouTube 队列和 HTTP/BT 队列各自使用此并发上限。"))
                    .font(.caption).foregroundStyle(MoraStyle.muted)
                Text(l.text("连接数对新的 HTTP 任务和重试任务生效。"))
                    .font(.caption).foregroundStyle(MoraStyle.muted)
                if let transferError {
                    Text(l.text(model.visibleText(transferError))).foregroundStyle(MoraStyle.coral)
                }
            }
            MoraPreferenceGroup(l.text("隐私")) {
                Toggle(l.text("隐藏文件名"), isOn: $model.hidesFileNames).toggleStyle(.switch)
            }
        }
    }

    private var accounts: some View {
        VStack(alignment: .leading, spacing: 16) {
            MoraDriveAccountSettings(editor: $googleDrive, l: l, demo: model.demo, presentation: navigation.presentation)
            MoraPreferenceGroup("YouTube") {
                Text(l.text(model.youtubeSessionEnabled
                           ? "YouTube 默认匿名，要求验证时使用已保存的会话"
                           : "YouTube 默认匿名，尚未启用登录会话"))
                    .foregroundStyle(MoraStyle.muted)
                HStack {
                    Button(l.text("在 Mora 中验证")) { model.startYouTubeLogin() }
                    if model.youtubeSessionEnabled {
                        Button(l.text("退出 Mora 中的 YouTube 登录")) {
                            model.stopYouTubeLogin { youtubeError = $0 }
                        }
                    }
                }
                .buttonStyle(MoraButtonStyle()).disabled(model.isBusy)
                if let youtubeError {
                    Text(l.text(model.visibleText(youtubeError))).foregroundStyle(MoraStyle.coral)
                }
            }
        }
    }
}

private struct MoraPreferenceRowStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 9) {
            configuration.label
            Spacer(minLength: 12)
            configuration.content
        }
    }
}

struct MoraPreferencePicker<Value: Hashable, Options: View>: View {
    let title: String
    @Binding var selection: Value
    let width: CGFloat
    let options: Options

    init(_ title: String, selection: Binding<Value>, width: CGFloat = 168, @ViewBuilder options: () -> Options) {
        self.title = title
        _selection = selection
        self.width = width
        self.options = options()
    }

    var body: some View {
        LabeledContent(title) {
            Picker(title, selection: $selection) { options }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(width: width)
        }
    }
}

struct MoraPreferenceGroup<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(title).font(.system(size: 12, weight: .semibold))
                .foregroundStyle(MoraStyle.coral).accessibilityAddTraits(.isHeader)
            content
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(MoraStyle.island, in: RoundedRectangle(cornerRadius: 8))
    }
}
