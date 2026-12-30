import Foundation

/// What the iPad keeps between launches: the board on screen, text still being typed, the pile of pages kept with Next page, and
/// the pictures they show. Files in Application Support, one per page and per picture, so a dense page never rides along with
/// the others. Pictures go only to a paired Mac that lacks them.
enum BoardStore {
    private static var folder: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("PencilPad", isDirectory: true)
    }

    private static var pagesFolder: URL { folder.appendingPathComponent("pages", isDirectory: true) }
    private static var boardFile: URL { folder.appendingPathComponent("board.json") }

    private static var draftFile: URL { folder.appendingPathComponent("draft.json") }
    private static var picturesFolder: URL { folder.appendingPathComponent("pictures", isDirectory: true) }
    /// Past any 3840 by 2160 PNG the Mac stores.
    static let pictureMax = 96 * 1024 * 1024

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

    // MARK: Pictures

    /// Every picture read, write and delete runs here, in order, off the main actor.
    static let pictureQueue = DispatchQueue(label: "pencilpad.pictures", qos: .userInitiated)

    static func offMain<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { c in pictureQueue.async { c.resume(returning: work()) } }
    }

    /// `^[0-9a-f]{12}$`, so an id is always a safe file name.
    static func isPictureId(_ k: String) -> Bool {
        k.utf8.count == 12 && k.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) }
    }

    private static func pictureFile(_ k: String) -> URL { picturesFolder.appendingPathComponent(k + ".png") }

    static func hasPicture(_ k: String) -> Bool { isPictureId(k) && FileManager.default.fileExists(atPath: pictureFile(k).path) }
    static func loadPicture(_ k: String) -> Data? { isPictureId(k) ? try? Data(contentsOf: pictureFile(k)) : nil }

    static func savePicture(_ k: String, _ data: Data) throws {
        guard isPictureId(k), data.count <= pictureMax else { throw CocoaError(.fileWriteUnknown) }
        try ensure(picturesFolder)
        try data.write(to: pictureFile(k), options: .atomic)
    }

    static func pictureIds() -> Set<String> {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: picturesFolder.path)) ?? []
        return Set(names.map { ($0 as NSString).deletingPathExtension }.filter(isPictureId))
    }

    static func removePictures(keeping keep: Set<String>) {
        for k in pictureIds().subtracting(keep) { try? FileManager.default.removeItem(at: pictureFile(k)) }
    }

    /// The pictures the kept pages show. Throws if a page cannot be read.
    static func keptPictureIds() throws -> Set<String> {
        var out = Set<String>()
        for url in try keptPages() {
            for op in try loadPage(url) where op["op"] as? String == "image" {
                if let k = op["img"] as? String { out.insert(k) }
            }
        }
        return out
    }
}
