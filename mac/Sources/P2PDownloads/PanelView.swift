import AppKit
import SwiftUI
import P2PCore

enum MoraStyle {
    static let ink = Color(red: 0.141, green: 0.125, blue: 0.153)
    static let paper = Color(red: 0.965, green: 0.935, blue: 0.898)
    static let coral = Color(red: 0.88, green: 0.56, blue: 0.53)
    static let island = Color(red: 0.19, green: 0.17, blue: 0.20)
    static let muted = Color(red: 0.70, green: 0.67, blue: 0.71)
    static let rule = paper.opacity(0.13)
}

struct MoraTheme {
    let ink: Color
    let accent: Color
    let island: Color
    let muted: Color
    let rule: Color
    var paper: Color { MoraStyle.paper }

    static let frame = Self(ink: MoraStyle.ink, accent: MoraStyle.coral, island: MoraStyle.island,
                            muted: MoraStyle.muted, rule: MoraStyle.rule)
    static let fetch = Self(ink: Color(red: 0.064, green: 0.109, blue: 0.135),
                            accent: Color(red: 0.56, green: 0.82, blue: 0.77),
                            island: Color(red: 0.104, green: 0.176, blue: 0.203),
                            muted: Color(red: 0.65, green: 0.73, blue: 0.75),
                            rule: Color(red: 0.181, green: 0.272, blue: 0.30))
}

private struct MoraThemeKey: EnvironmentKey {
    static let defaultValue = MoraTheme.frame
}

extension EnvironmentValues {
    var moraTheme: MoraTheme {
        get { self[MoraThemeKey.self] }
        set { self[MoraThemeKey.self] = newValue }
    }
}

struct MoraButtonStyle: ButtonStyle {
    @Environment(\.moraTheme) private var theme
    var prominent = false
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .medium))
            .padding(.horizontal, 11).frame(minHeight: 30)
            .foregroundStyle(prominent ? theme.ink : theme.paper)
            .background(prominent ? theme.accent : Color.clear, in: RoundedRectangle(cornerRadius: 7))
            .overlay(RoundedRectangle(cornerRadius: 7).strokeBorder(prominent ? Color.clear : theme.rule))
            .opacity(enabled ? (configuration.isPressed ? 0.75 : 1) : 0.4)
    }
}

struct PanelView: View {
    @Environment(\.moraTheme) private var theme
    @ObservedObject var model: AppModel
    let openSettings: () -> Void
    @State private var dropTargeted = false
    @FocusState private var linkFocused: Bool
    @FocusState private var addLinkFocused: Bool
    private var l: L10n { model.l }

