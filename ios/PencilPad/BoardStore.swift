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

    static func loadPages() -> [[[String: Any]]] {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: pagesFolder.path) else { return [] }
        return names.filter { $0.hasPrefix("page-") && $0.hasSuffix(".json") }.sorted().compactMap { name in
            guard let data = try? Data(contentsOf: pagesFolder.appendingPathComponent(name)) else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [[String: Any]]
        }
    }

    private static func name(_ n: Int) -> String { String(format: "page-%06d.json", n) }

    static func savePage(_ n: Int, _ ops: [[String: Any]]) throws {
        try ensure(pagesFolder)
        try JSONSerialization.data(withJSONObject: ops).write(to: pagesFolder.appendingPathComponent(name(n)), options: .atomic)
    }

    /// Rewrites the whole pile (after a Save all took the first pages out of it).
    static func replacePages(_ pages: [[[String: Any]]]) throws {
        try? FileManager.default.removeItem(at: pagesFolder)
        for (n, ops) in pages.enumerated() { try savePage(n, ops) }
    }
}
