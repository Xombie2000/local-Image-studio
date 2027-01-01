import Foundation
import Darwin

extension BackendController {
    private var ltx: URL {
        ProcessInfo.processInfo.environment["LIS_LTX_ROOT"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("LTX25-MLX")
    }
    private func tool(_ name: String) -> URL { ltx.appendingPathComponent(".venv/bin/" + name) }

    private var memoryPressure: Bool {
        var value: Int32 = 0
        var length = MemoryLayout.size(ofValue: value)
        return sysctlbyname("kern.memorystatus_vm_pressure_level", &value, &length, nil, 0) == 0 && value > 1
    }

    private func executeVideo(_ name: String, _ args: [String], jobID: String? = nil) async throws -> Data {
        try Task.checkCancellation()
        let process = Process()
        let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data().write(to: log, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: log) }
        let output = try FileHandle(forWritingTo: log)
        defer { try? output.close() }
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = output
        process.standardError = name == "ffprobe" ? FileHandle.nullDevice : output
        process.executableURL = tool(name)
        process.arguments = args
        if name == "python" {
            process.executableURL = Bundle.main.executableURL!.deletingLastPathComponent().appendingPathComponent("VideoSupervisor")
            process.arguments = [String(getpid()), tool(name).path] + args
            process.environment = ProcessInfo.processInfo.environment.merging([
                "HF_HOME": ltx.appendingPathComponent(".hf").path, "HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1",
                "HF_HUB_DISABLE_TELEMETRY": "1", "DO_NOT_TRACK": "1", "LTX2_GEMMA_MAX_LENGTH": "512",
                "PYTHONUNBUFFERED": "1", "PYTHONDONTWRITEBYTECODE": "1", "PATH": tool("").path + ":/usr/bin:/bin"
            ]) { _, new in new }
        }
        let started = Date()
        try process.run()
        videoProcess = process
        defer { videoProcess = nil }
        let reader = try FileHandle(forReadingFrom: log)
        defer { try? reader.close() }
        func tail() throws -> String {
            let size = try reader.seekToEnd()
            try reader.seek(toOffset: size > 4096 ? size - 4096 : 0)
            return String(decoding: try reader.readToEnd() ?? Data(), as: UTF8.self)
        }
        do {
            while process.isRunning {
                try await Task.sleep(nanoseconds: jobID == nil ? 50_000_000 : 300_000_000)
                if Date().timeIntervalSince(started) > (jobID == nil ? 30 : 3600) { throw URLError(.timedOut) }
                if jobID != nil {
                    if memoryPressure { throw BackendError.message("Video processing stopped because macOS reported memory pressure. Free memory before trying again.") }
                    let message = try tail().split(whereSeparator: { $0.isNewline }).last
                    videoProgress(elapsed: Date().timeIntervalSince(started), message: message.map { String($0.suffix(200)) })
                }
            }
            try Task.checkCancellation()
        } catch {
            if process.isRunning { process.terminate() }
            for _ in 0..<40 where process.isRunning {
                await Task.detached { try? await Task.sleep(nanoseconds: 100_000_000) }.value
            }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            throw error
        }
        guard process.terminationStatus == 0 else { throw BackendError.message("Video processing failed. " + (try tail())) }
        return name == "ffprobe" ? try Data(contentsOf: log) : Data()
    }

    private func finishVideo(_ url: URL, thumb: URL, metadata: inout Fields) async throws {
        let data = try await executeVideo("ffprobe", ["-v","error","-show_streams","-show_format","-of","json",url.path])
        guard let json = try JSONSerialization.jsonObject(with: data) as? Fields, let streams = json["streams"] as? [Fields],
              let stream = streams.first(where: { $0["codec_type"] as? String == "video" }),
              let duration = Double(stream["duration"] as? String ?? (json["format"] as? Fields)?["duration"] as? String ?? ""),
              duration > 0, duration <= 3600 else { throw BackendError.message("The video could not be read by FFprobe.") }
        let rate = (stream["avg_frame_rate"] as? String ?? "24/1").split(separator: "/").compactMap { Double($0) }
        let fps = (rate.first ?? 24) / max(1, rate.last ?? 1)
        guard fps.isFinite, fps >= 0, fps <= 100000 else { throw BackendError.message("Invalid frame rate.") }
        metadata["duration"] = duration
        metadata["fps"] = fps
        metadata["frames"] = Int(stream["nb_frames"] as? String ?? "") ?? Int((duration * fps).rounded())
        metadata["width"] = stream["width"]
        metadata["height"] = stream["height"]
        metadata["has_audio"] = streams.contains { $0["codec_type"] as? String == "audio" }
        _ = try await executeVideo("ffmpeg", ["-nostdin","-v","error","-y","-i",url.path,"-frames:v","1","-vf",
                                             "scale=480:480:force_original_aspect_ratio=decrease",thumb.path])
        guard FileManager.default.fileExists(atPath: thumb.path) else { throw BackendError.message("Video thumbnail creation failed.") }
    }