    var body: some View {
        VStack(spacing: 0) {
            header
            entryBar.padding(.horizontal, 36).padding(.top, 10)
            filters.padding(.horizontal, 36).padding(.top, 12)
                .opacity(model.lastUpdated != nil || model.demo ? 1 : 0)
                .accessibilityHidden(model.lastUpdated == nil && !model.demo)
                .disabled(model.lastUpdated == nil && !model.demo)
            ScrollView {
                VStack(spacing: 0) {
                    if model.tasks.isEmpty && model.lastUpdated == nil && !model.demo {
                        if model.error == nil { ProgressView(l.text("正在读取任务…")).controlSize(.small) }
                    } else if model.filteredTasks.isEmpty {
                        emptyState
                    } else {
                        LazyVStack(spacing: 0) {
                            ForEach(model.filteredTasks, id: \.key) { item in
                                TaskRow(item: item, displayName: model.visibleName(item), detail: model.visibleText(item.detail), l: l, busy: model.isBusy, control: {
                                    model.perform(["action": item.controlAction, "id": item.id, "backend": item.backend])
                                }, retryArchive: {
                                    model.perform(["action": "retryFrameArchive", "id": item.id, "backend": item.backend])
                                }, play: { model.reveal(item, play: true) }, reveal: { model.reveal(item) }, remove: { model.pendingDeletion = item }, errorDetails: { model.showDiagnostic(for: item) }, switchAccount: { model.beginYouTubeAccountSwitch(for: item) })
                            }
                        }
                    }
                }.frame(maxWidth: .infinity).padding(.horizontal, 36).padding(.bottom, 18)
            }
            footer
        }
        .overlay(alignment: .top) { floatingTip }
        .frame(minWidth: 720, minHeight: 560)
        .background(theme.ink.ignoresSafeArea())
        .foregroundStyle(theme.paper)
        .tint(theme.accent)
        .preferredColorScheme(.dark)
        .alert(item: $model.actionIssue) { issue in
            Alert(title: Text(l.text(issue.title)), message: Text(model.visibleText(l.text(issue.message))),
                  dismissButton: .default(Text(l.text("好"))))
        }
        .sheet(item: $model.pendingDirectoryRecovery) { plan in
            DirectoryRecoverySheet(plan: plan, model: model).interactiveDismissDisabled(model.isBusy)
        }
        .sheet(item: $model.pendingDeletion) { item in DeleteTaskSheet(item: item, model: model) }
        .sheet(item: $model.pendingClearScope) { scope in ClearTasksSheet(scope: scope, model: model) }
        .sheet(item: $model.pendingTaskDiagnostic) { task in
            ErrorDetailsSheet(title: model.visibleName(task), detail: task.failedArchive?.error ?? task.detail,
                              diagnostic: task.diagnostic, model: model, task: task)
        }
        .sheet(isPresented: Binding(get: { model.showAdd || model.pendingYouTubePreview != nil }, set: { open in
            if !open {
                if model.pendingYouTubePreview != nil { model.cancelYouTubePreview() }
                if model.showAdd { model.cancelAdd() }
            }
        })) {
            Group {
                if model.pendingYouTubePreview != nil {
                    YouTubeConfirmationSheet(model: model)
                } else {
                    addForm.frame(width: 480)
                }
            }.interactiveDismissDisabled(model.isSubmittingDownload)
        }
        .onAppear {
            if model.demo && CommandLine.arguments.contains("--preview-drop") { dropTargeted = true }
        }
        .onDrop(of: DropSources.types, isTargeted: $dropTargeted) { model.acceptDrop($0) }
        .overlay(alignment: .top) {
            if dropTargeted {
                ZStack {
                    theme.ink.opacity(0.97)
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(theme.accent, style: StrokeStyle(lineWidth: 2, dash: [7, 5])).padding(18)
                    VStack(spacing: 8) {
                        Image(systemName: "arrow.down").font(.system(size: 24, weight: .light)).foregroundStyle(theme.accent)
                        Text(l.text(model.isSubmittingDownload ? "请等待当前操作完成" : "松开以添加下载"))
                            .font(.system(size: 17, weight: .medium))
                        Text(l.text("YouTube / X / HTTP/HTTPS · ed2k · 磁力链接 · .torrent 文件")).font(.system(size: 13))
                        Text(l.text("支持一次拖入多个项目")).font(.system(size: 12)).foregroundStyle(theme.muted)
                    }
                }.frame(height: 150).padding(.horizontal, 22).padding(.top, 202).allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder private var floatingTip: some View {
        Group {
            if let error = model.error {
                tipSurface {
                    notice(error, symbol: "exclamationmark.triangle", color: theme.accent) { model.error = nil }
                    if let diagnostic = model.errorDiagnostic {
                        DiagnosticButton(detail: error, diagnostic: diagnostic, model: model, allowYouTubeRecovery: model.hasPendingYouTubeRecovery)
                    }
                }
            } else if let issue = model.dropIssue {
                tipSurface {
                    notice(issue, symbol: "exclamationmark.triangle", color: theme.accent) { model.dropIssue = nil }
                }
            } else if model.isBusy || model.isParsingVideo {
                tipSurface {
                    ProgressView().controlSize(.small)
                    Text(l.text(model.isBusy ? model.busyMessage : "正在解析视频链接…")).lineLimit(2)
                }.allowsHitTesting(false)
            } else if let feedback = model.feedback {
                tipSurface {
                    notice(feedback, symbol: "checkmark.circle", color: theme.paper) { model.feedback = nil }
                    if let path = model.retainedFilesPath {
                        Button(l.text("查看保留的文件")) { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                            .buttonStyle(.plain).foregroundStyle(theme.accent)
                    }
                }.task(id: feedback) {
                    guard model.retainedFilesPath == nil else { return }
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    if !Task.isCancelled && model.feedback == feedback { model.feedback = nil }
                }
            } else if let migration = model.archiveMigrationNotice {
                tipSurface {
                    notice(migration, symbol: migration.hasPrefix("!") ? "exclamationmark.triangle" : "arrow.triangle.2.circlepath", color: theme.paper) {
                        model.archiveMigrationNotice = nil
                    }
                }.task(id: migration) {
                    try? await Task.sleep(nanoseconds: 8_000_000_000)
                    if !Task.isCancelled && model.archiveMigrationNotice == migration {
                        model.archiveMigrationNotice = nil
                    }
                }
            } else if (model.filter == .waiting || model.filter == .all) && model.resumableWaitingCount > 0 {
                tipSurface { queueHint }
            }
        }
        .frame(maxWidth: 500)
        .padding(.horizontal, 42).padding(.top, 6)
    }

    private func tipSurface<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 9, content: content)
            .font(.system(size: 12))
            .padding(.leading, 12).padding(.trailing, 8).padding(.vertical, 5)
            .background(theme.island, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).stroke(theme.rule).allowsHitTesting(false))
            .shadow(color: .black.opacity(0.18), radius: 6, y: 2)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(l.text("操作提示"))
    }

    private var header: some View {
        MoraMasthead(subtitle: l.text("Fetch · 下载"), artwork: .fetch)
    }

    private var entryBar: some View {
        let placeholder = l.text("粘贴 YouTube、X 或其他下载链接，或拖入种子文件")
        return HStack(spacing: 20) {
            HStack(spacing: 12) {
                Button { model.showAdd = true } label: {
                    Image(systemName: "slider.horizontal.3").font(.system(size: 15, weight: .medium))
                        .foregroundStyle(theme.muted).frame(width: 22, height: 28)
                }.buttonStyle(.plain).help(l.text("本次下载选项")).accessibilityLabel(l.text("本次下载选项"))
                TextField(placeholder, text: $model.link, prompt: Text(placeholder).foregroundColor(theme.muted))
                    .textFieldStyle(.plain).font(.system(size: 13)).focused($linkFocused)
                    .onSubmit { model.addLink() }
                    .accessibilityLabel(l.text("下载链接"))
                Button(l.text("下载")) { model.addLink() }
                    .buttonStyle(MoraButtonStyle(prominent: true))
                    .disabled(model.isBusy || model.link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.padding(.leading, 14).padding(1)
                .background(theme.island.opacity(0.55), in: RoundedRectangle(cornerRadius: 9))
                .overlay(RoundedRectangle(cornerRadius: 9).stroke(linkFocused ? theme.accent.opacity(0.65) : theme.rule))
            Button(l.text("导入种子…")) { model.importTorrent() }
                .buttonStyle(.plain).font(.system(size: 12)).fixedSize().disabled(model.isBusy)
        }
        .background {
            Button("") { model.showAdd = true }
                .keyboardShortcut("n", modifiers: .command).hidden().accessibilityHidden(true)
        }.disabled(model.isSubmittingDownload)
    }

    private var filters: some View {
        let counts = TaskCounts(model.tasks)
        let statuses = TaskFilter.allCases.filter { $0 != .all }
        return ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                filterButton(.all, counts: counts)
                ForEach(statuses, id: \.self) { filterButton($0, counts: counts) }
                Spacer(minLength: 12)
                filterActions
            }
            HStack(spacing: 12) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 0) {
                        ForEach(TaskFilter.allCases, id: \.self) { filterButton($0, counts: counts) }
                    }
                }
                filterActions
            }
        }
        .frame(height: 44)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(alignment: .bottom) { theme.rule.frame(height: 1).allowsHitTesting(false) }
        .accessibilityElement(children: .contain).accessibilityLabel(l.text("任务分类"))
    }

    private func filterButton(_ filter: TaskFilter, counts: TaskCounts) -> some View {
        let count = counts[filter]
        let label = l.format("%@，%d 个任务", l.text(filter.rawValue), count)
        return Button { model.filter = filter } label: {
            HStack(spacing: 6) {
                Text(l.text(filter.rawValue))
                Text("\(count)").font(.system(size: 11)).foregroundStyle(theme.muted)
            }
            .font(.system(size: 13))
            .fixedSize(horizontal: true, vertical: false)
            .foregroundStyle(model.filter == filter ? theme.paper : theme.muted)
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .overlay(alignment: .bottom) {
                if model.filter == filter {
                    theme.accent.frame(height: 2).padding(.horizontal, 8).allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
        }.buttonStyle(.plain)
            .accessibilityLabel(label)
            .accessibilityAddTraits(model.filter == filter ? [.isSelected] : [])
    }

    private var filterActions: some View {
        HStack(spacing: 12) {
            if model.filter == .paused {
                Button { model.resumeAllPaused() } label: {
                    Label(l.text("全部继续"), systemImage: "play.fill")
                        .font(.system(size: 12)).padding(.horizontal, 5).frame(minHeight: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain).foregroundStyle(theme.accent)
                .help(l.text("将可恢复的暂停任务加入下载队列"))
                .accessibilityLabel(l.text("全部继续"))
                .disabled(model.isBusy || model.filteredTasks.isEmpty)
            }
            Button { model.beginClear() } label: {
                Label(l.text("清除"), systemImage: "eraser")
                    .font(.system(size: 12))
            }.buttonStyle(.plain)
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(model.tasks.isEmpty ? theme.muted.opacity(0.45) : theme.muted)
                .help(l.text("清除任务记录"))
                .accessibilityLabel(l.text("清除任务记录"))
                .disabled(model.isBusy || model.filteredTasks.isEmpty)
            Button { model.hidesFileNames.toggle() } label: {
                Image(systemName: model.hidesFileNames ? "eye.slash" : "eye")
                    .font(.system(size: 14)).frame(width: 30, height: 30)
                    .foregroundStyle(model.hidesFileNames ? theme.accent : theme.muted)
            }.buttonStyle(.plain)
                .help(l.text(model.hidesFileNames ? "显示文件名" : "隐藏文件名"))
                .accessibilityLabel(l.text(model.hidesFileNames ? "显示文件名" : "隐藏文件名"))
                .accessibilityValue(l.text(model.hidesFileNames ? "文件名已隐藏" : "文件名已显示"))
            Color.clear.frame(width: 12, height: 14).overlay {
                if model.isRefreshing { ProgressView().controlSize(.mini) }
            }
        }.fixedSize(horizontal: true, vertical: false)
    }

    private var addForm: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(l.text("新建下载")).font(.system(size: 18, weight: .medium, design: .serif))
            TextField(l.text("粘贴 YouTube、X、HTTP/HTTPS、ed2k 或磁力链接"), text: $model.link, axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 13)).lineLimit(2...3)
                .padding(12).overlay(RoundedRectangle(cornerRadius: 7).stroke(theme.rule))
                .focused($addLinkFocused).onSubmit { model.addLink() }.accessibilityLabel(l.text("下载链接"))
            HStack(spacing: 12) {
                Image(systemName: "folder").foregroundStyle(theme.muted)
                Text(model.output.isEmpty ? l.text("默认下载目录") : model.visibleText(model.output))
                    .lineLimit(1).truncationMode(.middle).font(.system(size: 12)).foregroundStyle(theme.muted)
                    .help(model.output.isEmpty ? l.text("首次下载使用 ~/Downloads/P2P，已有 ed2k 实例沿用原目录") : model.visibleText(model.output))
                Spacer(minLength: 0)
                Button(l.text("选择下载目录…")) { model.chooseDirectory() }.buttonStyle(.plain).font(.system(size: 12))
            }.padding(12).overlay(RoundedRectangle(cornerRadius: 7).stroke(theme.rule))
            if model.isSubmittingDownload {
                ProgressView(l.text(model.isBusy ? model.busyMessage : "正在解析视频链接…")).controlSize(.small)
            }
            if let error = model.error {
                Text(l.text(model.visibleText(error))).foregroundStyle(theme.accent)
                if let diagnostic = model.errorDiagnostic {
                    DiagnosticButton(detail: error, diagnostic: diagnostic, model: model, allowYouTubeRecovery: model.hasPendingYouTubeRecovery)
                }
            }
            HStack {
                Button(l.text("导入种子…")) { model.importTorrent() }.buttonStyle(.plain).font(.system(size: 12))
                Spacer()
                Button(l.text("取消")) { model.cancelAdd() }.buttonStyle(MoraButtonStyle()).keyboardShortcut(.cancelAction)
                Button(l.text("下载")) { model.addLink() }.buttonStyle(MoraButtonStyle(prominent: true))
                    .disabled(model.link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(20).background(theme.island.opacity(0.30), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(theme.rule))
            .disabled(model.isSubmittingDownload)
            .onAppear { addLinkFocused = true }
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "tray").font(.system(size: 30, weight: .ultraLight)).foregroundStyle(theme.muted)
            Text(l.text(model.hasTasksOutsideFilter ? "当前筛选没有任务" : "暂无下载任务"))
                .font(.system(size: 20, weight: .regular, design: .serif))
            Text(l.text(model.filter == .all || !model.hasTasksOutsideFilter
                        ? "支持 X.com、YouTube、HTTP/HTTPS、BitTorrent 和 eD2k。"
                        : "其他分类中仍有任务，可以切换查看。"))
                .font(.system(size: 12)).foregroundStyle(theme.muted)
            if model.hasTasksOutsideFilter {
                Button(l.text("查看全部任务")) { model.filter = .all }
                    .buttonStyle(MoraButtonStyle()).foregroundStyle(theme.accent)
            } else if !model.showAdd {
                Button(l.text("新建下载")) { model.showAdd = true }
                    .buttonStyle(MoraButtonStyle()).foregroundStyle(theme.accent)
            }
        }.frame(maxWidth: .infinity).padding(.vertical, 38)
    }

    private var queueHint: some View {
        Group {
            if (model.filter == .waiting || model.filter == .all) && model.resumableWaitingCount > 0 {
                HStack(spacing: 10) {
                    Label(l.format("队列尚未启动，%d 个任务等待下载。", model.resumableWaitingCount),
                          systemImage: "pause.circle")
                        .font(.system(size: 12)).foregroundStyle(theme.muted)
                    Button(l.text("继续队列")) { model.resumeWaitingQueue() }
                        .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(theme.accent)
                }
            }
        }
    }

    @State private var expandedNotice = false
    private func notice(_ text: String, symbol: String, color: Color, dismiss: @escaping () -> Void) -> some View {
        let message = l.text(model.visibleText(text))
        return HStack(spacing: 7) {
            Image(systemName: symbol).foregroundStyle(color)
            Button { expandedNotice.toggle() } label: {
                Text(message).lineLimit(2).multilineTextAlignment(.leading)
            }
            .buttonStyle(.plain).help(message)
            .popover(isPresented: $expandedNotice) {
                ViewThatFits(in: .vertical) {
                    Text(message).fixedSize(horizontal: false, vertical: true)
                    ScrollView { Text(message).frame(maxWidth: .infinity, alignment: .leading) }
                }.padding(14).frame(width: 360).frame(maxHeight: 260)
            }
            Button { expandedNotice = false; dismiss() } label: {
                Image(systemName: "xmark").font(.system(size: 11)).frame(width: 24, height: 24).contentShape(Rectangle())
            }.buttonStyle(.plain).help(l.text("关闭提示")).accessibilityLabel(l.text("关闭提示"))
        }
    }

    private var footer: some View {
        VStack(spacing: 8) {
            Rectangle().fill(theme.muted.opacity(0.18)).frame(height: 1)
            HStack(spacing: 12) {
                ForEach(model.snapshot.engines ?? []) { engine in
                    Menu {
                        Text(l.text(engine.explanation))
                        Text(l.text(model.visibleText(engine.detail)))
                        if let error = engine.error { Button(l.text("查看错误详情")) { model.error = error } }
                        if engine.available && !engine.running {
                            Button(l.format("启动 %@", engine.name)) { model.perform(["action": "start", "backend": engine.id]) }
                        }
                        if engine.running {
                            Text(l.text("停止会保存任务并中断该引擎的传输，重新启动后可继续。"))
                            Button(l.format("停止 %@", engine.name)) { model.perform(["action": "stop", "backend": engine.id]) }
                        }
                        if !engine.available { Text(l.format("请先安装 %@ 下载组件", engine.id == "ed2k" ? "aMule" : "aria2")) }
                    } label: {
                        HStack(spacing: 6) {
                            Circle().fill(engine.error != nil ? theme.accent : engine.running ? Color(red: 0.66, green: 0.79, blue: 0.65) : theme.muted)
                                .frame(width: 5, height: 5)
                            Text(engine.name + " · " + l.text(engine.title))
                        }
                    }.menuStyle(.borderlessButton).fixedSize().disabled(model.isBusy)
                        .tint(theme.muted).padding(.trailing, 10).padding(.vertical, 8)
                }
                Spacer(minLength: 4)
                Button { model.openFolder() } label: { Image(systemName: "folder") }
                    .help(l.text("文件夹")).accessibilityLabel(l.text("文件夹"))
                Button { model.refresh() } label: { Image(systemName: "arrow.clockwise") }
                    .help(l.text("刷新")).accessibilityLabel(l.text("刷新"))
                    .disabled(model.isBusy || model.isRefreshing)
                Button(action: openSettings) {
                    Label(l.text("设置"), systemImage: "gearshape").labelStyle(.iconOnly)
                }
                .help(l.text("下载设置…")).accessibilityLabel(l.text("下载设置…"))
            }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(theme.muted)
        }.padding(.horizontal, 36).padding(.bottom, 18)
    }
}

