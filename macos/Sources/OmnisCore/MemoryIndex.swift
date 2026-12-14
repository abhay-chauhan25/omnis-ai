import CryptoKit
import Foundation
import IOKit.ps
import SQLite3

/// Something that turns text into numbers standing for its meaning. The backend does it with a
/// small model on this Mac; tests use a stand-in.
public protocol MeaningReader: Sendable {
    func embed(_ texts: [String], query: Bool) async throws -> [[Float]]
}

extension BackendService: MeaningReader {}

/// What each remembered line or note passage means, as numbers, so a question can find the ones
/// that are about the same thing even when they share no words.
///
/// The numbers are kept in a cache file of OMNIS's own (SQLite), never in the vault, and can be thrown
/// away at any time: they are made again from the vault. The file holds no text, only a fingerprint of
/// each text and its numbers.
public final class MemoryIndex: @unchecked Sendable {
    /// How alike a line must be to a question to be passed with it.
    public static let likeEnough: Float = 0.42
    /// For a passage of a note, which is longer and costs more room in the message.
    public static let likeEnoughForPassage: Float = 0.48
    /// Higher for Private lines, which make a chat personal when they are passed.
    public static let likeEnoughForPrivate: Float = 0.50
    /// Texts read by the model in one go.
    static let batch = 32

    private let file: URL
    private let reader: MeaningReader
    private let model: String
    private let lock = NSLock()
    private var db: OpaquePointer?
    /// Fingerprint to numbers, all loaded at once: about 4 KB each, so ten thousand passages are some 40 MB.
    private var vectors: [String: [Float]] = [:]
    private var opened = false

    public init(file: URL, reader: MeaningReader, model: String = "qwen3-embedding:0.6b") {
        self.file = file
        self.reader = reader
        self.model = model
    }

    deinit { if let db { sqlite3_close(db) } }

    public static var defaultFile: URL { OmnisPaths.supportDirectory.appendingPathComponent("memory-index.sqlite") }

    // MARK: Store