    func importVideo(_ payload: Fields) async throws -> VideoAsset {
        let library = NativeLibrary.shared
        let source = URL(fileURLWithPath: payload["path"] as? String ?? "").resolvingSymlinksInPath()
        guard ["mov","mp4","m4v"].contains(source.pathExtension.lowercased()) else { throw BackendError.message("Choose a local MP4, MOV or M4V video.") }
        if let existing = try await library.snapshot().videos.first(where: { $0.importedFrom == source.path }) { return existing }
        let id = UUID().uuidString.lowercased()
        let project = payload["project_id"] as? String
        let path = try await library.mediaFolder(project, .video).appendingPathComponent(id + "." + source.pathExtension.lowercased())
        let thumb = await library.supportFolder.appendingPathComponent("Thumbnails/" + id + ".jpg")
        var metadata: Fields = ["prompt": "", "model": "Imported video", "mode": "import"]
        var reference: URL?
        var created = try source.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate.map { ISO8601DateFormatter.studio.string(from: $0) }
        do {
            let sidecar = ltx.appendingPathComponent("ltx-studio/metadata/" + source.deletingPathExtension().lastPathComponent + ".json")
            if source.deletingLastPathComponent().path == ltx.appendingPathComponent("outputs").resolvingSymlinksInPath().path,
               let data = try? Data(contentsOf: sidecar), let previous = try JSONSerialization.jsonObject(with: data) as? Fields {
                for key in ["prompt","seed","generation_time","mode","model"] where previous[key] != nil { metadata[key] = previous[key] }
                metadata["settings"] = previous
                metadata["quantization"] = "Q8"
                created = previous["completed"] as? String ?? created
                if let name = previous["source_image"] as? String, !name.contains("/"), ![".",".."].contains(name) {
                    let file = ltx.appendingPathComponent("ltx-studio/uploads/" + name)
                    if FileManager.default.fileExists(atPath: file.path) {
                        reference = try await library.copyVideoReference(file)
                        metadata["source_image_path"] = reference?.path
                    }
                }
            }
            try await Task.detached { try FileManager.default.copyItem(at: source, to: path) }.value
            try await finishVideo(path, thumb: thumb, metadata: &metadata)
            return try await library.saveVideo(id: id, path: path, thumbnail: thumb, project: project, parent: nil,
                                               source: nil, original: source.path, created: created, metadata: metadata)
        } catch {
            for file in [path, thumb, reference].compactMap({ $0 }) { try? FileManager.default.removeItem(at: file) }
            throw error
        }
    }