private struct YouTubeConfirmationSheet: View {
    @Environment(\.moraTheme) private var theme
    @State private var archive = YouTubeSeriesDraft()
    @State private var selectedXEntryIDs = Set<String>()
    @ObservedObject var model: AppModel
    private var l: L10n { model.l }

    private func kindTitle(_ kind: String) -> String {
        if model.pendingYouTubePreview?.isXPost == true { return l.text("X 帖子") }
        switch kind {
        case "playlist": return l.text("YouTube 播放列表")
        case "shorts": return l.text("YouTube Shorts")
        default: return l.text("YouTube 视频")
        }
    }

    private func durationTitle(_ value: Int?) -> String? {
        guard let value, value >= 0 else { return nil }
        let hours = value / 3600
        let minutes = (value % 3600) / 60
        let seconds = value % 60
        return hours > 0 ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%d:%02d", minutes, seconds)
    }

    private func confirmedPreview(_ preview: YouTubePreview) -> YouTubePreview {
        guard preview.isXPost else { return archive.confirmed(preview) }
        var result = preview
        result.entries = preview.entries.filter { selectedXEntryIDs.contains($0.id) }
        return result
    }

    var body: some View {
        if let preview = model.pendingYouTubePreview {
            confirmation(for: preview)
        }
    }

    private func confirmation(for preview: YouTubePreview) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(l.text("确认下载")).font(.system(size: 20, weight: .medium, design: .serif))
            VStack(alignment: .leading, spacing: 7) {
                Text(kindTitle(preview.kind)).font(.system(size: 12, weight: .medium)).foregroundStyle(theme.accent)
                Text(preview.title).font(.system(size: 17, weight: .medium)).lineLimit(3)
                if let channel = preview.channel, !channel.isEmpty {
                    Text(channel).font(.system(size: 12)).foregroundStyle(theme.muted)
                }
                Button { model.chooseYouTubeDirectory() } label: {
                    HStack(spacing: 10) {
                        Label(preview.destination, systemImage: "folder")
                            .foregroundStyle(theme.muted).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 0)
                        Text(l.text("更改…")).foregroundStyle(theme.accent).fixedSize()
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain).font(.system(size: 12)).disabled(model.isBusy)
                .accessibilityLabel(l.text("选择下载目录")).accessibilityValue(preview.destination)
                .help(preview.destination)
                if preview.entries.count == 1, preview.kind != "playlist", let duration = durationTitle(preview.entries.first?.duration) {
                    Label(duration, systemImage: "clock")
                        .font(.system(size: 12)).foregroundStyle(theme.muted)
                }
                if preview.playlistSource != nil {
                    Button {
                        model.previewWholePlaylist(preview)
                    } label: {
                        HStack(spacing: 7) {
                            if model.isBusy { ProgressView().controlSize(.small) }
                            Text(l.text("查看整个播放列表"))
                        }
                    }
                    .buttonStyle(.plain).foregroundStyle(theme.accent)
                    .disabled(model.isBusy)
                }
            }
            if !preview.isXPost {
                YouTubeSeriesOptions(draft: $archive, preview: preview, l: l, model: model)
            }
            if (preview.kind == "playlist" || preview.isXPost), !archive.enabled {
                if preview.isXPost {
                    Text(l.format("已选择 %d / %d 个视频", selectedXEntryIDs.count, preview.entries.count))
                        .font(.system(size: 13, weight: .medium))
                } else {
                    Text(l.format("共 %d 个视频", preview.entries.count))
                        .font(.system(size: 13, weight: .medium))
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(preview.entries) { entry in
                            HStack(alignment: .top, spacing: 10) {
                                if preview.isXPost {
                                    Toggle("", isOn: Binding(
                                        get: { selectedXEntryIDs.contains(entry.id) },
                                        set: { checked in
                                            if checked { selectedXEntryIDs.insert(entry.id) }
                                            else { selectedXEntryIDs.remove(entry.id) }
                                        }))
                                    .toggleStyle(.checkbox)
                                    .labelsHidden()
                                }
                                Text(entry.title).font(.system(size: 12)).lineLimit(2)
                                Spacer(minLength: 8)
                                if let duration = durationTitle(entry.duration) {
                                    Text(duration).font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(theme.muted)
                                }
                            }
                            .padding(.vertical, 9)
                            .overlay(alignment: .bottom) { theme.rule.frame(height: 1) }
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
            if preview.skipped > 0 {
                Text(l.format("已跳过 %d 个重复或不可用的条目。", preview.skipped))
                    .font(.system(size: 12)).foregroundStyle(theme.muted)
            }
            if model.pendingYouTubeSourceCount > 0 {
                Text(l.format("确认后还会解析 %d 个链接。", model.pendingYouTubeSourceCount))
                    .font(.system(size: 12)).foregroundStyle(theme.muted)
            }
            if let error = model.error {
                Text(l.text(model.visibleText(error)))
                    .font(.system(size: 12)).foregroundStyle(theme.accent)
                    .lineLimit(4)
                if let diagnostic = model.errorDiagnostic {
                            DiagnosticButton(detail: error, diagnostic: diagnostic, model: model, allowYouTubeRecovery: model.hasPendingYouTubeRecovery)
                        }
            }
            HStack {
                Spacer()
                Button(l.text("取消")) {
                    model.cancelYouTubePreview()
                }.buttonStyle(MoraButtonStyle()).keyboardShortcut(.cancelAction).disabled(model.isSubmittingDownload)
                Button(l.text("确认下载")) {
                    model.confirmYouTubePreview(confirmedPreview(preview))
                }.buttonStyle(MoraButtonStyle(prominent: true)).disabled(model.isSubmittingDownload || !archive.isValid(preview) || (preview.isXPost && selectedXEntryIDs.isEmpty))
            }
        }
        .padding(24)
        .frame(minWidth: 460, minHeight: 260)
        .onAppear {
            if selectedXEntryIDs.isEmpty && preview.isXPost { selectedXEntryIDs = Set(preview.entries.map(\.id)) }
        }
        .onChange(of: preview.source) { _ in
            archive = YouTubeSeriesDraft()
            selectedXEntryIDs = preview.isXPost ? Set(preview.entries.map(\.id)) : []
        }
        .background(theme.ink)
        .foregroundStyle(theme.paper)
        .preferredColorScheme(.dark)
    }
}

struct DeleteTaskSheet: View {
    @Environment(\.moraTheme) private var theme
    let item: DownloadTask
    @ObservedObject var model: AppModel
    private var l: L10n { model.l }
    @State private var options = RemovalOptions()
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Label(l.text("删除这个任务？"), systemImage: "trash").font(.system(size: 19, weight: .medium))
            Text(model.visibleName(item)).font(.system(size: 13)).foregroundStyle(theme.muted).lineLimit(3)
            if item.canTrashFiles {
                Toggle(l.text("同时删除已下载的文件"), isOn: $options.deleteFiles).toggleStyle(.checkbox).font(.system(size: 13))
            }
            Text(l.text(item.volumeOffline == true ? "下载盘未连接。只能移除记录，盘上的文件会保留。" : item.deletionMessage(deleteFiles: options.deleteFiles)))
                .font(.system(size: 12)).foregroundStyle(theme.muted).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button(l.text("取消")) { model.pendingDeletion = nil }.buttonStyle(MoraButtonStyle()).keyboardShortcut(.cancelAction)
                Button(l.text(options.deleteFiles ? "删除任务和文件" : "仅删除任务"), role: .destructive) {
                    let choice = options
                    model.pendingDeletion = nil
                    model.remove(item, options: choice)
                }.buttonStyle(MoraButtonStyle(prominent: true)).keyboardShortcut(.defaultAction).disabled(model.isBusy)
            }
        }.padding(28).frame(width: 410).foregroundStyle(theme.paper)
            .background(theme.ink).tint(theme.accent).preferredColorScheme(.dark)
            .onAppear {
                options = RemovalOptions()
                if model.demo && CommandLine.arguments.contains("--preview-delete-files") { options.deleteFiles = true }
            }
    }
}

