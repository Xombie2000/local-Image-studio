import ImageIO
typealias Fields = [String: Any]
import CryptoKit
import Foundation
import SQLite3
import Darwin

/// Read the same WAL-backed image library used by the current inference service.
actor NativeLibrary {
    static let shared = NativeLibrary()
    private let databaseURL: URL
    private let generationRootURL: URL

    init(databaseURL: URL? = nil, generationRootURL: URL? = nil) {
        if let databaseURL {
            self.databaseURL = databaseURL
        } else if let previewRoot = Bundle.main.object(forInfoDictionaryKey: "LISPreviewLibraryRoot") as? String {
            self.databaseURL = URL(fileURLWithPath: previewRoot).appendingPathComponent("Support/history.sqlite3")
        } else if let support = ProcessInfo.processInfo.environment["LIS_APP_SUPPORT"] {
            self.databaseURL = URL(fileURLWithPath: support).appendingPathComponent("history.sqlite3")
        } else {
            self.databaseURL = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support/Local Image Studio/history.sqlite3")
        }
        if let generationRootURL {
            self.generationRootURL = generationRootURL
        } else if let previewRoot = Bundle.main.object(forInfoDictionaryKey: "LISPreviewLibraryRoot") as? String {
            self.generationRootURL = URL(fileURLWithPath: previewRoot).appendingPathComponent("Pictures")
        } else if let path = ProcessInfo.processInfo.environment["LIS_GENERATIONS_DIR"] {
            self.generationRootURL = URL(fileURLWithPath: path)
        } else {
            self.generationRootURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Pictures/Local Image Studio")
        }
    }

    private func error(_ database: OpaquePointer?) -> NSError {
        NSError(domain: "NativeLibrary", code: Int(SQLITE_ERROR),
                userInfo: [NSLocalizedDescriptionKey: database.map { String(cString: sqlite3_errmsg($0)) } ?? "Could not open image library."])
    }

    private func rows(_ sql: String, database: OpaquePointer, bindings: [String] = []) throws -> [[String: Any]] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw error(database)
        }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in bindings.enumerated() {
            guard sqlite3_bind_text(statement, Int32(offset + 1), value, -1, transient) == SQLITE_OK else { throw error(database) }
        }
        var result: [[String: Any]] = []
        while true {
            let state = sqlite3_step(statement)
            if state == SQLITE_DONE { return result }
            guard state == SQLITE_ROW else { throw error(database) }
            var row: [String: Any] = [:]
            for index in 0..<sqlite3_column_count(statement) {
                let name = String(cString: sqlite3_column_name(statement, index))
                switch sqlite3_column_type(statement, index) {
                case SQLITE_INTEGER: row[name] = sqlite3_column_int64(statement, index)
                case SQLITE_FLOAT: row[name] = sqlite3_column_double(statement, index)
                case SQLITE_TEXT:
                    if let text = sqlite3_column_text(statement, index) {
                        row[name] = String(decoding: UnsafeBufferPointer(start: text, count: Int(sqlite3_column_bytes(statement, index))), as: UTF8.self)
                    }
                default: row[name] = NSNull()
                }
            }
            result.append(row)
        }
    }

    private func libraryError(_ message: String) -> NSError {
        NSError(domain: "NativeLibrary", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }

    private func validatedName(_ rawName: String) throws -> (String, URL) {
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.contains("\0"), !name.isEmpty, name.unicodeScalars.count <= 100 else {
            throw libraryError(L10n.text("Project names must be between 1 and 100 characters."))
        }
        let cleaned = name.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !cleaned.isEmpty else { throw libraryError(L10n.text("Enter a project name.")) }
        let package = generationRootURL.appendingPathComponent(cleaned + ".lisproject", isDirectory: true)
        return (name, package)
    }

    private let fm = FileManager.default
    private typealias Row = [String: Any]
    private final class Changes {
        var undo: [() throws -> Void] = []
        var discard: [URL] = []

        func move(_ source: URL, _ target: URL) throws {
            try FileManager.default.moveItem(at: source, to: target)
            undo.append { try FileManager.default.moveItem(at: target, to: source) }
        }
    }

    private func write<T>(_ body: (OpaquePointer, Changes) throws -> T) throws -> T {
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(databaseURL.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard result == SQLITE_OK, let database = handle else {
            let failure = error(handle)
            if let handle { sqlite3_close(handle) }
            throw failure
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 3000)
        guard sqlite3_exec(database, "PRAGMA foreign_keys = ON", nil, nil, nil) == SQLITE_OK,
              sqlite3_exec(database, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else { throw error(database) }
        let changes = Changes()
        do {
            let value = try body(database, changes)
            guard sqlite3_exec(database, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw error(database) }
            for url in changes.discard {
                do { try fm.removeItem(at: url) }
                catch { NSLog("Library cleanup failed at %@: %@", url.path, error.localizedDescription) }
            }
            return value
        } catch {
            var failures = [String]()
            for undo in changes.undo.reversed() {
                do { try undo() } catch { failures.append(error.localizedDescription) }
            }
            sqlite3_exec(database, "ROLLBACK", nil, nil, nil)
            if !failures.isEmpty { throw libraryError(([error.localizedDescription] + failures).joined(separator: "\n")) }
            throw error
        }
    }

    private var timestamp: String {
        ISO8601DateFormatter.studio.string(from: Date()).replacingOccurrences(of: "Z", with: "+00:00")
    }

    private func manifest(id: String, name: String, now: String) throws -> Data {
        let manifest: [String: Any] = ["format": "Local Image Studio Project", "version": 2, "id": id,
                                       "name": name, "storage": "Lossless PNG originals; central SQLite metadata", "updated_at": now]
        return try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
    }

    func createProject(name rawName: String) throws -> ProjectInfo {
        let (name, package) = try validatedName(rawName)
        return try write { database, changes in
            guard !fm.fileExists(atPath: package.path) else {
                throw libraryError(L10n.text("A project package with that name already exists."))
            }
            guard try rows("SELECT id FROM projects WHERE name = ? COLLATE NOCASE OR package_path = ? COLLATE NOCASE", database: database, bindings: [name, package.path]).isEmpty else {
                throw libraryError(L10n.text("A project with that name already exists."))
            }
            try fm.createDirectory(at: generationRootURL, withIntermediateDirectories: true)
            guard mkdir(package.path, 0o755) == 0 else {
                if errno == EEXIST { throw libraryError(L10n.text("A project package with that name already exists.")) }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            changes.undo.append { try FileManager.default.removeItem(at: package) }
            try fm.createDirectory(at: package.appendingPathComponent("Images"), withIntermediateDirectories: false)
            let id = UUID().uuidString.lowercased()
            let now = timestamp
            try manifest(id: id, name: name, now: now).write(to: package.appendingPathComponent("project.json"), options: .atomic)
            _ = try rows("""
                INSERT INTO projects (id, name, package_path, archived, archive_path, created_at, updated_at)
                VALUES (?, ?, ?, 0, NULL, ?, ?)
                """, database: database, bindings: [id, name, package.path, now, now])
            return ProjectInfo(id: id, name: name, archived: false, generationCount: 0, videoCount: 0, createdAt: now, updatedAt: now)
        }
    }

    private func decode<T: Decodable>(_ rows: [[String: Any]], as type: T.Type) throws -> [T] {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode([T].self, from: JSONSerialization.data(withJSONObject: rows))
    }

    func snapshot() throws -> (generations: [Generation], projects: [ProjectInfo], videos: [VideoAsset]) {
        var database: OpaquePointer?
        // SQLite needs permission to initialize WAL shared-memory files when
        // the last writer has closed them. Query-only mode prevents row writes.
        let result = sqlite3_open_v2(databaseURL.path, &database, SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX, nil)
        guard result == SQLITE_OK, let database else {
            let failure = error(database)
            if let database { sqlite3_close(database) }
            throw failure
        }
        defer { sqlite3_close(database) }
        sqlite3_busy_timeout(database, 3000)
        guard sqlite3_exec(database, "PRAGMA query_only = ON", nil, nil, nil) == SQLITE_OK else { throw error(database) }
        guard sqlite3_exec(database, "BEGIN", nil, nil, nil) == SQLITE_OK else { throw error(database) }
        defer { sqlite3_exec(database, "ROLLBACK", nil, nil, nil) }

        let images = try readImages(database)
        let projectRows = try rows("""
            SELECT p.id, p.name, p.archived, p.created_at, p.updated_at,
                   (SELECT count(*) FROM generations g WHERE g.project_id = p.id) AS generation_count,
                   (SELECT count(*) FROM videos v WHERE v.project_id = p.id) AS video_count
            FROM projects p ORDER BY p.archived, p.name COLLATE NOCASE
            """, database: database).map { row -> [String: Any] in
                var row = row
                row["archived"] = (row["archived"] as? Int64 ?? 0) != 0
                return row
            }
        let videoRows = try rows("""
            SELECT v.*, coalesce(p.archived, 0) AS archived
            FROM videos v LEFT JOIN projects p ON v.project_id = p.id ORDER BY v.created_at DESC
            """, database: database).map { row -> [String: Any] in
                guard let metadata = row["metadata"] as? String,
                      var values = try JSONSerialization.jsonObject(with: Data(metadata.utf8)) as? [String: Any] else {
                    throw error(database)
                }
                for key in ["id", "project_id", "parent_id", "source_generation_id", "video_path", "thumbnail_path", "imported_from", "created_at"] {
                    values[key] = row[key] ?? NSNull()
                }
                values["archived"] = (row["archived"] as? Int64 ?? 0) != 0
                return values
            }
        return (images, try decode(projectRows, as: ProjectInfo.self), try decode(videoRows, as: VideoAsset.self))
    }
}

extension NativeLibrary {
    enum Media: String {
        case image = "generations", video = "videos"
        var column: String { self == .image ? "image_path" : "video_path" }
        var folder: String { self == .image ? "Images" : "Videos" }
    }

    private func checked(_ path: String, under root: URL) throws -> URL {
        let url = URL(fileURLWithPath: path)
        let base = root
        guard !url.pathComponents.contains(".."), url.path.hasPrefix(base.path + "/") else { throw libraryError("Unexpected library path: \(path)") }
        // Check each existing component, including dangling links. Foundation
        // canonicalizes /private/tmp differently for missing destinations.
        var current = base
        for component in url.pathComponents.dropFirst(base.pathComponents.count) {
            current.appendPathComponent(component)
            var info = stat()
            if lstat(current.path, &info) != 0 {
                if errno == ENOENT { break }
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
            }
            if info.st_mode & S_IFMT == S_IFLNK { throw libraryError("Unexpected symbolic link: \(current.path)") }
        }
        return url
    }

    private func package(_ id: String, _ db: OpaquePointer, allowArchive: Bool = false) throws -> URL {
        guard let row = try rows("SELECT * FROM projects WHERE id=?", database: db, bindings: [id]).first,
              let path = row["package_path"] as? String else { throw libraryError("Project not found.") }
        if !allowArchive && row["archived"] as? Int64 == 1 { throw libraryError("Restore the project first.") }
        let url = try checked(path, under: generationRootURL)
        guard url.pathExtension == "lisproject", url.deletingLastPathComponent().path == generationRootURL.path else { throw libraryError("Invalid project package.") }
        return url
    }

    private func touch(_ id: String, _ db: OpaquePointer, _ changes: Changes) throws {
        let file = try package(id, db).appendingPathComponent("project.json")
        let previous = fm.fileExists(atPath: file.path) ? try Data(contentsOf: file) : nil
        let now = timestamp
        guard let name = try rows("UPDATE projects SET updated_at=? WHERE id=? RETURNING name",
                                  database: db, bindings: [now, id]).first?["name"] as? String else { throw error(db) }
        try manifest(id: id, name: name, now: now).write(to: file, options: .atomic)
        changes.undo.append {
            if let previous { try previous.write(to: file, options: .atomic) }
            else { try FileManager.default.removeItem(at: file) }
        }
    }

    func renameProject(_ id: String, name rawName: String) throws {
        let (name, target) = try validatedName(rawName)
        try write { db, changes in
            let old = try package(id, db)
            guard try rows("SELECT id FROM projects WHERE (name=? COLLATE NOCASE OR package_path=? COLLATE NOCASE) AND id<>?", database: db,
                           bindings: [name, target.path, id]).isEmpty else { throw libraryError("A project with that name already exists.") }
            if old.path != target.path {
                try changes.move(old, target)
                for (table, column) in [("generations","image_path"), ("generations","reference_image_path"), ("videos","video_path")] {
                    _ = try rows("""
                        UPDATE \(table) SET \(column)=? || substr(\(column),length(?)+1)
                        WHERE substr(\(column),1,length(?))=?
                        """, database: db, bindings: [target.path, old.path, old.path + "/", old.path + "/"])
                }
            }
            _ = try rows("UPDATE projects SET name=?, package_path=? WHERE id=?", database: db, bindings: [name, target.path, id])
            try touch(id, db, changes)
        }
    }

    func move(_ media: Media, id: String, to project: String?) throws {
        try write { db, changes in
            guard let row = try rows("SELECT * FROM \(media.rawValue) WHERE id=?", database: db, bindings: [id]).first,
                  let path = row[media.column] as? String else { throw libraryError("Library item not found.") }
            let origin = row["project_id"] as? String
            let sourceRoot = try origin.map { try package($0, db) } ?? generationRootURL
            let source = try checked(path, under: sourceRoot)
            guard try source.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw libraryError("Expected a media file.")
            }
            let base = try project.map { try package($0, db) } ?? generationRootURL
            let folder = project == nil && media == .image ? base : base.appendingPathComponent(media.folder)
            var target = try checked(folder.appendingPathComponent(source.lastPathComponent).path, under: base)
            if origin == project && source.path == target.path { return }
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            if fm.fileExists(atPath: target.path) {
                target = folder.appendingPathComponent(UUID().uuidString + "." + source.pathExtension)
            }
            try changes.move(source, target)
            _ = try rows("UPDATE \(media.rawValue) SET project_id=nullif(?,''), \(media.column)=? WHERE id=?",
                         database: db, bindings: [project ?? "", target.path, id])
            if media == .image {
                _ = try rows("UPDATE generations SET reference_image_path=? WHERE reference_source_id=?",
                             database: db, bindings: [target.path, id])
            }
            for affected in Set([origin, project].compactMap { $0 }) { try touch(affected, db, changes) }
        }
    }

    private func stage(_ url: URL, _ changes: Changes, directory: Bool = false) throws {
        guard fm.fileExists(atPath: url.path) else { return }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey])
        guard values.isSymbolicLink != true, (directory ? values.isDirectory : values.isRegularFile) == true else {
            throw libraryError("Unexpected library item at \(url.path)")
        }
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".lis-delete-" + UUID().uuidString)
        try changes.move(url, temporary)
        changes.discard.append(temporary)
    }

    private func remove(_ media: Media, id: String, db: OpaquePointer, changes: Changes, removingPackage: Bool) throws {
        guard let row = try rows("SELECT * FROM \(media.rawValue) WHERE id=?", database: db, bindings: [id]).first,
              let path = row[media.column] as? String else { throw libraryError("Library item not found.") }
        let project = row["project_id"] as? String
        let root = try project.map { try package($0, db, allowArchive: removingPackage) } ?? generationRootURL
        let file = try checked(path, under: root)
        if !removingPackage { try stage(file, changes) }
        if media == .image {
            _ = try rows("UPDATE generations SET parent_id=nullif(?,'') WHERE parent_id=?",
                         database: db, bindings: [row["parent_id"] as? String ?? "", id])
            _ = try rows("UPDATE generations SET reference_source_id=NULL, reference_image_path=NULL WHERE reference_source_id=?",
                         database: db, bindings: [id])
        } else {
            _ = try rows("UPDATE videos SET parent_id=NULL WHERE parent_id=?", database: db, bindings: [id])
        }
        _ = try rows("DELETE FROM \(media.rawValue) WHERE id=?", database: db, bindings: [id])
        let support = databaseURL.deletingLastPathComponent()
        if let thumbnail = row["thumbnail_path"] as? String, !thumbnail.isEmpty {
            try stage(checked(thumbnail, under: support.appendingPathComponent("Thumbnails")), changes)
        }
        if media == .image, !(row["reference_source_id"] is String), let ref = row["reference_image_path"] as? String,
           let saved = try? checked(ref, under: support.appendingPathComponent("References")),
           try rows("SELECT 1 FROM generations WHERE reference_image_path=? LIMIT 1", database: db, bindings: [ref]).isEmpty {
            try stage(saved, changes)
        }
    }

    func delete(_ media: Media, id: String) throws {
        try write { db, changes in
            try remove(media, id: id, db: db, changes: changes, removingPackage: false)
        }
    }

    private func archiveURL(_ folder: URL) throws -> URL {
        try checked(generationRootURL.appendingPathComponent("Archives")
            .appendingPathComponent(folder.lastPathComponent + ".zip").path, under: generationRootURL)
    }

    func projectLocation(_ id: String) throws -> URL {
        try write { db, _ in
            let folder = try package(id, db, allowArchive: true)
            if try rows("SELECT id FROM projects WHERE id=? AND archived=1", database: db, bindings: [id]).isEmpty {
                return folder
            }
            return try archiveURL(folder)
        }
    }

    func deleteProject(_ id: String) throws {
        try write { db, changes in
            let folder = try package(id, db, allowArchive: true)
            for media in [Media.video, .image] {
                for row in try rows("SELECT id FROM \(media.rawValue) WHERE project_id=?", database: db, bindings: [id]) {
                    if let key = row["id"] as? String {
                        try remove(media, id: key, db: db, changes: changes, removingPackage: true)
                    }
                }
            }
            if let row = try rows("SELECT archived, archive_path FROM projects WHERE id=?", database: db, bindings: [id]).first,
               row["archived"] as? Int64 == 1 {
                let archive = try archiveURL(folder)
                guard row["archive_path"] as? String == archive.path else { throw libraryError("Invalid project archive.") }
                try stage(archive, changes)
            } else {
                if fm.fileExists(atPath: folder.path) {
                    let file = try checked(folder.appendingPathComponent("project.json").path, under: folder)
                    let contents = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? Row
                    guard contents?["id"] as? String == id else { throw libraryError("Project manifest does not match the library.") }
                    try stage(folder, changes, directory: true)
                }
            }
            _ = try rows("DELETE FROM projects WHERE id=?", database: db, bindings: [id])
        }
    }
}

