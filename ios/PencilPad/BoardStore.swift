import Foundation

/// What the iPad keeps between launches: the board on screen and the pile of pages kept with Next page. Plain JSON files in
/// Application Support, one per page, so a dense page never rides along with the others. Nothing leaves the iPad.
enum BoardStore {
    private static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("PencilPad", isDirectory: true)
    }

    private static var pagesFolder: URL { folder.appendingPathComponent("pages", isDirectory: true) }
    private static var boardFile: URL { folder.appendingPathComponent("board.json") }

    private static var draftFile: URL { folder.appendingPathComponent("draft.json") }

    private static func ensure(_ url: URL) throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    static func loadBoard() -> [[String: Any]]? {
        guard let data = try? Data(contentsOf: boardFile) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
    }

    static func saveBoard(_ ops: [[String: Any]]) throws {
        try ensure(folder)
        try JSONSerialization.data(withJSONObject: ops).write(to: boardFile, options: .atomic)
    }

    static func keptPages() throws -> [URL] {
        let files: [URL]
        do {
            files = try FileManager.default.contentsOfDirectory(at: pagesFolder, includingPropertiesForKeys: nil)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        } catch CocoaError.fileNoSuchFile {
            return []
        }
        return files.compactMap { url in
            pageIndex(url).map { (index: $0, url: url) }
        }.sorted { $0.index < $1.index }.map(\.url)
    }

    private static func pageIndex(_ url: URL) -> Int? {
        let stem = url.deletingPathExtension().lastPathComponent
        guard url.pathExtension == "json", stem.hasPrefix("page-") else { return nil }
        return Int(stem.dropFirst(5))
    }

    static func loadPage(_ url: URL) throws -> [[String: Any]] {
        let data = try Data(contentsOf: url)
        guard let ops = try JSONSerialization.jsonObject(with: data) as? [[String: Any]], !ops.isEmpty else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return ops
    }

    /// Append without renumbering the pages that an in-flight export may still need to remove.
    static func savePage(_ ops: [[String: Any]]) throws -> Int {
        try ensure(pagesFolder)
        let pages = try keptPages()
        let index = (pages.last.flatMap(pageIndex) ?? -1) + 1
        let url = pagesFolder.appendingPathComponent(String(format: "page-%06lld.json", Int64(index)))
        try JSONSerialization.data(withJSONObject: ops).write(to: url, options: .atomic)
        return pages.count + 1
    }

    static func loadDraft<T: Decodable>() -> T? {
        (try? Data(contentsOf: draftFile)).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
    }

    static func saveDraft(_ draft: some Encodable) throws {
        try ensure(folder)
        try JSONEncoder().encode(draft).write(to: draftFile, options: .atomic)
    }

    static func removeDraft() { try? FileManager.default.removeItem(at: draftFile) }
}