private struct ClearTasksSheet: View {
    @Environment(\.moraTheme) private var theme
    let model: AppModel
    @State private var scope: TaskClearScope
    private var l: L10n { model.l }

    init(scope: TaskClearScope, model: AppModel) {
        self.model = model
        _scope = State(initialValue: scope)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(l.text("清除任务"), systemImage: "eraser")
                .font(.system(size: 20, weight: .medium, design: .serif))
            Text(l.format("将清除 %d 条任务记录。", model.clearCount(scope)))
                .font(.system(size: 14, weight: .medium))
            VStack(alignment: .leading, spacing: 8) {
                ForEach(model.clearScopes) { option in
                    Button { scope = option } label: {
                        HStack(spacing: 10) {
                            Image(systemName: scope == option ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(scope == option ? theme.accent : theme.muted)
                            Text(l.format("%@ · %d", title(for: option), model.clearCount(option)))
                                .foregroundStyle(theme.paper)
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 8)
                        .background(scope == option ? theme.island : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 7))
                    }.buttonStyle(.plain).disabled(model.isBusy || model.clearCount(option) == 0)
                }
            }
            Text(explanation)
                .font(.system(size: 12)).foregroundStyle(theme.muted)
            HStack {
                Spacer()
                Button(l.text("取消")) { model.cancelClear() }
                    .buttonStyle(MoraButtonStyle()).keyboardShortcut(.cancelAction)
                Button(l.text("确认清除")) { model.confirmClear(scope) }
                    .buttonStyle(MoraButtonStyle(prominent: true))
                    .disabled(model.isBusy || model.clearCount(scope) == 0)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(28)
        .frame(width: 480)
        .foregroundStyle(theme.paper)
        .background(theme.ink)
        .tint(theme.accent)
        .preferredColorScheme(.dark)
    }

    private func title(for scope: TaskClearScope) -> String {
        switch scope {
        case .active: return l.text(TaskFilter.active.rawValue)
        case .waiting: return l.text(TaskFilter.waiting.rawValue)
        case .paused: return l.text(TaskFilter.paused.rawValue)
        case .failed: return l.text("失败和中断任务")
        case .completed: return l.text("已完成任务")
        case .all: return l.text("全部任务")
        }
    }

    private var explanation: String {
        switch scope {
        case .active: return l.text("停止所选传输并移除记录，已下载文件保留。")
        case .waiting, .paused: return l.text("移除本次所选任务，已下载文件保留。")
        case .failed:
            return l.text("仅移除失败或中断的任务记录。已下载文件保留。")
        case .completed:
            return l.text("仅移除已完成的任务记录。已下载文件保留。")
        case .all:
            return l.text("移除所有任务记录。正在下载的任务会先停止，所有文件保留。")
        }
    }
}

struct DiagnosticButton: View {
    @Environment(\.moraTheme) private var theme
    let detail: String
    let diagnostic: DiagnosticInfo?
    @ObservedObject var model: AppModel
    var allowYouTubeRecovery = false
    @State private var isPresented = false