    func runVideo(_ payload: Fields, id: String, upscale: Bool) async throws -> VideoAsset {
        let library = NativeLibrary.shared
        let started = Date()
        var project = payload["project_id"] as? String
        var source = payload["source_generation_id"] as? String
        var reference: URL?
        let parent = payload["video_id"] as? String
        var metadata = Fields()
        let thumb = await library.supportFolder.appendingPathComponent("Thumbnails/" + id + ".jpg")
        let original = upscale ? try await library.snapshot().videos.first { $0.id == parent } : nil
        if upscale {
            guard let original, !original.archived, original.width * original.height <= 3840 * 2160 else {
                throw BackendError.message("Restore or choose a video up to 4K before upscaling.")
            }
            project = project ?? original.projectId
            source = original.sourceGenerationId
        }
        let output = try await library.mediaFolder(project, .video).appendingPathComponent(id + ".mp4")
        do {
            if let original {
                metadata = ["prompt": original.prompt, "model": original.model, "mode": "upscale",
                            "upscale_method": "FFmpeg Lanczos 2× (non-AI)",
                            "settings": ["scale": 2, "filter": "lanczos", "source_width": original.width, "source_height": original.height] as Fields]
                metadata["seed"] = original.seed
                metadata["quantization"] = original.quantization
                metadata["source_image_path"] = original.sourceImagePath
                progress("upscaling", "FFmpeg Lanczos 2× · non-AI")
                _ = try await executeVideo("ffmpeg", ["-nostdin","-v","error","-y","-i",original.videoPath,"-map","0:v:0","-map","0:a?",
                    "-vf","scale=iw*2:ih*2:flags=lanczos","-c:v","libx264","-crf","18","-preset","medium","-pix_fmt","yuv420p",
                    "-c:a","aac","-movflags","+faststart",output.path], jobID: id)
            } else {
                guard LocalModels.video.available else { throw BackendError.message(LocalModels.video.notice ?? "LTX unavailable.") }
                guard !memoryPressure else { throw BackendError.message("macOS is reporting memory pressure. Free memory before starting LTX.") }
                let prompt = (payload["prompt"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let width = payload["width"] as? Int ?? 960, height = payload["height"] as? Int ?? 512
                let seconds = payload["duration"] as? Int ?? 2
                var seed = payload["seed"] as? Int ?? -1
                if seed == -1 { seed = Int.random(in: 0...Int(UInt32.max)) }
                guard (1...8000).contains(prompt.unicodeScalars.count), (1...20).contains(seconds),
                      (0...Int(UInt32.max)).contains(seed), [width,height].allSatisfy({ (256...1280).contains($0) && $0 % 64 == 0 }),
                      width * height <= 1280 * 704 else { throw BackendError.message("Invalid video prompt, dimensions, seed or duration.") }
                let frames = seconds * 24 + 1
                let spatial = max(width,height) >= 1280 || min(width,height) >= 720 ? 2 : 1
                let temporal = frames <= 33 ? 1 : 2
                let model = ltx.appendingPathComponent("models/ltx-2.5-mlx-q8")
                var args = ["-m","ltx_pipelines_mlx.cli","generate","--model",model.path,"--prompt",prompt,"--output",output.path,
                    "--width",String(width),"--height",String(height),"--frames",String(frames),"--frame-rate","24","--seed",String(seed),
                    "--distilled","--low-ram","--tile-frames",String(temporal),"--tile-overlap","4"]
                if spatial > 1 { args += ["--tile-spatial",String(spatial)] }
                var ref = payload["reference_path"] as? String
                if let source { ref = try await library.imagePath(source) }
                if let ref {
                    reference = try await library.copyVideoReference(URL(fileURLWithPath: ref))
                    args += ["--image",reference!.path,"0","1.0"]
                }
                let settings: Fields = ["width":width,"height":height,"requested_duration":seconds,"frames":frames,"fps":24,
                    "seed":seed,"prompt":prompt,"runtime":"0.16.3","model_path":model.path,"low_ram":true,
                    "tile_frames":temporal,"tile_overlap":4,"tile_spatial":spatial]
                metadata = ["prompt":prompt,"seed":seed,"model":"LTX-2.5 distilled","quantization":"Q8",
                            "mode":reference == nil ? "t2v" : "i2v","settings":settings]
                metadata["source_image_path"] = reference?.path
                progress("generating", "Loading LTX-2.5 · Q8 · low RAM…")
                _ = try await executeVideo("python", args, jobID: id)
            }
            progress("saving", "Saving video and thumbnail…")
            try await finishVideo(output, thumb: thumb, metadata: &metadata)
            metadata["generation_time"] = Date().timeIntervalSince(started)
            try Task.checkCancellation()
            return try await library.saveVideo(id: id, path: output, thumbnail: thumb, project: project, parent: parent,
                                               source: source, original: nil, created: nil, metadata: metadata)
        } catch {
            for file in [output, thumb, reference].compactMap({ $0 }) { try? FileManager.default.removeItem(at: file) }
            throw error
        }
    }
}