extension NativeLibrary {
    func setArchived(_ archived: Bool, id: String) throws {
        let scratch = generationRootURL.appendingPathComponent(".lis-archive-" + UUID().uuidString)
        try fm.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: scratch) }
        try write { db, changes in
            let folder = try package(id, db, allowArchive: true)
            let archive = try archiveURL(folder)
            guard let row = try rows("SELECT archived, archive_path FROM projects WHERE id=?", database: db, bindings: [id]).first,
                  (row["archived"] as? Int64 == 1) != archived else { return }
            let candidate = scratch.appendingPathComponent(archived ? archive.lastPathComponent : folder.lastPathComponent)
            guard !fm.fileExists(atPath: (archived ? archive : folder).path) else {
                throw libraryError("The project destination already exists.")
            }
            if !archived {
                guard row["archive_path"] as? String == archive.path else { throw libraryError("Unexpected archive location.") }
                try ProjectArchive.restore(zip: archive, to: candidate)
            }
            let source = archived ? folder : candidate
            let file = try checked(source.appendingPathComponent("project.json").path, under: source)
            let contents = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? Row
            guard contents?["id"] as? String == id else { throw libraryError("Project manifest does not match the library.") }
            let paths = try rows("""
                SELECT image_path AS path FROM generations WHERE project_id=?
                UNION ALL SELECT video_path AS path FROM videos WHERE project_id=?
                """, database: db, bindings: [id, id])
            for item in paths {
                guard let path = item["path"] as? String, path.hasPrefix(folder.path + "/") else {
                    throw libraryError("Unexpected media location.")
                }
                let media = try checked(source.path + path.dropFirst(folder.path.count), under: source)
                guard try media.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                    throw libraryError("Missing project file: \(path)")
                }
            }
            if archived {
                try touch(id, db, changes)
                try fm.createDirectory(at: archive.deletingLastPathComponent(), withIntermediateDirectories: true)
                try ProjectArchive.create(package: folder, at: candidate)
                try changes.move(candidate, archive)
                try stage(folder, changes, directory: true)
                _ = try rows("UPDATE projects SET archived=1, archive_path=? WHERE id=?", database: db, bindings: [archive.path, id])
            } else {
                try fm.createDirectory(at: candidate.appendingPathComponent("Images"), withIntermediateDirectories: true)
                try changes.move(candidate, folder)
                try stage(archive, changes)
                _ = try rows("UPDATE projects SET archived=0, archive_path=NULL WHERE id=?", database: db, bindings: [id])
                try touch(id, db, changes)
            }
        }
    }
}