    var body: some View {
        Button(model.l.text("错误详情…")) { isPresented = true }
            .buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(theme.accent)
            .sheet(isPresented: $isPresented) {
                ErrorDetailsSheet(title: nil, detail: detail, diagnostic: diagnostic, model: model, allowYouTubeRecovery: allowYouTubeRecovery)
            }
    }
}

private struct ErrorDetailsSheet: View {
    @Environment(\.moraTheme) private var theme
    @Environment(\.dismiss) private var dismiss
    let title: String?
    let detail: String
    let diagnostic: DiagnosticInfo?
    @ObservedObject var model: AppModel
    let task: DownloadTask?
    @State private var confirmGroupRetry = false
    let allowYouTubeRecovery: Bool
    private var l: L10n { model.l }

    init(title: String?, detail: String, diagnostic: DiagnosticInfo?, model: AppModel, task: DownloadTask? = nil, allowYouTubeRecovery: Bool = false) {
        self.title = title
        self.detail = detail
        self.diagnostic = diagnostic
        self.model = model
        self.task = task
        self.allowYouTubeRecovery = allowYouTubeRecovery
    }

    private var heading: String {
        if task?.pendingCleanup == true { return "文件清理详情" }
        if task?.status == "unavailable" { return "文件状态" }
        return task == nil || task?.hasErrorDetails == true ? "错误详情" : "任务详情"
    }

    private var facts: [(String, String)] {
        var result: [(String, String)] = []
        if let task {
            result.append(("状态", l.text(task.statusTitle)))
            result.append(("下载引擎", l.text(task.protocolTitle)))
            if task.size > 0 || (task.completedBytes ?? 0) > 0 {
                let progressLabel = task.isYouTube && !task.isFinished && task.progressTitle == "100.0%" ? "下载器上次报告的传输进度" : "上次记录的进度"
                result.append((progressLabel, task.isStreamDownload
                    ? task.transferSizeTitle + " · " + task.progressTitle : task.progressTitle))
            }
            if !task.path.isEmpty {
                result.append(("记录的位置", model.hidesFileNames ? l.text("文件名已隐藏") : task.path))
            }
            result.append(("任务 ID", task.id))
        }
        if let diagnostic {
            result.append(("错误代码", diagnostic.code))
            result.append(("处理阶段", l.text(diagnostic.stage)))
            if let code = diagnostic.exitCode { result.append(("退出码", String(code))) }
        } else if let reason = task?.attentionCode { result.append(("状态代码", reason)) }
        return result
    }

