import Foundation

@main struct InferencePipeTests {
    @MainActor static func main() async throws {
        let backend = BackendController.shared
        try await NativeLibrary.shared.initialize()
        precondition(!backend.isReady)
        backend.resources = URL(fileURLWithPath: CommandLine.arguments[1])
        defer { backend.shutdownSynchronously() }
        do {
            let _: GenerationJob = try await backend.request(.job, json: ["id": "missing"])
            preconditionFailure("Missing job accepted")
        } catch { precondition(!error.localizedDescription.isEmpty) }
        let status: StatusResponse = try await backend.request(.status)
        precondition(status.activeJob == nil && !backend.isReady)
        let live = ProcessInfo.processInfo.environment["LIS_PIPE_LIVE_KREA"] == "1"
        var payload: [String: Any] = [
            "prompt": "A small white bird in snow", "model_id": "flux2_klein_4b",
            "width": 512, "height": 512, "steps": 4,
            "prompt_improvement": false, "model_retention": "immediate"
        ]
        let source = "雪の枝にとまるシマエナガ"
        if live {
            let (translated, _) = try await NativePromptService.shared.translate(source)
            payload.merge([
                "model_id": "krea2_turbo", "steps": 8, "quantization": 8,
                "width": 768, "height": 768, "prompt": translated,
                "prompt_is_final": true, "pre_enhancement_prompt": source,
                "native_translation_metrics": ["model": NativePromptService.translationModel]
            ]) { _, new in new }
        }
        func run(_ command: BackendController.Command, _ input: Fields) async throws -> GenerationJob {
            let job: GenerationJob = try await backend.request(command, json: input)
            do {
                let _: GenerationJob = try await backend.request(.generate, json: input)
                preconditionFailure("Overlapping job accepted")
            } catch { precondition(!error.localizedDescription.isEmpty) }
            for _ in 0..<(live ? 3600 : 300) {
                let result: GenerationJob = try await backend.request(.job, json: ["id": job.id])
                if result.state == "error" { throw BackendError.message(result.message) }
                if result.state == "complete" { return result }
                try await Task.sleep(nanoseconds: live ? 250_000_000 : 50_000_000)
            }
            throw URLError(.timedOut)
        }
        let project = try await NativeLibrary.shared.createProject(name: "テスト")
        payload["project_id"] = project.id
        if !live { payload["variant_count"] = 2; payload["model_retention"] = "keep" }
        let first = try await run(.generate, payload)
        let snapshot = try await NativeLibrary.shared.snapshot()
        precondition(snapshot.generations.count == (live ? 1 : 2) && !snapshot.generations[0].archived)
        let image = first.generation!
        precondition(image.projectId == project.id && FileManager.default.fileExists(atPath: image.thumbnailPath!))
        if live {
            precondition(image.originalPrompt == source && image.improvedPrompt == payload["prompt"] as? String)
            print("Live Krea image: \(image.width)x\(image.height) in \(image.generationTime)s, \(image.improvedPrompt)")
            if ProcessInfo.processInfo.environment["LIS_LIVE_VIDEO"] == "1" {
                let video = try await run(.videoGenerate, ["prompt":"A snowy branch gently swaying","source_generation_id":image.id,
                    "width":512,"height":320,"duration":1,"seed":42,"project_id":project.id])
                precondition(video.video?.sourceGenerationId == image.id && video.video?.width == 512)
                print("PASS: live LTX image-to-video generation")
            }
            if ProcessInfo.processInfo.environment["LIS_LIVE_UPSCALE"] == "1" {
                let enlarged = try await run(.upscale, ["source_generation_id":image.id,"scale":"2x","project_id":project.id])
                precondition(enlarged.generation?.parentId == image.id && enlarged.generation?.width == 1536)
                print("PASS: live SeedVR2 2x upscale")
            }
        } else {
            precondition(backend.isReady && image.variantIndex == 1 && image.peakMemoryBytes == 123456789)
            let up = try await run(.upscale, ["source_generation_id": image.id,"scale":"2x","project_id":project.id])
            precondition(up.generation?.width == 1024 && up.generation?.parentId == image.id)
            let movie = backend.resources.appendingPathComponent("sample.mp4")
            if FileManager.default.fileExists(atPath: movie.path) {
                let imported: VideoAsset = try await backend.request(.videoImport, json: ["path":movie.path, "project_id":project.id])
                let duplicate: VideoAsset = try await backend.request(.videoImport, json: ["path":movie.path])
                precondition(duplicate.id == imported.id && imported.width == 320)
                let enlarged = try await run(.videoUpscale, ["video_id":imported.id])
                precondition(enlarged.video?.width == 640 && enlarged.video?.parentId == imported.id)
                print("PASS: FFmpeg video import, deduplication, thumbnail and 2x upscale")
            }
            try await NativeLibrary.shared.setArchived(true, id: project.id)
            try await NativeLibrary.shared.setArchived(false, id: project.id)
        }
        print("PASS: Swift job ownership, overlap prevention, direct worker protocol and persistence")
    }
}