extension NativeLibrary {
    private func backup(_ db: OpaquePointer) throws {
        let directory = databaseURL.deletingLastPathComponent().appendingPathComponent("Backups")
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent("before-video-" + UUID().uuidString + ".sqlite3")
        var dest: OpaquePointer?
        defer { sqlite3_close(dest) }
        guard sqlite3_open(target.path, &dest) == SQLITE_OK, let dest,
              let copy = sqlite3_backup_init(dest, "main", db, "main") else { throw error(dest) }
        let status = sqlite3_backup_step(copy, -1)
        let result = sqlite3_backup_finish(copy)
        guard status == SQLITE_DONE, result == SQLITE_OK,
              try rows("PRAGMA integrity_check", database: dest).first?["integrity_check"] as? String == "ok" else {
            throw libraryError("Failed to verify the library backup. Migration stopped.")
        }
    }

    func initialize() throws {
        let support = databaseURL.deletingLastPathComponent()
        for folder in [support, loraDirectory, support.appendingPathComponent("Thumbnails"),
                       support.appendingPathComponent("References"), generationRootURL.appendingPathComponent("Archives")] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let existing = fm.fileExists(atPath: databaseURL.path)
        var handle: OpaquePointer?
        defer { sqlite3_close(handle) }
        guard sqlite3_open(databaseURL.path, &handle) == SQLITE_OK, let db = handle else { throw error(handle) }
        sqlite3_busy_timeout(db, 5000)
        let version = try rows("PRAGMA user_version", database: db).first?["user_version"] as? Int64 ?? 0
        guard version <= 4 else { throw libraryError("This library requires a newer version of Local Image Studio.") }
        let hasVideos = try !rows("SELECT name FROM sqlite_master WHERE name='videos'", database: db).isEmpty
        if existing && (version < 4 || !hasVideos) {
            try backup(db)
        }
        _ = try rows("PRAGMA journal_mode=WAL", database: db)
        try write { db, _ in
            let schema = """
                CREATE TABLE IF NOT EXISTS generations (
                    id TEXT PRIMARY KEY,
                    image_path TEXT NOT NULL,
                    thumbnail_path TEXT,
                    prompt TEXT NOT NULL,
                    model_id TEXT NOT NULL,
                    model_label TEXT NOT NULL,
                    quantization INTEGER,
                    seed INTEGER NOT NULL,
                    width INTEGER NOT NULL,
                    height INTEGER NOT NULL,
                    steps INTEGER NOT NULL,
                    generation_time REAL NOT NULL,
                    seconds_per_image REAL NOT NULL,
                    steps_per_second REAL NOT NULL,
                    peak_memory_bytes INTEGER,
                    gpu_utilization REAL,
                    tokens_per_second REAL,
                    time_to_first_token REAL,
                    token_count INTEGER,
                    reference_used INTEGER NOT NULL DEFAULT 0,
                    lora_name TEXT,
                    lora_scale REAL,
                    created_at TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS generations_created_at_idx
                    ON generations(created_at DESC);
                CREATE TABLE IF NOT EXISTS projects (
                    id TEXT PRIMARY KEY,
                    name TEXT NOT NULL UNIQUE COLLATE NOCASE,
                    package_path TEXT NOT NULL,
                    archived INTEGER NOT NULL DEFAULT 0,
                    archive_path TEXT,
                    created_at TEXT NOT NULL,
                    updated_at TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS projects_name_idx ON projects(name COLLATE NOCASE);
                CREATE TABLE IF NOT EXISTS videos (
                    id TEXT PRIMARY KEY,
                    project_id TEXT REFERENCES projects(id),
                    parent_id TEXT,
                    source_generation_id TEXT,
                    video_path TEXT NOT NULL,
                    thumbnail_path TEXT NOT NULL,
                    imported_from TEXT UNIQUE,
                    created_at TEXT NOT NULL,
                    metadata TEXT NOT NULL
                );
                CREATE INDEX IF NOT EXISTS videos_project ON videos(project_id);
                CREATE INDEX IF NOT EXISTS videos_created ON videos(created_at);
                """
            guard sqlite3_exec(db, schema, nil, nil, nil) == SQLITE_OK else { throw error(db) }
            let columns = Set(try rows("PRAGMA table_info(generations)", database: db).compactMap { $0["name"] as? String })
            let additions = [
                "parent_id TEXT", "project_id TEXT", "original_prompt TEXT", "improved_prompt TEXT",
                "prompt_improvement_model TEXT", "prompt_improvement_strength TEXT", "prompt_helper_time REAL",
                "reference_source_id TEXT", "reference_image_path TEXT", "variant_group_id TEXT",
                "variant_index INTEGER NOT NULL DEFAULT 1", "variant_count INTEGER NOT NULL DEFAULT 1",
                "generation_group_id TEXT", "upscale_source_width INTEGER NOT NULL DEFAULT 0",
                "upscale_source_height INTEGER NOT NULL DEFAULT 0", "upscale_scale_factor TEXT",
                "upscale_model_variant TEXT", "upscale_precision TEXT"
            ]
            for field in additions where !columns.contains(String(field.prefix { $0 != " " })) {
                _ = try rows("ALTER TABLE generations ADD COLUMN " + field, database: db)
            }
            let migrate = """
                UPDATE generations SET original_prompt=coalesce(original_prompt,prompt),
                    improved_prompt=coalesce(improved_prompt,prompt), variant_group_id=coalesce(variant_group_id,id),
                    generation_group_id=coalesce(generation_group_id,id)
                WHERE original_prompt IS NULL OR improved_prompt IS NULL OR variant_group_id IS NULL OR generation_group_id IS NULL;
                UPDATE generations AS g SET reference_image_path=s.image_path FROM generations AS s
                WHERE g.reference_source_id=s.id AND g.reference_image_path IS NOT s.image_path;
                PRAGMA user_version=4;
                """
            guard sqlite3_exec(db, migrate, nil, nil, nil) == SQLITE_OK else { throw error(db) }
            for row in try rows("SELECT * FROM projects WHERE archived=0", database: db) {
                guard let id = row["id"] as? String, let name = row["name"] as? String,
                      let updated = row["updated_at"] as? String else { throw error(db) }
                let folder = try package(id, db)
                let file = folder.appendingPathComponent("project.json")
                if !fm.fileExists(atPath: file.path) {
                    try fm.createDirectory(at: folder.appendingPathComponent("Images"), withIntermediateDirectories: true)
                    try manifest(id: id, name: name, now: updated).write(to: file, options: .withoutOverwriting)
                }
            }
        }
    }

