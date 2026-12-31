import Foundation

// One local journal for setup, its ride and the disconnect. No raw packets.
final class SessionJournal {
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev" }
    private static var build: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0" }
    static func redact(_ text: String) -> String {
        text.replacingOccurrences(of: "(?i)YCCU_[A-Z0-9]+|[0-9A-F]{8}-[0-9A-F-]{27}", with: "[bike]", options: .regularExpression)
    }
    let folder: URL
    private(set) var current: URL?
    private(set) var failure: String?
    private let clock: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    init(folder: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("RideSessions")) {
        self.folder = folder
    }
    func append(_ kind: String, _ message: String, at date: Date = Date()) {
        do {
            let stamp = clock.string(from: date)
            if current == nil {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                var dir = folder
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try? dir.setResourceValues(values)
                let name = stamp.replacingOccurrences(of: ":", with: "-")
                let file = folder.appendingPathComponent("R15-\(name)-\(UUID().uuidString.prefix(6)).txt")
                try Data("R15 Link \(Self.version) (\(Self.build)) | UTC | \(stamp)\n".utf8).write(to: file, options: .atomic)
                current = file
            }
            guard let file = current else { return }
            let safe = Self.redact(message).replacingOccurrences(of: "\n", with: " ")
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data("\(stamp) \(kind.uppercased()) \(safe)\n".utf8))
            failure = nil
        } catch { failure = "Session could not be saved. Check available storage." }
    }
    func finish() { current = nil }
    func files() -> [URL] {
        let list = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return list.filter { $0.pathExtension == "txt" }.sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
    func recentSnapshot() throws -> URL {
        let recent = files().prefix(5)
        guard !recent.isEmpty else { throw CocoaError(.fileNoSuchFile) }
        let target = FileManager.default.temporaryDirectory
            .appendingPathComponent("R15-recent-\(UUID().uuidString.prefix(8)).txt")
        var data = Data()
        for file in recent.reversed() {
            let handle = try FileHandle(forReadingFrom: file)
            defer { try? handle.close() }
            let size = try handle.seekToEnd()
            if size > 512_000 {
                try handle.seek(toOffset: 0)
                data.append(try handle.read(upToCount: 64000) ?? Data())
                data.append(Data("\n[Middle of long session omitted]\n".utf8))
            }
            try handle.seek(toOffset: size > 512_000 ? size - 448_000 : 0)
            data.append(try handle.read(upToCount: 512_000) ?? Data())
            data.append(Data("\n".utf8))
        }
        try Data(String(decoding: data, as: UTF8.self).utf8).write(to: target, options: .atomic)
        return target
    }
    func snapshot(_ file: URL) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(file.lastPathComponent)
        try FileManager.default.copyItem(at: file, to: target)
        return target
    }
}