    private var copyText: String {
        var lines = [title].compactMap { $0 }
        if !detail.isEmpty { lines.append(model.visibleText(l.text(detail))) }
        lines += facts.map { l.text($0.0) + "  " + $0.1 }
        if let diagnostic, diagnostic.hasUpstream { lines.append(model.visibleText(diagnostic.upstream)) }
        return DiagnosticInfo.safeText(lines.joined(separator: "\n"))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l.text(heading)).font(.system(size: 19, weight: .medium))
            if let title { Text(title).font(.system(size: 14, weight: .medium)).lineLimit(3) }
            if !detail.isEmpty {
                Text(model.visibleText(l.text(detail))).font(.system(size: 13))
                    .foregroundStyle(theme.paper)
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 7) {
                ForEach(facts, id: \.0) { label, value in
                    GridRow {
                        Text(l.text(label)).foregroundStyle(theme.muted).fixedSize()
                        Text(value).lineLimit(3).truncationMode(.middle).help(value)
                    }
                }
            }.font(.system(size: 12)).frame(maxWidth: .infinity, alignment: .leading)
            if let diagnostic, diagnostic.hasUpstream {
                ScrollView {
                    Text(model.visibleText(diagnostic.upstream))
                        .font(.system(size: 12, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.frame(maxHeight: 100).padding(9).background(theme.island, in: RoundedRectangle(cornerRadius: 7))
            }
            if (task?.isYouTube == true && task?.retryEligible == true)
                || ((task?.isYouTube == true || allowYouTubeRecovery) && diagnostic?.supportsYouTubeRecovery == true) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(l.text("在 Mora 的内置 YouTube 页面完成验证。媒体测试成功后，可继续重试。"))
                        .font(.system(size: 12)).foregroundStyle(theme.muted)
                    if let task, model.youtubeSessionEnabled, task.recoverySource != nil {
                        Button(l.text("切换账号…")) { model.beginYouTubeAccountSwitch(for: task) }
                            .buttonStyle(.plain).foregroundStyle(theme.accent)
                    }
                    HStack {
                        Button(l.text("在 Mora 中验证")) {
                            model.startYouTubeLogin(for: task)
                        }.buttonStyle(MoraButtonStyle())
                        if let task {
                            Button(l.text("验证后重试")) {
                                model.retryYouTubeTask(task)
                                dismiss()
                            }.buttonStyle(MoraButtonStyle(prominent: true))
                            if let count = task.retryGroupCount, count > 1 {
                                Button(l.format("重试这 %d 个验证失败任务…", count)) {
                                    confirmGroupRetry = true
                                }.buttonStyle(MoraButtonStyle())
                            }
                        } else if allowYouTubeRecovery {
                            Button(l.text("验证后重试")) {
                                model.retryYouTubePreview()
                                dismiss()
                            }.buttonStyle(MoraButtonStyle(prominent: true))
                        }
                    }
                }
            }
            HStack {
                Spacer()
                if let task, task.canRetry && task.retryEligible != true && diagnostic?.supportsYouTubeRecovery != true {
                    Button(l.text("重试下载")) {
                        model.perform(["action": "retry", "backend": task.backend, "id": task.id])
                        dismiss()
                    }.buttonStyle(MoraButtonStyle()).disabled(model.isBusy)
                }
                Button(l.text("复制详情")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(copyText, forType: .string)
                }.buttonStyle(MoraButtonStyle())
                Button(l.text("关闭")) { dismiss() }
                    .buttonStyle(MoraButtonStyle(prominent: true)).keyboardShortcut(.cancelAction)
            }
        }.padding(28).frame(width: 500).foregroundStyle(theme.paper)
            .background(theme.ink).tint(theme.accent).preferredColorScheme(.dark)
            .alert(l.text("重试验证失败的任务？"), isPresented: $confirmGroupRetry) {
                Button(l.text("取消"), role: .cancel) {}
                Button(l.text("重试下载")) {
                    if let task { model.retryYouTubeVerification(task) }
                    dismiss()
                }
            } message: {
                if let task, let count = task.retryGroupCount {
                    Text(l.format(task.retryGroupKind == "playlist"
                        ? "此播放列表中有 %d 个验证失败的任务。先试一个，下载成功后继续其余任务。"
                        : "同一下载目录中有 %d 个验证失败的任务。先试一个，下载成功后继续其余任务。", count))
                }
            }
    }
}