    var loraDirectory: URL { databaseURL.deletingLastPathComponent().appendingPathComponent("LoRAs") }

    func loras() throws -> [LoRAInfo] {
        try fm.contentsOfDirectory(at: loraDirectory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "safetensors" }
            .sorted { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }
            .map { url in
                let path = url.resolvingSymlinksInPath().path
                let digest = SHA256.hash(data: Data(path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
                return LoRAInfo(id: digest, name: url.deletingPathExtension().lastPathComponent)
            }
    }
}

enum LocalModels {
    private struct Entry {
        let id: String
        let label: String
        let tagline: String
        let size: String
        let repository: String
        let required: [String]

        var cache: URL {
            let root = ProcessInfo.processInfo.environment["HF_HUB_CACHE"].map { URL(fileURLWithPath: $0) }
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".cache/huggingface/hub")
            return root.appendingPathComponent("models--" + repository.replacingOccurrences(of: "/", with: "--"))
        }

        var installed: Bool {
            guard let revision = try? String(contentsOf: cache.appendingPathComponent("refs/main"), encoding: .utf8)
                .trimmingCharacters(in: .whitespacesAndNewlines), !revision.isEmpty else { return false }
            let snapshot = cache.appendingPathComponent("snapshots").appendingPathComponent(revision)
            return required.allSatisfy { LocalModels.isFile(snapshot.appendingPathComponent($0)) }
        }
    }

    private static let flux = ["transformer/config.json", "text_encoder/config.json", "vae/config.json"]
    private static let entries = [
        Entry(id: "flux2_klein_4b", label: "FLUX.2 Klein 4B", tagline: "Fast", size: "15 GB",
              repository: "black-forest-labs/FLUX.2-klein-4B", required: flux),
        Entry(id: "flux2_klein_9b", label: "FLUX.2 Klein 9B", tagline: "Quality", size: "32 GB",
              repository: "black-forest-labs/FLUX.2-klein-9B", required: flux),
        Entry(id: "seedvr2_7b", label: "SeedVR2 7B", tagline: "Upscale", size: "14 GB",
              repository: "numz/SeedVR2_comfyUI", required: ["seedvr2_ema_7b_fp16.safetensors", "ema_vae_fp16.safetensors"]),
        Entry(id: "krea2_turbo", label: "Krea 2 Turbo", tagline: "12B · q8", size: "33 GB",
              repository: "krea/Krea-2-Turbo", required: ["turbo.safetensors", "tokenizer/tokenizer.json",
              "text_encoder/config.json", "text_encoder/model.safetensors", "vae/config.json", "vae/diffusion_pytorch_model.safetensors"])
    ]

    private static func isFile(_ url: URL) -> Bool {
        var directory: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &directory) && !directory.boolValue
    }

