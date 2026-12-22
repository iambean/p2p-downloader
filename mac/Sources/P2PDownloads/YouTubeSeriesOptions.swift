import SwiftUI
import P2PCore

struct YouTubeSeriesOptions: View {
    struct Choice: Identifiable {
        var id: String
        var title: String
        var count: Int?
    }
    @Binding var draft: YouTubeSeriesDraft
    let preview: YouTubePreview
    let l: L10n
    let model: AppModel
    @State private var choices: [Choice] = []
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(l.text("归入片库系列"), isOn: $draft.enabled).toggleStyle(.checkbox)
            if draft.enabled {
                Picker(l.text("系列"), selection: $draft.selection) {
                    Text(l.text("新建系列或分集版本")).tag("new")
                    ForEach(choices) { choice in
                        Text("\(choice.title) · \(choice.count.map(String.init) ?? "—") · \(choice.id.prefix(8))").tag(choice.id)
                    }
                }
                .onChange(of: draft.selection) { selection in
                    guard let item = choices.first(where: { $0.id == selection }) else {
                        draft.title = preview.kind == "playlist" ? preview.title : ""; draft.total = ""; return
                    }
                    draft.title = item.title; draft.total = item.count.map(String.init) ?? ""
                }
                if draft.selection == "new" {
                    HStack {
                        TextField(l.text("系列名称"), text: $draft.title)
                        TextField(l.text("预计集数（可空）"), text: $draft.total).frame(width: 130)
                    }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(preview.entries) { entry in
                            HStack {
                                if let index = entry.playlist_index {
                                    Text("#\(index)").font(.caption.monospacedDigit()).foregroundStyle(MoraStyle.muted)
                                }
                                Text(entry.title).font(.caption).lineLimit(2)
                                Spacer()
                                TextField(l.text("集号"), text: Binding(get: { draft.numberText(entry) },
                                    set: { draft.numbers[entry.id] = $0 })).frame(width: 55)
                            }
                        }
                    }
                }.frame(height: min(160, CGFloat(preview.entries.count * 31)))
                Text(l.text("集号为空的文件将显示为待确认。")).font(.caption).foregroundStyle(MoraStyle.muted)
                if let issue { Text(issue).font(.caption).foregroundStyle(MoraStyle.coral) }
            }
        }
        .task(id: draft.enabled) {
            guard draft.enabled else { return }
            if draft.title.isEmpty, preview.kind == "playlist" { draft.title = preview.title }
            guard !model.demo else { return }
            do {
                let series: [[String:Any]] = try await withCheckedThrowingContinuation { continuation in
                    model.frame.request("seriesChoices",[:]) { value,error in
                        if let result=value as? [[String:Any]] { continuation.resume(returning:result) }
                        else { continuation.resume(throwing:FrameArchive.Failure(detail:error ?? "无法读取片库系列。")) }
                    }
                }
                choices = series.compactMap { row in
                    guard let id = row["series_uuid"] as? String, let title = row["title"] as? String else { return nil }
                    return Choice(id: id, title: title, count: row["expected_episode_count"] as? Int)
                }
                issue = nil
            } catch { issue = error.localizedDescription }
        }
    }
}
