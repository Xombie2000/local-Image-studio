import Foundation
import CryptoKit
import Darwin

enum ProjectArchive {
    struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private struct ImageEntry: Codable {
        let stored: String
        let restore: String
    }

    private struct Manifest: Codable {
        var format = "Local Image Studio Project Archive"
        var version = 1
        var image_codec = "Lossless WebP (method 6)"
        var images: [ImageEntry] = []
    }

    private static let fm = FileManager.default
    private static let manifestName = ".lisarchive.json"
    private static let codecError = Failure("Could not convert a lossless project image.")

    private static func rgba(_ png: Data) throws -> (Int32, Int32, [UInt8]) {
        var image = png_image()
        image.version = 1
        defer { png_image_free(&image) }
        guard png.withUnsafeBytes({ png_image_begin_read_from_memory(&image, $0.baseAddress, $0.count) }) == 1,
              image.width <= 16383, image.height <= 16383 else { throw codecError }
        image.format = LIS_RGBA
        var bytes = [UInt8](repeating: 0, count: Int(image.width * image.height) * 4)
        guard png_image_finish_read(&image, nil, &bytes, 0, nil) == 1 else { throw codecError }
        return (Int32(image.width), Int32(image.height), bytes)
    }

    private static func encode(_ data: Data) throws -> Data {
        let (width, height, pixels) = try rgba(data)
        var config = WebPConfig()
        var picture = WebPPicture()
        var writer = WebPMemoryWriter()
        guard WebPConfigInit(&config) == 1, WebPPictureInit(&picture) == 1 else { throw codecError }
        config.lossless = 1
        config.method = 6
        config.exact = 1
        picture.use_argb = 1
        picture.width = width
        picture.height = height
        WebPMemoryWriterInit(&writer)
        defer { WebPPictureFree(&picture); WebPMemoryWriterClear(&writer) }
        guard WebPPictureImportRGBA(&picture, pixels, width * 4) == 1 else { throw codecError }
        picture.writer = WebPMemoryWrite
        let ok = withUnsafeMutablePointer(to: &writer) {
            picture.custom_ptr = UnsafeMutableRawPointer($0)
            return WebPEncode(&config, &picture)
        }
        guard ok == 1, let bytes = writer.mem else { throw codecError }
        let encoded = Data(bytes: bytes, count: writer.size)
        let (w, h, check) = try rgba(decode(encoded))
        guard w == width, h == height, check == pixels else { throw codecError }
        return encoded
    }

    private static func decode(_ data: Data) throws -> Data {
        var w: Int32 = 0, h: Int32 = 0
        guard let pixels = data.withUnsafeBytes({ WebPDecodeRGBA($0.bindMemory(to: UInt8.self).baseAddress, $0.count, &w, &h) }) else {
            throw codecError
        }
        defer { WebPFree(pixels) }
        var image = png_image()
        image.version = 1
        image.width = UInt32(w)
        image.height = UInt32(h)
        image.format = LIS_RGBA
        defer { png_image_free(&image) }
        var size = 0
        guard png_image_write_to_memory(&image, nil, &size, 0, pixels, 0, nil) == 1 else { throw codecError }
        var png = Data(count: size)
        guard png.withUnsafeMutableBytes({ png_image_write_to_memory(&image, $0.baseAddress, &size, 0, pixels, 0, nil) }) == 1 else {
            throw codecError
        }
        png.count = size
        return png
    }

    private static func check(_ status: Int32, _ handle: OpaquePointer) throws {
        guard status == ARCHIVE_OK else {
            throw Failure(archive_error_string(handle).map { String(cString: $0) } ?? "Invalid ZIP archive.")
        }
    }