    static func cache(_ id: String) -> URL? { entries.first { $0.id == id }?.cache }

    static func discover() -> [ModelInfo] {
        entries.map { entry in
            ModelInfo(id: entry.id, label: entry.label, purpose: entry.id == "seedvr2_7b" ? "upscale" : "generation",
                      tagline: entry.tagline, status: entry.installed ? "Installed" : "Not Installed", approxSize: entry.size)
        }
    }

    static var video: VideoCapabilities {
        let root = ProcessInfo.processInfo.environment["LIS_LTX_ROOT"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("LTX25-MLX")
        let weights = ["transformer-distilled", "text_encoder", "connector", "vae_encoder_conv", "vae_decoder_conv",
                       "audio_vae", "vocoder", "spatial_upscaler_x2_v1_0"]
        let available = ["python", "ffmpeg", "ffprobe"].allSatisfy { isFile(root.appendingPathComponent(".venv/bin/" + $0)) }
            && weights.allSatisfy { isFile(root.appendingPathComponent("models/ltx-2.5-mlx-q8/" + $0 + ".safetensors")) }
        return VideoCapabilities(available: available, model: "LTX-2.5 distilled · Q8",
            notice: available ? nil : "The existing LTX runtime, FFmpeg or local Q8 files are missing.",
            aiUpscaleNotice: "AI video upscaling is not enabled: the installed SeedVR2 adapter processes still images; temporal quality has not been validated.")
    }
}

struct ImagePlan {
    let id: String
    let upscale: Bool
    let params: Fields
    let metadata: Fields
    let ids: [String]
    let outputs: [URL]
    let thumbnails: [URL]
    let upload: URL?
}

extension NativeLibrary {
    private var support: URL { databaseURL.deletingLastPathComponent() }