private struct DirectoryRecoverySheet: View {
    @Environment(\.moraTheme) private var theme
    let plan: YouTubeRelocationPlan
    @ObservedObject var model: AppModel
    private var l: L10n { model.l }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label(l.text("原下载目录不可用"), systemImage: "externaldrive.badge.exclamationmark")
                .font(.system(size: 20, weight: .medium, design: .serif))
            VStack(alignment: .leading, spacing: 6) {
                Text(l.text("原下载目录")).font(.system(size: 11)).foregroundStyle(theme.muted)
                Text(plan.originalDirectory)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(3).truncationMode(.middle)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(theme.island, in: RoundedRectangle(cornerRadius: 8))

            Text(plan.scope == "playlist"
                 ? l.format("将同一播放列表的 %d 个未完成视频保存到新目录。", plan.taskIDs.count)
                 : l.text("选择新目录后可继续下载这个视频。"))
                .font(.system(size: 13, weight: .medium))
            if plan.partialCount > 0 {
                Text(l.format("其中 %d 个视频已有下载进度。新目录里有原续传数据的视频会继续下载，其余会从头下载。", plan.partialCount))
                    .font(.system(size: 12)).foregroundStyle(theme.muted)
            }
            if (plan.activeCount ?? 0) > 0 {
                Text(l.text("确认后会先暂停正在写入的任务，再切换目录。")).font(.system(size: 12))
            }
            Text(l.text("已完成的视频保留在原位置。"))
                .font(.system(size: 12)).foregroundStyle(theme.muted)
            if let error = model.directoryRecoveryError {
                Text(model.visibleText(l.text(error)))
                    .font(.system(size: 12)).foregroundStyle(theme.accent)
                    .lineLimit(4)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(theme.accent.opacity(0.10), in: RoundedRectangle(cornerRadius: 7))
            }
            if let destination = model.relocationDestination {
                HStack(spacing: 8) {
                    Image(systemName: "folder").foregroundStyle(theme.accent)
                    Text(model.visibleText(destination))
                        .font(.system(size: 12)).lineLimit(2).truncationMode(.middle)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(RoundedRectangle(cornerRadius: 7).stroke(theme.accent.opacity(0.65)))
            }
            HStack {
                Button(l.text("选择新目录…")) { model.chooseRecoveryDirectory() }
                    .buttonStyle(MoraButtonStyle()).disabled(model.isBusy)
                Spacer()
                Button(l.text("取消")) { model.cancelDirectoryRecovery() }
                    .buttonStyle(MoraButtonStyle()).keyboardShortcut(.cancelAction).disabled(model.isBusy)
                Button(l.text(plan.scope == "playlist" ? "继续这批视频" : "继续下载")) { model.confirmDirectoryRecovery() }
                    .buttonStyle(MoraButtonStyle(prominent: true))
                    .disabled(model.isBusy || model.relocationDestination == nil)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(28)
        .frame(width: 520)
        .foregroundStyle(theme.paper)
        .background(theme.ink)
        .tint(theme.accent)
        .preferredColorScheme(.dark)
    }
}

private extension YouTubeAccessMode {
    var label: String {
        switch self {
        case .account: return "使用 Google 账号登录"
        case .anonymous: return "匿名下载"
        case .unreported: return "访问方式待确认"
        }
    }

    var explanation: String {
        switch self {
        case .account: return "YouTube 要求登录或验证后，这一集使用了 Mora 保存的登录态重试。"
        case .anonymous: return "本次下载以访客身份访问 YouTube。"
        case .unreported: return "当前下载进程尚未报告访问方式。"
        }
    }
}

private struct TaskRow: View {
    @Environment(\.moraTheme) private var theme
    let item: DownloadTask
    let displayName: String
    let detail: String
    let l: L10n
    let busy: Bool
    let control: () -> Void
    let retryArchive: () -> Void
    let play: () -> Void
    let reveal: () -> Void
    let remove: () -> Void
    let errorDetails: () -> Void
    let switchAccount: () -> Void
    @State private var showsAccessDetails = false
    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 18) {
                Image(systemName: "doc").font(.system(size: 24, weight: .ultraLight))
                    .frame(width: 28).foregroundStyle(theme.paper).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 6) {
                    Text(displayName).font(.system(size: 14, weight: .medium)).lineLimit(2).help(displayName)
                        .onTapGesture(count: 2) {
                            if item.isFinished { reveal() }
                        }
                    if let archive = item.frameArchive, archive.ok == false, item.status == "complete" {
                        if archive.status == "pending" {
                            Text(l.text("正在写入片库…")).font(.caption).foregroundStyle(theme.muted)
                        } else {
                            Button(l.text("待入库 · 重试"), action: retryArchive).buttonStyle(.plain)
                                .font(.caption).foregroundStyle(theme.accent)
                                .help(archive.error ?? l.text("重试加入片库"))
                        }
                    }
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        taskMetadata
                        if item.hasErrorDetails {
                            Button(l.text("错误详情"), action: errorDetails)
                                .buttonStyle(.plain)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(theme.accent)
                                .fixedSize()
                        }
                    }
                }.frame(width: max(180, geometry.size.width * 0.36), alignment: .leading)
                HStack(spacing: 14) {
                    GeometryReader { bar in
                        Capsule().fill(theme.paper.opacity(0.12))
                            .overlay(alignment: .leading) {
                                if !unconfirmedProgress {
                                    Capsule().fill(TaskFilter.paused.matches(item) ? theme.muted : theme.accent)
                                        .frame(width: bar.size.width * item.fraction)
                                }
                            }
                    }.frame(height: 5).accessibilityLabel(l.text("下载进度")).accessibilityValue(progressText)
                    Text(progressText).font(.system(size: 11)).monospacedDigit()
                        .foregroundStyle(theme.muted).fixedSize().frame(minWidth: 46, alignment: .trailing)
                }.frame(maxWidth: .infinity)
                HStack(spacing: 14) {
                    if item.requiresYouTubeVerification {
                        Button(l.text("处理验证…"), action: errorDetails).buttonStyle(.plain)
                    } else if item.canControl {
                        Button(l.text(controlLabel), action: control)
                            .buttonStyle(.plain).disabled(busy)
                    } else if item.isFinished {
                        rowButton("folder", title: "在 Finder 中显示", action: reveal)
                    }
                    Menu { taskActions } label: { Image(systemName: "ellipsis").frame(width: 22, height: 32) }
                        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().tint(theme.paper)
                        .help(l.text("任务操作")).accessibilityLabel(l.text("任务操作"))
                }.fixedSize(horizontal: true, vertical: false)
            }.frame(maxHeight: .infinity)
        }.frame(height: 90).foregroundStyle(theme.paper)
            .contentShape(Rectangle()).contextMenu { taskActions }
            .overlay(alignment: .bottom) { theme.rule.frame(height: 1) }
    }

    // yt-dlp reports a track's transfer percentage before finalization. A
    // 100% event is not proof that the completed output was published.
    private var unconfirmedProgress: Bool { item.isYouTube && !item.isFinished && item.progressTitle == "100.0%" }
    private var progressText: String {
        unconfirmedProgress ? l.text("待确认") : item.progressTitle
    }
    private var controlLabel: String {
        (item.controlAction == "retry" || item.controlAction == "resume") ? "继续下载" : "暂停下载"
    }

    @ViewBuilder private var taskMetadata: some View {
        if let mode = item.currentYouTubeAccess {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    Text(metadata()).fixedSize(horizontal: true, vertical: false)
                    accessButton(mode)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text(metadata(includeSpeed: false)).lineLimit(1)
                    HStack(spacing: 4) {
                        if !item.speed.isEmpty { Text(item.speed) }
                        accessButton(mode)
                    }
                }
            }
            .font(.system(size: 11)).foregroundStyle(theme.muted)
            .popover(isPresented: $showsAccessDetails) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(l.text(mode.label))
                        .font(.system(size: 13, weight: .medium))
                    Text(l.text(mode.explanation))
                        .font(.system(size: 12)).foregroundStyle(theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(l.text("切换账号…")) {
                        showsAccessDetails = false
                        switchAccount()
                    }.buttonStyle(.bordered).disabled(busy)
                }
                .padding(14).frame(width: 238, alignment: .leading)
            }
        } else {
            Text(metadata()).font(.system(size: 11)).foregroundStyle(theme.muted)
                .lineLimit(2).help(metadata())
        }
    }

    private func accessButton(_ mode: YouTubeAccessMode) -> some View {
        let title = l.text(mode.label)
        return Button { showsAccessDetails = true } label: {
            HStack(spacing: 3) {
                Image(systemName: mode == .account ? "person.crop.circle.badge.checkmark" : "globe")
                Text(title)
            }.fixedSize().padding(.horizontal, 3).padding(.vertical, 2).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(mode == .account ? theme.accent : theme.muted)
        .accessibilityLabel(title).help(l.text("查看本次下载的访问方式"))
    }

    private func metadata(includeSpeed: Bool = true) -> String {
        let size = unconfirmedProgress ? l.format("上次传输 %@", ByteCountFormatter.string(fromByteCount: item.completedBytes ?? 0, countStyle: .file)) : l.text(item.transferSizeTitle)
        var parts = [l.text(item.protocolTitle), size, l.text(item.statusTitle)]
        if item.requiresYouTubeVerification {
            parts.append(l.text("需要 YouTube 验证"))
        } else if item.diagnostic?.code == "download_interrupted" {
            parts.append(l.text("上次下载中断"))
        } else if item.pendingCleanup == true {
            parts.append(l.text("文件清理未完成"))
        } else if item.needsAttention {
            parts.append(l.text(detail.isEmpty ? "查看详情了解原因" : detail))
        } else if item.status == "verifying" {
            parts.append(l.text(item.isYouTube ? "正在整理视频" : "正在校验"))
        }
        if includeSpeed && TaskFilter.active.matches(item) && !item.speed.isEmpty { parts.append(item.speed) }
        else if !item.sources.isEmpty && !item.isFinished && !item.isStreamDownload { parts.append(l.format("来源 %@", item.sources)) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private var taskActions: some View {
        if item.isFinished, MoraMediaPlayer.extensions.contains(URL(fileURLWithPath: item.path).pathExtension.lowercased()) {
            Button(l.text("播放媒体"), action: play)
        }
        if item.failedArchive != nil {
            Button(l.text("重试加入片库"), action: retryArchive)
        }
        if item.hasErrorDetails {
            Button(action: errorDetails) { Label(l.text("错误详情"), systemImage: "exclamationmark.triangle") }
        }
        if item.isKnownBackend && !item.path.isEmpty {
            Button(action: reveal) { Label(l.text("在 Finder 中显示"), systemImage: "folder") }
        }
        if item.canControl && !item.requiresYouTubeVerification {
            Button(action: control) {
                Label(l.text(controlLabel),
                      systemImage: item.controlAction == "pause" ? "pause" : "play")
            }.disabled(busy)
        }
        Button(l.text("复制文件名")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(item.name, forType: .string)
        }
        Button(l.text("复制下载地址")) {
            guard let address = item.downloadAddress, !address.isEmpty else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(address, forType: .string)
        }.disabled(item.downloadAddress?.isEmpty != false)
        if item.isKnownBackend {
            Divider()
            Button(role: .destructive, action: remove) { Label(l.text("删除任务…"), systemImage: "trash") }.disabled(busy)
        }
        if item.pendingCleanup == true {
            Text(l.text("文件清理未完成，再次删除可重试清理。"))
        }
    }

    private func rowButton(_ symbol: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: symbol).font(.system(size: 12)).frame(width: 32, height: 32) }
            .buttonStyle(.plain).foregroundStyle(item.status == "paused" ? theme.muted : theme.accent)
            .overlay(Circle().stroke(item.status == "paused" ? theme.muted.opacity(0.7) : theme.accent, lineWidth: 1))
            .help(l.text(title)).accessibilityLabel(l.text(title))
    }
}