    static func fingerprint(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Opens the cache file, starting it again if it was made by another model or cannot be read.
    private func open() {
        guard !opened else { return }
        opened = true
        try? FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        // Made closed to others from the start, not opened up and then closed.
        if !FileManager.default.fileExists(atPath: file.path) {
            FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        guard sqlite3_open_v2(file.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            db = nil
            return
        }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        exec("CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT)")
        exec("CREATE TABLE IF NOT EXISTS vectors (print TEXT PRIMARY KEY, vector BLOB NOT NULL)")
        if metaModel() != model {
            // Numbers from another model mean nothing to this one.
            exec("DELETE FROM vectors")
            setMetaModel(model)
        }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT print, vector FROM vectors", -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let print = sqlite3_column_text(statement, 0), let blob = sqlite3_column_blob(statement, 1) else { continue }
            let count = Int(sqlite3_column_bytes(statement, 1)) / MemoryLayout<Float>.size
            let buffer = UnsafeBufferPointer(start: blob.assumingMemoryBound(to: Float.self), count: count)
            vectors[String(cString: print)] = Array(buffer)
        }
    }

    private func exec(_ sql: String) {
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private func metaModel() -> String? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = 'model'", -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        guard sqlite3_step(statement) == SQLITE_ROW, let value = sqlite3_column_text(statement, 0) else { return nil }
        return String(cString: value)
    }

    private func setMetaModel(_ value: String) {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO meta (key, value) VALUES ('model', ?)", -1, &statement, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_step(statement)
    }

    private func store(_ found: [String: [Float]]) {
        guard db != nil, !found.isEmpty else { return }
        exec("BEGIN")
        var statement: OpaquePointer?
        if sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO vectors (print, vector) VALUES (?, ?)", -1, &statement, nil) == SQLITE_OK {
            for (print, vector) in found {
                sqlite3_reset(statement)
                sqlite3_bind_text(statement, 1, print, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                vector.withUnsafeBytes { bytes in
                    _ = sqlite3_bind_blob(statement, 2, bytes.baseAddress, Int32(bytes.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
                sqlite3_step(statement)
            }
            sqlite3_finalize(statement)
        }
        exec("COMMIT")
    }

    // MARK: Use

    /// What the model reads of a text: no more than the backend takes, and never nothing at all.
    static func readable(_ text: String) -> String {
        let cut = String(text.prefix(3_500)).trimmingCharacters(in: .whitespacesAndNewlines)
        return cut.isEmpty ? "(empty)" : cut
    }

    static func normalized(_ vector: [Float]) -> [Float] {
        let length = vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        return length > 0 ? vector.map { $0 / length } : vector
    }

    static func likeness(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count else { return 0 }
        var sum: Float = 0
        for index in a.indices { sum += a[index] * b[index] }
        return sum
    }

    /// How many of these texts already have their numbers.
    public func known(_ texts: [String]) -> Int {
        lock.withLock {
            open()
            return texts.filter { vectors[Self.fingerprint($0)] != nil }.count
        }
    }

    /// Makes the numbers for the texts that have none yet, at most `limit` of them. Returns how many were made.
    @discardableResult
    public func add(_ texts: [String], limit: Int = .max) async throws -> Int {
        let missing: [String] = lock.withLock {
            open()
            var seen = Set<String>()
            return texts.filter { text in
                let print = Self.fingerprint(text)
                return vectors[print] == nil && seen.insert(print).inserted
            }
        }
        let wanted = Array(missing.prefix(limit))
        var made = 0
        var start = 0
        while start < wanted.count {
            try Task.checkCancellation()
            let part = Array(wanted[start..<min(start + Self.batch, wanted.count)])
            let found = try await reader.embed(part.map(Self.readable), query: false)
            guard found.count == part.count else { throw MemoryIndexError.unreadable }
            var fresh: [String: [Float]] = [:]
            for (text, vector) in zip(part, found) { fresh[Self.fingerprint(text)] = Self.normalized(vector) }
            lock.withLock {
                vectors.merge(fresh) { $1 }
                store(fresh)
            }
            made += part.count
            start += Self.batch
        }
        return made
    }

    /// Forgets the numbers of every text not in `keep`, so the cache does not grow with what was deleted.
    public func prune(keeping keep: [String]) {
        let prints = Set(keep.map(Self.fingerprint))
        lock.withLock {
            open()
            let gone = vectors.keys.filter { !prints.contains($0) }
            guard !gone.isEmpty, db != nil else { return }
            for print in gone { vectors[print] = nil }
            exec("BEGIN")
            var statement: OpaquePointer?
            if sqlite3_prepare_v2(db, "DELETE FROM vectors WHERE print = ?", -1, &statement, nil) == SQLITE_OK {
                for print in gone {
                    sqlite3_reset(statement)
                    sqlite3_bind_text(statement, 1, print, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                    sqlite3_step(statement)
                }
                sqlite3_finalize(statement)
            }
            exec("COMMIT")
        }
    }

    /// The texts most like the question, best first, with how alike each is. Texts with no numbers yet are left out.
    public func rank(_ question: String, among texts: [String]) async throws -> [(text: String, score: Float)] {
        try await rank(question, among: [texts])[0]
    }

    /// The same for several lists at once, reading the question only once.
    public func rank(_ question: String, among lists: [[String]]) async throws -> [[(text: String, score: Float)]] {
        guard lists.contains(where: { !$0.isEmpty }) else { return lists.map { _ in [] } }
        let asked = try await reader.embed([Self.readable(question)], query: true)
        guard let query = asked.first.map(Self.normalized) else { throw MemoryIndexError.unreadable }
        return lock.withLock {
            open()
            return lists.map { texts in
                texts.compactMap { text in vectors[Self.fingerprint(text)].map { (text, Self.likeness(query, $0)) } }
                    .sorted { $0.score > $1.score }
            }
        }
    }
}

public enum MemoryIndexError: Error, Equatable {
    case unreadable
    case tookTooLong
}

public enum PowerSource {
    /// True when the Mac is running on its battery. Indexing waits for the charger.
    public static var onBattery: Bool {
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String? else { return false }
        return type == kIOPSBatteryPowerValue
    }
}

/// Runs `work`, giving up after `seconds`.
public func withDeadline<T: Sendable>(_ seconds: TimeInterval, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await work() }
        group.addTask {
            try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            throw MemoryIndexError.tookTooLong
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw MemoryIndexError.tookTooLong }
        return first
    }
}