    func mediaFolder(_ project: String?, _ media: Media) throws -> URL {
        try write { db, _ in
            let root = try project.map { try package($0, db) } ?? generationRootURL
            if project == nil && media == .image { return root }
            let folder = try checked(root.appendingPathComponent(media.folder).path, under: root)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        }
    }

    private func imageRow(_ id: String) throws -> Row {
        try write { db, _ in
            guard let row = try rows("SELECT * FROM generations WHERE id=?", database: db, bindings: [id]).first else {
                throw libraryError("Source generation not found.")
            }
            return row
        }
    }

    func imagePath(_ id: String) throws -> String {
        guard let path = try imageRow(id)["image_path"] as? String, fm.fileExists(atPath: path) else {
            throw libraryError("Source image is missing.")
        }
        return path
    }

    func planImage(_ input: Fields, id: String, upscale: Bool) throws -> ImagePlan {
        let modelID = upscale ? "seedvr2_7b" : input["model_id"] as? String ?? ""
        guard let model = LocalModels.discover().first(where: { $0.id == modelID && $0.supportsGeneration != upscale }),
              model.status == "Installed" else { throw libraryError("That model is not installed in the existing Hugging Face cache.") }
        let project = input["project_id"] as? String
        let folder = try mediaFolder(project, .image)
        let count = upscale ? 1 : input["variant_count"] as? Int ?? 1
        let seed = (input["random_seed"] as? Bool ?? !upscale) ? Int.random(in: 0...1_000_000_000) : input["seed"] as? Int ?? 42
        guard [1,2,4].contains(count), (0...Int(Int32.max)).contains(seed) else { throw libraryError("Invalid seed or variant count.") }
        let ids = (0..<count).map { _ in UUID().uuidString.lowercased() }
        let clock = DateFormatter()
        clock.locale = Locale(identifier: "en_US_POSIX")
        clock.dateFormat = "yyyy-MM-dd_HHmmss"
        let prefix = clock.string(from: Date()) + (upscale ? "_upscale_" : "_")
        let outputs = ids.map { folder.appendingPathComponent(prefix + $0.prefix(8) + ".png") }
        let thumbnails = ids.map { support.appendingPathComponent("Thumbnails/" + $0 + ".jpg") }
        var metadata: Fields = ["model_id": model.id, "model_label": model.label,
            "generation_group_id": UUID().uuidString.lowercased(), "variant_group_id": UUID().uuidString.lowercased(),
            "variant_count": count]
        metadata["project_id"] = project
        let quant = input["quantization"].map { String(describing: $0).lowercased() } ?? (modelID == "krea2_turbo" ? "8" : "none")
        guard ["none","4","6","8"].contains(quant) else { throw libraryError("Invalid quantization.") }
        metadata["quantization"] = Int(quant)
        var params: Fields = ["quantization": Int(quant) as Any? ?? NSNull()]
        var upload: URL?
        if upscale {
            let source = input["source_generation_id"] as? String ?? ""
            let row = try imageRow(source)
            let scale = input["scale"] as? String ?? "2x"
            let softness = input["softness"] as? Double ?? 0.5
            guard ["2x", "4x"].contains(scale), (0...1).contains(softness) else { throw libraryError("Invalid upscale settings.") }
            params["image_path"] = try imagePath(source)
            params["output_path"] = outputs[0].path
            params["resolution"] = scale
            params["softness"] = softness
            params["seed"] = seed
            metadata["parent_id"] = source
            metadata["prompt"] = "Upscale \(scale) — SeedVR2 7B"
            metadata["original_prompt"] = "Upscale \(scale) from source"
            metadata["steps"] = 1
            metadata["upscale_source_width"] = row["width"]
            metadata["upscale_source_height"] = row["height"]
            metadata["upscale_scale_factor"] = scale.replacingOccurrences(of: "x", with: "×")
            metadata["upscale_model_variant"] = "7B"
            metadata["upscale_precision"] = "FP16"
        } else {
            let prompt = input["prompt"] as? String ?? ""
            let width = input["width"] as? Int ?? 1024, height = input["height"] as? Int ?? 1024
            let steps = input["steps"] as? Int ?? 4
            guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, prompt.unicodeScalars.count <= 10000,
                  [width,height].allSatisfy({ (256...2048).contains($0) && $0 % 16 == 0 }),
                  (1...100).contains(steps) else { throw libraryError("Invalid prompt, dimensions or steps.") }
            if let parent = input["parent_id"] as? String { _ = try imageRow(parent); metadata["parent_id"] = parent }
            params["model_id"] = modelID
            params["prompt"] = prompt
            params["width"] = width
            params["height"] = height
            params["steps"] = steps
            params["outputs"] = outputs.map(\.path)
            params["seeds"] = (0..<count).map { seed + $0 }
            params["unload_after"] = modelID == "krea2_turbo" && input["model_retention"] as? String != "keep"
            metadata["prompt"] = prompt
            metadata["improved_prompt"] = prompt
            metadata["original_prompt"] = input["pre_enhancement_prompt"] as? String ?? prompt
            metadata["steps"] = steps
            if let metrics = input["native_translation_metrics"] as? Fields {
                metadata["prompt_improvement_model"] = metrics["model"]
                metadata["tokens_per_second"] = metrics["tokens_per_second"]
                metadata["token_count"] = metrics["token_count"]
                metadata["prompt_helper_time"] = metrics["total_time"]
            }
            if let key = input["lora_id"] as? String {
                let scale = input["lora_scale"] as? Double ?? 1
                guard let lora = try loras().first(where: { $0.id == key }), (0...2).contains(scale) else {
                    throw libraryError("The selected LoRA is no longer available.")
                }
                params["lora_paths"] = [loraDirectory.appendingPathComponent(lora.name + ".safetensors").path]
                params["lora_scales"] = [scale]
                metadata["lora_name"] = lora.name
                metadata["lora_scale"] = scale
            }
            var reference: String?
            let references = support.appendingPathComponent("References")
            if let source = input["reference_generation_id"] as? String {
                reference = try imagePath(source)
                metadata["reference_source_id"] = source
            } else if let saved = input["reference_path"] as? String {
                reference = try checked(saved, under: references).path
            } else if let encoded = input["reference_data"] as? String {
                let parts = encoded.components(separatedBy: ";base64,")
                guard parts.count == 2, let ext = ["data:image/png":"png","data:image/jpeg":"jpg","data:image/webp":"webp"][parts[0]],
                      let data = Data(base64Encoded: parts[1]), data.count <= 30 * 1024 * 1024,
                      CGImageSourceCreateWithData(data as CFData, nil) != nil else { throw libraryError("Invalid reference image.") }
                let target = references.appendingPathComponent(id + "." + ext)
                guard modelID != "krea2_turbo" else { throw libraryError("Krea reference editing is unavailable.") }
                try data.write(to: target, options: .withoutOverwriting)
                upload = target
                reference = target.path
            }
            if let reference {
                guard modelID != "krea2_turbo", fm.fileExists(atPath: reference) else { throw libraryError("Reference image unavailable.") }
                metadata["reference_used"] = 1
                metadata["reference_image_path"] = reference
                params["reference_paths"] = [reference]
            }
        }
        return ImagePlan(id: id, upscale: upscale, params: params, metadata: metadata, ids: ids,
                         outputs: outputs, thumbnails: thumbnails, upload: upload)
    }