    private static func validate(_ path: String, package: String) throws {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count > 1, parts.first == Substring(package), !path.contains("\0"),
              !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }) else {
            throw Failure("Unsafe archive entry: \(path)")
        }
    }

    static func create(package: URL, at zip: URL) throws {
        guard let writer = archive_write_new() else { throw Failure("Cannot create ZIP archive.") }
        defer { archive_write_free(writer) }
        try check(archive_write_set_format_zip(writer), writer)
        try check(archive_write_set_options(writer, "zip:compression-level=9,zip:hdrcharset=UTF-8"), writer)
        try check(archive_write_open_filename(writer, zip.path), writer)
        var hashes = [String: SHA256.Digest]()
        let name = package.lastPathComponent
        func add(_ path: String, data: Data, stored: Bool = false) throws {
            try validate(path, package: name)
            guard hashes[path] == nil, let entry = archive_entry_new() else { throw Failure("Duplicate archive entry: \(path)") }
            defer { archive_entry_free(entry) }
            try check(stored ? archive_write_zip_set_compression_store(writer) : archive_write_zip_set_compression_deflate(writer), writer)
            archive_entry_set_pathname_utf8(entry, path)
            archive_entry_set_filetype(entry, UInt32(S_IFREG))
            archive_entry_set_perm(entry, 0o644)
            archive_entry_set_size(entry, Int64(data.count))
            try check(archive_write_header(writer, entry), writer)
            var hash = SHA256()
            try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
                var offset = 0
                while offset < raw.count {
                    let count = min(1024 * 1024, raw.count - offset)
                    let slice = UnsafeRawBufferPointer(rebasing: raw[offset..<(offset + count)])
                    hash.update(bufferPointer: slice)
                    guard archive_write_data(writer, slice.baseAddress, count) == count else { throw Failure("ZIP write failed.") }
                    offset += count
                }
            }
            try check(archive_write_finish_entry(writer), writer)
            hashes[path] = hash.finalize()
        }
        var manifest = Manifest()
        func visit(_ folder: URL, _ prefix: String) throws {
            for file in try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) {
                let flags = try file.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .isRegularFileKey])
                let path = prefix + "/" + file.lastPathComponent
                guard flags.isSymbolicLink != true else { throw Failure("Cannot archive a symbolic link.") }
                if flags.isDirectory == true { try visit(file, path); continue }
                guard flags.isRegularFile == true else { throw Failure("Unsupported file: \(path)") }
                try autoreleasepool {
                    let data = try Data(contentsOf: file, options: .alwaysMapped)
                    // Keep high-bit-depth and animated PNG originals intact.
                    if path.hasPrefix(name + "/Images/"), file.pathExtension.lowercased() == "png",
                       data.count > 24, data[24] == 8, data.range(of: Data("acTL".utf8)) == nil {
                        let stored = String(path.dropLast(4)) + ".lossless.webp"
                        try add(stored, data: encode(data), stored: true)
                        manifest.images.append(ImageEntry(stored: stored, restore: path))
                    } else { try add(path, data: data) }
                }
            }
        }
        try visit(package, name)
        try add(name + "/" + manifestName, data: JSONEncoder().encode(manifest))
        try check(archive_write_close(writer), writer)
        let verified = try read(zip, package: name, into: nil)
        guard hashes == verified else { throw Failure("Archive verification failed. The original package was kept.") }
    }

    private static func read(_ zip: URL, package: String, into root: URL?) throws -> [String: SHA256.Digest] {
        guard let reader = archive_read_new() else { throw Failure("Cannot open ZIP archive.") }
        defer { archive_read_free(reader) }
        try check(archive_read_support_format_zip(reader), reader)
        try check(archive_read_open_filename(reader, zip.path, 65536), reader)
        var hashes = [String: SHA256.Digest]()
        var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
        while true {
            var entry: OpaquePointer?
            let status = archive_read_next_header(reader, &entry)
            if status == ARCHIVE_EOF { break }
            try check(status, reader)
            guard let entry, let raw = archive_entry_pathname_utf8(entry) ?? archive_entry_pathname(entry),
                  let path = String(validatingUTF8: raw), hashes[path] == nil,
                  archive_entry_symlink(entry) == nil, archive_entry_hardlink(entry) == nil else {
                throw Failure("Invalid ZIP entry.")
            }
            if archive_entry_filetype(entry) == UInt32(S_IFDIR) { continue }
            guard archive_entry_filetype(entry) == UInt32(S_IFREG) else { throw Failure("Invalid ZIP file type.") }
            try validate(path, package: package)
            var output: FileHandle?
            if let root {
                let file = root.appendingPathComponent(path)
                try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try Data().write(to: file, options: .withoutOverwriting)
                output = try FileHandle(forWritingTo: file)
            }
            var hash = SHA256()
            while true {
                let count = archive_read_data(reader, &buffer, buffer.count)
                if count == 0 { break }
                guard count > 0 else { throw Failure("Corrupt archive entry: \(path)") }
                try buffer.withUnsafeBytes { raw in
                    let slice = UnsafeRawBufferPointer(rebasing: raw.prefix(count))
                    hash.update(bufferPointer: slice)
                    try output?.write(contentsOf: slice)
                }
            }
            try output?.close()
            hashes[path] = hash.finalize()
        }
        try check(archive_read_close(reader), reader)
        return hashes
    }

    static func restore(zip: URL, to folder: URL) throws {
        let name = folder.lastPathComponent
        let root = folder.deletingLastPathComponent()
        let entries = try read(zip, package: name, into: root)
        let file = folder.appendingPathComponent(manifestName)
        guard fm.fileExists(atPath: file.path) else { return } // Early ZIPs stored PNG files directly.
        let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: file))
        guard manifest.format == Manifest().format, manifest.version == 1 else { throw Failure("Unknown archive format.") }
        for image in manifest.images {
            try validate(image.restore, package: name)
            try validate(image.stored, package: name)
            guard image.restore.hasPrefix(name + "/Images/"), image.restore.lowercased().hasSuffix(".png"),
                  image.stored == String(image.restore.dropLast(4)) + ".lossless.webp", entries[image.stored] != nil else {
                throw Failure("Invalid archive image mapping.")
            }
            try autoreleasepool {
                let source = root.appendingPathComponent(image.stored)
                let png = try decode(Data(contentsOf: source))
                try png.write(to: root.appendingPathComponent(image.restore), options: .withoutOverwriting)
                try fm.removeItem(at: source)
            }
        }
        try fm.removeItem(at: file)
    }
}