struct MoraMasthead: View {
    enum Artwork {
        case frame, fetch

        var image: NSImage? {
            switch self {
            case .frame: Self.frameImage
            case .fetch: Self.fetchImage
            }
        }

        private static let frameImage = load("WineRibbonPanoramaFullBottle")
        private static let fetchImage = load("FetchRibbonPanorama")

        private static func load(_ name: String) -> NSImage? {
            Bundle.main.url(forResource: name, withExtension: "jpg", subdirectory: "Artwork")
                .flatMap(NSImage.init(contentsOf:))
        }
    }

    let subtitle: String
    var artwork: Artwork = .frame
    @Environment(\.moraTheme) private var theme

    var body: some View {
        HStack(alignment: .center, spacing: 24) {
            VStack(alignment: .leading, spacing: 0) {
                Text("Mora").font(.custom("Baskerville-Italic", size: 48)).tracking(-2).foregroundStyle(theme.paper)
                    .accessibilityAddTraits(.isHeader)
                Text(subtitle)
                    .font(.system(size: 14)).foregroundStyle(theme.muted)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 36).padding(.top, 16).padding(.bottom, 14)
        .background { headerArtwork.ignoresSafeArea(.container, edges: .top) }
        .overlay {
            MoraTitlebarInteraction()
                .ignoresSafeArea(.container, edges: .top)
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder
    private var headerArtwork: some View {
        if let art = artwork.image {
            Group {
                switch artwork {
                case .frame: frameArtwork(art)
                case .fetch: fetchArtwork(art)
                }
            }
            .overlay(alignment: .bottom) {
                LinearGradient(colors: [.clear, theme.ink], startPoint: .top, endPoint: .bottom)
                    .frame(height: artwork == .fetch ? 16 : 7)
            }
            .accessibilityHidden(true)
            .allowsHitTesting(false)
        }
    }

    private func frameArtwork(_ art: NSImage) -> some View {
        Canvas { context, size in
            let photo = context.resolve(Image(nsImage: art))
            let naturalWidth = size.height * art.size.width / art.size.height
            let extra = size.width - naturalWidth
            if extra <= 0 {
                context.draw(photo, in: CGRect(x: extra / 2, y: 0, width: naturalWidth, height: size.height))
                return
            }

            // Widen just the tabletop around the two subjects. The glass stays at 60%
            // of the window and the bottle at 79%, as in the original composition.
            let designWidth: CGFloat = 1636
            let strips: [(pixels: ClosedRange<CGFloat>, expansion: CGFloat)] = [
                (0...510, 0.60), (510...1060, 0), (1060...1230, 0.19),
                (1230...1400, 0), (1400...designWidth, 0.21)
            ]
            var x: CGFloat = 0
            for (pixels, expansion) in strips {
                let span = pixels.upperBound - pixels.lowerBound
                let width = naturalWidth * span / designWidth + extra * expansion
                let clip = CGRect(x: x, y: 0, width: width, height: size.height)
                var strip = context
                strip.clip(to: Path(clip), style: FillStyle(antialiased: false))
                let stretch = width / span
                strip.draw(photo, in: CGRect(x: x - pixels.lowerBound * stretch, y: 0,
                                             width: designWidth * stretch, height: size.height))
                x += width
            }
        }
    }

    private func fetchArtwork(_ art: NSImage) -> some View {
        GeometryReader { geometry in
            // The photograph's subjects occupy the middle band of the source image.
            let height = geometry.size.height / 0.58
            let width = height * art.size.width / art.size.height
            Image(nsImage: art).resizable()
                .frame(width: width, height: height)
                .mask {
                    LinearGradient(stops: [
                        .init(color: .clear, location: 0), .init(color: .black, location: 0.22),
                        .init(color: .black, location: 0.95), .init(color: .clear, location: 1)
                    ], startPoint: .leading, endPoint: .trailing)
                }
                .position(x: geometry.size.width * 0.91 - width / 2, y: geometry.size.height / 2)
        }
        .background(Color(red: 0.012, green: 0.059, blue: 0.072))
        .clipped()
    }
}

private struct MoraTitlebarInteraction: NSViewRepresentable {
    final class DragRegion: NSView {
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func mouseDown(with event: NSEvent) {
            guard let window, window.attachedSheet == nil else { return }
            if event.clickCount == 2 {
                if !window.styleMask.contains(.fullScreen) { window.zoom(nil) }
            } else {
                window.performDrag(with: event)
            }
        }
    }

    func makeNSView(context: Context) -> DragRegion { DragRegion() }
    func updateNSView(_ view: DragRegion, context: Context) {}
}