    func discard(_ plan: ImagePlan) {
        for file in plan.outputs + plan.thumbnails + [plan.upload].compactMap({ $0 }) { try? fm.removeItem(at: file) }
    }

    // Keys are internal schema columns only. Values are bound and SQLite applies column affinity.
    private func insert(_ fields: Fields, into table: String, db: OpaquePointer) throws {
        let keys = fields.keys.sorted()
        let values = keys.map { String(describing: fields[$0]!) }
        let placeholders = keys.map { _ in "?" }.joined(separator: ",")
        _ = try rows("INSERT INTO \(table) (\(keys.joined(separator: ","))) VALUES (\(placeholders))", database: db, bindings: values)
    }

    func saveImages(_ plan: ImagePlan, result: Fields) throws -> [Generation] {
        let results = plan.upscale ? [result] : result["results"] as? [Fields] ?? []
        guard results.count == plan.ids.count else { throw libraryError("Incomplete worker output.") }
        var records = [Fields]()
        for (i, item) in results.enumerated() {
            let output = plan.outputs[i]
            guard (item[plan.upscale ? "output_path" : "output"] as? String) == output.path,
                  let image = CGImageSourceCreateWithURL(output as CFURL, nil),
                  let properties = CGImageSourceCopyPropertiesAtIndex(image, 0, nil) as? Fields,
                  let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
                  let thumb = CGImageSourceCreateThumbnailAtIndex(image, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 360,
                    kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary),
                  let target = CGImageDestinationCreateWithURL(plan.thumbnails[i] as CFURL, "public.jpeg" as CFString, 1, nil) else {
                throw libraryError("The worker returned an unreadable image.")
            }
            CGImageDestinationAddImage(target, thumb, nil)
            guard CGImageDestinationFinalize(target) else { throw libraryError("Could not save the image thumbnail.") }
            var row = plan.metadata
            row["id"] = plan.ids[i]
            row["image_path"] = output.path
            row["thumbnail_path"] = plan.thumbnails[i].path
            row["width"] = width
            row["height"] = height
            row["variant_index"] = i + 1
            row["seed"] = item["seed"] ?? plan.params["seed"]
            let elapsed = max(0.001, item["generation_time"] as? Double ?? 0)
            row["generation_time"] = elapsed
            row["seconds_per_image"] = elapsed
            row["steps_per_second"] = Double(row["steps"] as? Int ?? 1) / elapsed
            row["peak_memory_bytes"] = item["peak_memory_bytes"] as? Int64
            row["created_at"] = timestamp
            records.append(row)
        }
        return try write { db, _ in
            for row in records { try insert(row, into: "generations", db: db) }
            let images = try readImages(db, ids: plan.ids)
            return try plan.ids.map { id in
                guard let image = images.first(where: { $0.id == id }) else { throw error(db) }
                return image
            }
        }
    }
}

extension NativeLibrary {
    private func readImages(_ database: OpaquePointer, ids: [String] = []) throws -> [Generation] {
        let filter = ids.isEmpty ? "" : "WHERE id IN (" + ids.map { _ in "?" }.joined(separator: ",") + ")"
        let imageRows = try rows("""
            SELECT id, parent_id, project_id,
                   coalesce(nullif(original_prompt, ''), prompt) AS original_prompt,
                   coalesce(nullif(improved_prompt, ''), prompt) AS improved_prompt,
                   prompt_improvement_model, prompt_improvement_strength,
                   tokens_per_second, time_to_first_token, token_count, prompt_helper_time,
                   model_id, model_label AS model, quantization,
                   CASE WHEN quantization IS NULL THEN 'None' ELSE 'Q' || quantization END AS quantization_label,
                   seed, width, height, steps, round(generation_time, 3) AS generation_time,
                   round(seconds_per_image, 3) AS seconds_per_image, round(steps_per_second, 3) AS steps_per_second,
                   peak_memory_bytes, gpu_utilization, reference_used, reference_source_id, reference_image_path,
                   lora_name, lora_scale, variant_group_id, variant_index, variant_count, generation_group_id,
                   created_at, image_path, thumbnail_path,
                   coalesce(upscale_source_width, 0) AS upscale_source_width,
                   coalesce(upscale_source_height, 0) AS upscale_source_height,
                   upscale_scale_factor, upscale_model_variant, upscale_precision
            FROM generations \(filter) ORDER BY created_at DESC LIMIT 500
            """, database: database, bindings: ids).map { row -> [String: Any] in
                var row = row
                row["reference_used"] = (row["reference_used"] as? Int64 ?? 0) != 0
                row["prompt_helper"] = [
                    "model": row["prompt_improvement_model"] ?? NSNull(),
                    "tokens_per_second": row["tokens_per_second"] ?? NSNull(),
                    "time_to_first_token": row["time_to_first_token"] ?? NSNull(),
                    "token_count": row["token_count"] ?? NSNull(),
                    "total_time": row["prompt_helper_time"] ?? NSNull()
                ]
                let path = row["image_path"] as? String ?? ""
                row["filename"] = URL(fileURLWithPath: path).lastPathComponent
                var directory: ObjCBool = false
                let exists = FileManager.default.fileExists(atPath: path, isDirectory: &directory)
                row["archived"] = !exists || directory.boolValue
                return row
            }
        return try decode(imageRows, as: Generation.self)
    }
}

extension NativeLibrary {
    var supportFolder: URL { support }

