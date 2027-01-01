import AppKit
import Foundation
import Darwin

enum BackendError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return L10n.text(text) }
    }
}


@MainActor final class BackendController: ObservableObject {
    static let shared = BackendController()
    private init() {}
    enum Command { case status, job, generate, upscale, videoGenerate, videoUpscale, videoImport, cancel, installSeedVR2, unload }
    var resources = Bundle.main.resourceURL!
    var python: URL {
        ProcessInfo.processInfo.environment["LIS_MFLUX_PYTHON"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/uv/tools/mflux/bin/python")
    }
    private var worker: Process?
    private var input: FileHandle?
    private var pending: CheckedContinuation<Fields, Error>?
    private var timeout: Task<Void, Never>?
    private var retention: Task<Void, Never>?
    private var lease: FileHandle?
    private var installer: Process?
    private var current = GenerationJob(id: "", state: "idle", message: "")
    var onModelStatus: ((ModelRuntimeStatus) -> Void)?
    private var status = ModelRuntimeStatus.unloaded {
        didSet { onModelStatus?(status) }
    }
    private var running = false
    private var jobTask: Task<Void, Never>?
    var videoProcess: Process?
    var isReady: Bool { worker?.isRunning == true }

    private func acquire() throws {
        if lease != nil { return }
        let folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/Local Image Studio")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fd = open(folder.appendingPathComponent("gpu.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.EACCES) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw BackendError.message("Another Local Image Studio instance owns the GPU. Unload its model or quit it first.") }
        let ps = Process(), pipe = Pipe()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-axo", "pid=,command="]
        ps.standardOutput = pipe
        try ps.run()
        let commands = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        ps.waitUntilExit()
        for line in commands.split(separator: "\n") {
            let fields = line.split(separator: " ", maxSplits: 1)
            guard fields.count == 2, !fields[1].hasPrefix("/bin/zsh"), !fields[1].hasPrefix("/bin/bash") else { continue }
            if ["mflux_worker.py", "ltx_pipelines_mlx.cli generate", "/ltx-2-mlx generate"].contains(where: { fields[1].contains($0) }) {
                throw BackendError.message("Another image or LTX worker is running. Finish it and unload its model before starting here.")
            }
        }
        lease = handle
    }

    private func finishWorkerRequest(_ result: Result<Fields, Error>) {
        timeout?.cancel()
        timeout = nil
        let reply = pending
        pending = nil
        reply?.resume(with: result)
    }

    private func stopWorker() {
        retention?.cancel()
        retention = nil
        let process = worker
        worker = nil
        try? input?.close()
        input = nil
        if let process, process.isRunning {
            // Let an idle process release its Metal context on EOF.
            let grace = Date().addingTimeInterval(0.4)
            while process.isRunning && Date() < grace { Thread.sleep(forTimeInterval: 0.02) }
            if process.isRunning { process.terminate() }
            let deadline = Date().addingTimeInterval(2)
            while process.isRunning && Date() < deadline { Thread.sleep(forTimeInterval: 0.025) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL); process.waitUntilExit() }
        }
        status = .unloaded
        if !running { lease = nil }
        finishWorkerRequest(.failure(BackendError.message("The inference process stopped.")))
    }

    private func startWorker() throws {
        if isReady { return }
        let process = Process(), stdout = Pipe(), stdin = Pipe()
        let cache = LocalModels.cache("krea2_turbo")!.deletingLastPathComponent()
        process.executableURL = python
        process.arguments = [resources.appendingPathComponent("mflux_worker.py").path]
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = FileHandle.standardError
        process.environment = ProcessInfo.processInfo.environment.merging([
            "PYTHONUNBUFFERED": "1", "PYTHONDONTWRITEBYTECODE": "1", "LIS_BACKEND_PID": String(getpid()),
            "HF_HUB_OFFLINE": "1", "TRANSFORMERS_OFFLINE": "1", "HF_DATASETS_OFFLINE": "1",
            "HF_HUB_DISABLE_TELEMETRY": "1", "DO_NOT_TRACK": "1", "HF_HOME": cache.deletingLastPathComponent().path,
            "HF_HUB_CACHE": cache.path, "HUGGINGFACE_HUB_CACHE": cache.path
        ]) { _, new in new }
        try process.run()
        worker = process
        input = stdin.fileHandleForWriting
        _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        let reader = stdout.fileHandleForReading
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            var buffer = Data()
            while true {
                let chunk = reader.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let end = buffer.firstIndex(of: 10) {
                    let line = buffer[..<end]
                    buffer.removeSubrange(...end)
                    guard line.starts(with: "LISJSON ".utf8),
                          let event = try? JSONSerialization.jsonObject(with: line.dropFirst(8)) as? Fields else { continue }
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.worker === process else { return }
                        self.receive(event)
                    }
                }
            }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.worker === process else { return }
                self.stopWorker()
            }
        }
    }

    func progress(_ phase: String, _ message: String) {
        current.phase = phase
        current.message = message
    }

    func videoProgress(elapsed: Double, message: String?) {
        current.elapsed = elapsed
        if let message { current.message = message }
    }

    private func receive(_ event: Fields) {
        if let id = event["request_id"] as? String, id != current.id { return }
        switch event["event"] as? String {
        case "status":
            let state = event["status"] as? String ?? "unloaded"
            status = ModelRuntimeStatus(status: state, modelId: event["model_id"] as? String, activeMemoryBytes: event["active_memory_bytes"] as? Int64)
            if state == "loading" { progress("loading", "Loading model…") }
            if state == "loaded" && current.kind == "image_upscale" { progress("upscaling", "Upscaling · SeedVR2 7B") }
        case "progress":
            current.step = event["step"] as? Int
            current.steps = event["steps"] as? Int ?? current.steps
            current.elapsed = event["elapsed"] as? Double
            current.variantIndex = event["variant_index"] as? Int
            current.variantCount = event["variant_count"] as? Int
            current.peakMemoryBytes = event["peak_memory_bytes"] as? Int64
            progress("generating", "Generating · Step \(current.step ?? 0)/\(current.steps ?? 0)")
        case "result": finishWorkerRequest(.success(event))
        case "error": finishWorkerRequest(.failure(BackendError.message(event["message"] as? String ?? "MFLUX generation failed.")))
        default: break
        }
    }

    private func infer(_ plan: ImagePlan) async throws -> Fields {
        try startWorker()
        guard let input else { throw BackendError.message("The inference process stopped.") }
        let command: Fields = ["action": plan.upscale ? "upscale" : "generate", "request_id": plan.id, "params": plan.params]
        var data = try JSONSerialization.data(withJSONObject: command)
        data.append(10)
        try input.write(contentsOf: data)
        return try await withCheckedThrowingContinuation { reply in
            pending = reply
            timeout = Task {
                do { try await Task.sleep(nanoseconds: plan.upscale ? 600_000_000_000 : 3_600_000_000_000) }
                catch { return }
                self.finishWorkerRequest(.failure(URLError(.timedOut)))
                self.stopWorker()
            }
        }
    }

    private func runImage(_ payload: Fields, id: String, upscale: Bool) async throws -> [Generation] {
        let plan = try await NativeLibrary.shared.planImage(payload, id: id, upscale: upscale)
        current.steps = plan.params["steps"] as? Int
        current.originalPrompt = plan.metadata["original_prompt"] as? String
        do {
            if upscale { stopWorker() }
            let result = try await infer(plan)
            progress("saving", "Saving images…")
            return try await NativeLibrary.shared.saveImages(plan, result: result)
        } catch {
            await NativeLibrary.shared.discard(plan)
            throw error
        }
    }

    private func begin(_ command: Command, payload: Fields) throws -> GenerationJob {
        guard !running else { throw BackendError.message("A generation or upscale is already running.") }
        try acquire()
        retention?.cancel()
        let video = command == .videoGenerate || command == .videoUpscale
        let kind = video ? (command == .videoGenerate ? "video" : "video_upscale") : (command == .generate ? "image" : "image_upscale")
        let id = UUID().uuidString.lowercased()
        running = true
        current = GenerationJob(kind: kind, id: id, state: "running", phase: "queued", message: "Preparing…",
                                createdAt: ISO8601DateFormatter.studio.string(from: Date()),
                                variantCount: payload["variant_count"] as? Int, modelStatus: status,
                                sourceGenerationId: payload["source_generation_id"] as? String,
                                scale: payload["scale"] as? String, softness: payload["softness"] as? Double)
        jobTask = Task {
            do {
                if video {
                    stopWorker()
                    let asset = try await runVideo(payload, id: id, upscale: command == .videoUpscale)
                    current.video = asset
                } else {
                    let images = try await runImage(payload, id: id, upscale: command == .upscale)
                    current.generations = images
                    current.generation = images.first
                }
                current.state = "complete"
                progress("complete", video ? "Video ready" : "Generation complete")
            } catch {
                let cancelled = Task.isCancelled || error is CancellationError
                current.state = cancelled ? "cancelled" : "error"
                progress(cancelled ? "cancelled" : "error", cancelled ? "Video processing cancelled." : error.localizedDescription)
            }
            running = false
            jobTask = nil
            let mode = payload["model_retention"] as? String ?? "automatic"
            if video || command == .upscale || current.state == "error" || mode == "immediate" || !isReady || (payload["model_id"] as? String == "krea2_turbo" && mode != "keep") {
                stopWorker()
            } else if mode != "keep" {
                retention = Task {
                    do { try await Task.sleep(nanoseconds: 300_000_000_000) } catch { return }
                    if !running { stopWorker() }
                }
            }
        }
        return current
    }

    func request<T>(_ command: Command, json: Fields = [:]) async throws -> T {
        let result: Any
        switch command {
        case .status: result = StatusResponse(activeJob: running ? current : nil, modelStatus: status)
        case .job:
            guard let id = json["id"] as? String, current.id == id else { throw BackendError.message("Job not found.") }
            current.modelStatus = status
            result = current
        case .generate, .upscale, .videoGenerate, .videoUpscale: result = try begin(command, payload: json)
        case .videoImport:
            guard !running else { throw BackendError.message("Wait for the current job before changing the library.") }
            result = try await importVideo(json)
        case .cancel:
            guard running, current.id == json["id"] as? String,
                  current.kind?.hasPrefix("video") == true else { throw BackendError.message("Job not found.") }
            jobTask?.cancel()
            if let process = videoProcess, process.isRunning { process.terminate() }
            result = OKResponse(ok: true)
        case .unload:
            guard !running else { throw BackendError.message("The model cannot unload during a generation.") }
            stopWorker()
            result = UnloadResponse(ok: true, modelStatus: status)
        case .installSeedVR2:
            guard installer?.isRunning != true else { throw BackendError.message("Installation already in progress.") }
            let process = Process()
            process.executableURL = python.deletingLastPathComponent().appendingPathComponent("hf")
            process.arguments = ["download", "numz/SeedVR2_comfyUI", "seedvr2_ema_7b_fp16.safetensors", "ema_vae_fp16.safetensors"]
            try process.run()
            installer = process
            result = OKResponse(ok: true)
        }
        guard let value = result as? T else { throw BackendError.message("Invalid backend response.") }
        return value
    }

    func shutdownSynchronously() {
        jobTask?.cancel()
        if let process = videoProcess, process.isRunning { process.terminate() }
        if let installer, installer.isRunning { installer.terminate() }
        stopWorker()
        lease = nil
    }
}
