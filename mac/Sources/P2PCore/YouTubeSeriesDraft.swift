import Foundation

public struct YouTubeSeriesDraft {
    public init() {}
    public var enabled = false
    public var selection = "new"
    public var newID = UUID().uuidString.lowercased()
    public var title = ""
    public var total = ""
    public var numbers: [String: String] = [:]

    public func numberText(_ entry: YouTubePreviewEntry) -> String {
        if let text = numbers[entry.id] { return text }
        if let number = entry.episodeNumber, number > 0 { return String(number) }
        let range = NSRange(entry.title.startIndex..., in: entry.title)
        let hits = Self.episodePattern.matches(in: entry.title, range: range)
        guard hits.count == 1 else { return "" }
        for index in 1..<hits[0].numberOfRanges {
            if let r = Range(hits[0].range(at: index), in: entry.title), let n = Int(entry.title[r]), n > 0 { return String(n) }
        }
        return ""
    }
    private static let episodePattern = try! NSRegularExpression(
        pattern: #"第\s*([0-9]{1,4})\s*集|(?<![a-z0-9])(?:s01)?e([0-9]{1,4})(?![0-9])"#, options: [.caseInsensitive])

    public func isValid(_ preview: YouTubePreview) -> Bool {
        guard enabled else { return true }
        guard !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              total.isEmpty || (1...10000).contains(Int(total) ?? 0) else { return false }
        let limit = Int(total) ?? 10000
        return preview.entries.allSatisfy { entry in
            let text = numberText(entry)
            return text.isEmpty || (1...limit).contains(Int(text) ?? 0)
        }
    }

    public func confirmed(_ preview: YouTubePreview) -> YouTubePreview {
        guard enabled else { return preview }
        var submission = preview
        submission.seriesUUID = selection == "new" ? newID : selection
        submission.seriesTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        submission.expectedEpisodeCount = Int(total)
        submission.entries = preview.entries.map { entry in
            var item = entry
            item.episodeNumber = Int(numberText(entry))
            return item
        }
        return submission
    }
}