    func copyVideoReference(_ source: URL) throws -> URL {
        let target = support.appendingPathComponent("References/" + UUID().uuidString + ".png")
        guard let input = CGImageSourceCreateWithURL(source as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(input, 0, nil) as? Fields,
              let width = properties[kCGImagePropertyPixelWidth as String] as? Int,
              let height = properties[kCGImagePropertyPixelHeight as String] as? Int,
              width > 0, height > 0, width <= 80_000_000 / height,
              let image = CGImageSourceCreateThumbnailAtIndex(input, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: max(width, height),
                kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary),
              let destination = CGImageDestinationCreateWithURL(target as CFURL, "public.png" as CFString, 1, nil) else {
            throw libraryError("Cannot load video reference image.")
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            try? fm.removeItem(at: target)
            throw libraryError("Cannot save video reference image.")
        }
        return target
    }

    func saveVideo(id: String, path: URL, thumbnail: URL, project: String?, parent: String?, source: String?,
                   original: String?, created: String?, metadata: Fields) throws -> VideoAsset {
        let data = try JSONSerialization.data(withJSONObject: metadata)
        let now = timestamp
        var fields: Fields = ["id": id, "video_path": path.path, "thumbnail_path": thumbnail.path,
                              "created_at": created ?? now, "metadata": String(decoding: data, as: UTF8.self)]
        fields["project_id"] = project
        fields["parent_id"] = parent
        fields["imported_from"] = original
        fields["source_generation_id"] = source
        var values = metadata.merging(fields) { _, new in new }
        values["archived"] = false
        let asset = try decode([values], as: VideoAsset.self)[0]
        try write { db, changes in
            try insert(fields, into: "videos", db: db)
            if let project { try touch(project, db, changes) }
        }
        return asset
    }
}
