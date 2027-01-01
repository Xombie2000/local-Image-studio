import SQLite3
import Foundation

@main struct NativeBackendTests {
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        let library = NativeLibrary(databaseURL: root.appendingPathComponent("Support/history.sqlite3"),
                                    generationRootURL: root.appendingPathComponent("Pictures"))
        try await library.initialize()
        if CommandLine.arguments.last == "legacy" {
            let snapshot = try await library.snapshot()
            guard let entry = snapshot.generations.first else { fatalError("Legacy image missing") }
            precondition(entry.originalPrompt == "雪" && entry.improvedPrompt == "雪" && entry.variantCount == 1)
            try await library.initialize()
            let backups = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("Support/Backups").path)
            precondition(backups.filter { $0.hasSuffix(".sqlite3") }.count == 1, String(describing: backups))
            print("PASS: legacy schema upgrade, prompt backfill and idempotence")
            return
        }
        if CommandLine.arguments.count > 2 {
            let snapshot = try await library.snapshot()
            let old = snapshot.projects.first { $0.name == "旧形式" }!
            try await library.setArchived(false, id: old.id)
            let native = snapshot.projects.first { $0.name == "写真" }!
            try await library.setArchived(true, id: native.id)
            let zip = try await library.projectLocation(native.id)
            let original = try Data(contentsOf: zip)
            try Data(contentsOf: root.appendingPathComponent("unsafe.zip")).write(to: zip)
            do {
                try await library.setArchived(false, id: native.id)
                preconditionFailure("Archive traversal accepted")
            } catch { precondition(error.localizedDescription.contains("Unsafe archive")) }
            precondition(!FileManager.default.fileExists(atPath: root.appendingPathComponent("Pictures/escape").path))
            try Data([0]).write(to: zip)
            do {
                try await library.setArchived(false, id: native.id)
                preconditionFailure("Corrupt archive accepted")
            } catch {}
            let stillArchived = try await library.snapshot()
            precondition(stillArchived.projects.first { $0.id == native.id }!.archived)
            try original.write(to: zip)
            try await library.setArchived(false, id: native.id)
            try await library.setArchived(true, id: native.id)
            return
        }
        let before = try await library.snapshot()
        precondition(before.projects.isEmpty)
        let project = try await library.createProject(name: "  Swift 日本語  ")
        precondition(project.name == "Swift 日本語")
        let package = root.appendingPathComponent("Pictures/Swift 日本語.lisproject")
        precondition(FileManager.default.fileExists(atPath: package.appendingPathComponent("Images").path))
        let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: package.appendingPathComponent("project.json"))) as? [String: Any]
        precondition(manifest?["id"] as? String == project.id)
        do {
            _ = try await library.createProject(name: "Swift 日本語")
            preconditionFailure("Duplicate project was accepted")
        } catch {}
        do {
            _ = try await library.createProject(name: "...")
            preconditionFailure("Invalid project name was accepted")
        } catch {}
        let after = try await library.snapshot()
        precondition(after.projects == [project] && after.generations.isEmpty && after.videos.isEmpty)
        var db: OpaquePointer?
        precondition(sqlite3_open(root.appendingPathComponent("Support/history.sqlite3").path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        func sql(_ statement: String) {
            if sqlite3_exec(db, statement, nil, nil, nil) != SQLITE_OK {
                fatalError(String(cString: sqlite3_errmsg(db)))
            }
        }
        let fm = FileManager.default
        let pictures = root.appendingPathComponent("Pictures")
        let image = pictures.appendingPathComponent("sample.png")
        let original = root.appendingPathComponent("original.mov")
        let video = pictures.appendingPathComponent("Videos/sample.mov")
        try fm.createDirectory(at: video.deletingLastPathComponent(), withIntermediateDirectories: true)
        for file in [image, original, video, pictures.appendingPathComponent("child.png")] {
            try Data([1]).write(to: file)
        }
        sql("""
            INSERT INTO generations(id,image_path,prompt,model_id,model_label,seed,width,height,steps,generation_time,
                seconds_per_image,steps_per_second,created_at,variant_index,variant_count)
            VALUES ('a','\(image.path)','a','x','x',1,1,1,1,1,1,1,'now',0,1),
                   ('b','\(pictures.path)/child.png','b','x','x',1,1,1,1,1,1,1,'now',0,1);
            UPDATE generations SET parent_id='a', reference_source_id='a', reference_image_path='\(image.path)' WHERE id='b';
            INSERT INTO videos(id,video_path,thumbnail_path,imported_from,created_at,metadata)
            VALUES ('v','\(video.path)','\(root.path)/Support/Thumbnails/v.jpg','\(original.path)','now',
                '{"prompt":"","model":"x","duration":1,"frames":1,"fps":1,"width":1,"height":1,"mode":"test"}');
            CREATE TRIGGER fail BEFORE UPDATE ON generations BEGIN SELECT RAISE(ABORT,'forced failure'); END;
            """)
        do {
            try await library.move(.image, id: "a", to: project.id)
            preconditionFailure("Expected rollback")
        } catch { precondition(error.localizedDescription.contains("forced failure")) }
        precondition(fm.fileExists(atPath: image.path))
        sql("DROP TRIGGER fail")
        let link = package.appendingPathComponent("Videos")
        try fm.createSymbolicLink(at: link, withDestinationURL: root)
        do {
            try await library.move(.video, id: "v", to: project.id)
            preconditionFailure("Accepted symlink outside package")
        } catch { precondition(error.localizedDescription.contains("symbolic link")) }
        try fm.removeItem(at: link)
        let collision = package.appendingPathComponent("Images/sample.png")
        try Data([2]).write(to: collision)
        try await library.move(.image, id: "a", to: project.id)
        let preserved = try Data(contentsOf: collision)
        precondition(preserved == Data([2]))
        try await library.move(.video, id: "v", to: project.id)
        try await library.renameProject(project.id, name: "日本語 %_")
        let moved = try await library.snapshot()
        let parent = moved.generations.first { $0.id == "a" }!
        precondition(parent.imagePath.contains("日本語 %_.lisproject/Images/") && !parent.archived)
        precondition(moved.generations.first { $0.id == "b" }?.referenceImagePath == parent.imagePath)
        precondition(fm.fileExists(atPath: moved.videos[0].videoPath))
        try await library.move(.video, id: "v", to: nil)
        try await library.delete(.video, id: "v")
        precondition(fm.fileExists(atPath: original.path) && !fm.fileExists(atPath: video.path))
        sql("CREATE TRIGGER fail BEFORE DELETE ON projects BEGIN SELECT RAISE(ABORT,'forced failure'); END")
        do {
            try await library.deleteProject(project.id)
            preconditionFailure("Expected delete rollback")
        } catch { precondition(error.localizedDescription.contains("forced failure")) }
        precondition(fm.fileExists(atPath: parent.imagePath))
        sql("DROP TRIGGER fail")
        try await library.deleteProject(project.id)
        let remaining = try await library.snapshot()
        precondition(remaining.projects.isEmpty && remaining.videos.isEmpty && remaining.generations.count == 1)
        precondition(remaining.generations[0].parentId == nil && remaining.generations[0].referenceImagePath == nil)
        try await library.delete(.image, id: "b")
        precondition(!fm.fileExists(atPath: pictures.appendingPathComponent("child.png").path))
        let rollback = try await library.createProject(name: "Rollback")
        let packageURL = try await library.projectLocation(rollback.id)
        sql("CREATE TRIGGER fail BEFORE UPDATE OF archived ON projects BEGIN SELECT RAISE(ABORT,'forced failure'); END")
        do {
            try await library.setArchived(true, id: rollback.id)
            preconditionFailure("Expected archive rollback")
        } catch { precondition(error.localizedDescription.contains("forced failure")) }
        sql("DROP TRIGGER fail")
        precondition(fm.fileExists(atPath: packageURL.path))
        try await library.setArchived(true, id: rollback.id)
        let zipURL = try await library.projectLocation(rollback.id)
        sql("CREATE TRIGGER fail BEFORE UPDATE OF archived ON projects BEGIN SELECT RAISE(ABORT,'forced failure'); END")
        do {
            try await library.setArchived(false, id: rollback.id)
            preconditionFailure("Expected restore rollback")
        } catch { precondition(error.localizedDescription.contains("forced failure")) }
        sql("DROP TRIGGER fail")
        precondition(fm.fileExists(atPath: zipURL.path) && !fm.fileExists(atPath: packageURL.path))
        try await library.deleteProject(rollback.id)
        let archived = try await library.createProject(name: "Archive")
        let folder = try await library.projectLocation(archived.id)
        try fm.removeItem(at: folder)
        let archive = pictures.appendingPathComponent("Archives/Archive.lisproject.zip")
        try Data([3]).write(to: archive)
        sql("UPDATE projects SET archived=1, archive_path='\(archive.path)' WHERE id='\(archived.id)'")
        do {
            try await library.renameProject(archived.id, name: "Invalid")
            preconditionFailure("Allowed archived project rename")
        } catch { precondition(error.localizedDescription.contains("Restore")) }
        try await library.deleteProject(archived.id)
        precondition(!fm.fileExists(atPath: archive.path))
        print("PASS: move, collision, rename, reference repair, deletion, imported originals and rollback")
        precondition(NativePromptService.needsTranslation("シマエナガ"))
        precondition(!NativePromptService.needsTranslation("A bird beside a sign reading 「東京駅」"))
        print("PASS: native SQLite project creation, manifest, collision handling, library snapshot and Japanese detection")
    }
}
