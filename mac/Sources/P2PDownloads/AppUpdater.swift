import P2PCore
import Combine
import Foundation
#if !PLAYERQA
import Sparkle
import SwiftUI

@MainActor
final class AppUpdater: ObservableObject {
    private let controller: SPUStandardUpdaterController
    private var observations: Set<AnyCancellable> = []
    @Published private(set) var canCheck = false
    @Published private(set) var automatic = true

    init(enabled: Bool) {
        controller = SPUStandardUpdaterController(startingUpdater: enabled, updaterDelegate: nil, userDriverDelegate: nil)
        controller.updater.publisher(for: \.canCheckForUpdates)
            .receive(on: RunLoop.main).sink { [weak self] in self?.canCheck = enabled && $0 }.store(in: &observations)
        controller.updater.publisher(for: \.automaticallyDownloadsUpdates)
            .receive(on: RunLoop.main).sink { [weak self] in self?.automatic = $0 }.store(in: &observations)
    }

    func check() { controller.checkForUpdates(nil) }
    func setAutomatic(_ value: Bool) {
        controller.updater.automaticallyChecksForUpdates = value
        controller.updater.automaticallyDownloadsUpdates = value
    }

    var version: String {
        let info = Bundle.main.infoDictionary ?? [:]
        return "v\(info["CFBundleShortVersionString"] as? String ?? "Development") (\(info["CFBundleVersion"] as? String ?? "—"))"
    }
}

struct MoraUpdateSettings: View {
    @ObservedObject var updater: AppUpdater
    let l: L10n
    var body: some View {
        MoraPreferenceGroup(l.text("软件更新")) {
            HStack {
                Text("Apple Silicon · \(updater.version)").foregroundStyle(MoraStyle.muted)
                Spacer()
                Button(l.text("检查更新…")) { updater.check() }
                    .buttonStyle(MoraButtonStyle())
                    .disabled(!updater.canCheck)
            }
            Divider()
            Toggle(l.text("自动下载并安装更新"), isOn: Binding(get: { updater.automatic }, set: updater.setAutomatic))
                .toggleStyle(.switch)
        }
    }
}
#else
import SwiftUI
@MainActor final class AppUpdater: ObservableObject {
    @Published var canCheck=false
    @Published var automatic=false
    let version="Frame V2 · 测试版"
    init(enabled:Bool){}
    func check(){}
    func setAutomatic(_ value:Bool){}
}
struct MoraUpdateSettings:View {
    @ObservedObject var updater:AppUpdater
    let l:L10n
    var body:some View {Text("集成测试版不自动更新")}
}
#endif
