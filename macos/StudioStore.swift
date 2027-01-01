import AppKit
import Foundation
import UniformTypeIdentifiers

@MainActor
final class StudioStore: ObservableObject {
    static let shared = StudioStore()

    @Published var mediaWorkspace: MediaWorkspace = .images {
        didSet { defaults.set(mediaWorkspace.rawValue, forKey: "mediaWorkspace") }
    }
    @Published var videos: [VideoAsset] = []
    @Published var selectedVideo: VideoAsset?
    @Published var videoCapabilities: VideoCapabilities?
    @Published var videoDraft = VideoDraft() {
        didSet { defaults.set(try? JSONEncoder().encode(videoDraft), forKey: "videoDraft") }
    }
    @Published var videoSubmitting = false
    var visibleVideos: [VideoAsset] { videos.filter { selectedProjectId == nil || $0.projectId == selectedProjectId } }
    @Published var generations: [Generation] = []
    @Published var projects: [ProjectInfo] = []
    @Published var models: [ModelInfo] = []
    @Published var loras: [LoRAInfo] = []
    @Published var selectedGeneration: Generation?
    @Published private(set) var selectedProjectId: String? {
        didSet { defaults.set(selectedProjectId ?? "", forKey: "selectedProjectID") }
    }
    @Published var workspace = WorkspaceState()
    @Published var showInspector = true
    @Published var lastHelperMetrics: PromptHelperMetrics? {
        didSet {
            defaults.set(lastHelperMetrics.flatMap { try? JSONEncoder().encode($0) }, forKey: "lastEnhanceMetrics")
        }
    }
    @Published private(set) var preEnhancementPrompt: String?
    @Published private(set) var isEnhanced = false
    @Published private(set) var isEnhancing = false
    @Published private(set) var promptFocusRequest = 0
    @Published var selectedImageModel: String {
        didSet { defaults.set(selectedImageModel, forKey: "generationModelID") }
    }
    @Published var helperModelID: String {
        didSet { defaults.set(helperModelID, forKey: "promptHelperModelID") }
    }
    var generationModels: [ModelInfo] { models.filter(\.supportsGeneration) }
    var helperUnavailable: Bool { helperModelID != "off" && !promptHelper.models.contains(helperModelID) }
    func chooseImageModel(_ id: String) {
        guard generationModels.contains(where: { $0.id == id }) else { return }
        let previousModel = workspace.modelId
        selectedImageModel = id
        workspace.modelId = id
        applyImageModelDefaults(for: id, replacingDefaultsFor: previousModel)
    }

    func chooseHelper(_ id: String) {
        helperModelID = id
        promptImprovement = id != "off"
        promptImprovementNotice = nil
    }

    func restoreModelPreferences() {
        // v2.0.0-preview.1 stored LM Studio's bare model ID. Migrate only that
        // legacy form; preserve unavailable canonical selections so an oMLX
        // choice can never silently switch to an LMS model with the same name.
        if !helperModelID.isEmpty, helperModelID != "off", !promptHelper.models.contains(helperModelID) {
            if !helperModelID.contains("::"),
               let migrated = promptHelper.models.first(where: { $0.hasSuffix("::\(helperModelID)") }) {
                helperModelID = migrated
            }
        }
        // Do not overwrite a user's stored choice when it is temporarily unavailable.
        if helperModelID.isEmpty, let preferred = promptHelper.model {
            helperModelID = promptImprovement ? preferred : "off"
        }
        workspace.modelId = selectedImageModel
        applyImageModelDefaults(for: selectedImageModel, replacingDefaultsFor: nil)
    }

    private func applyImageModelDefaults(for modelId: String, replacingDefaultsFor previousModel: String?) {
        if modelId == "krea2_turbo" {
            workspace.steps = 8
            workspace.quantization = 8
        } else if previousModel == "krea2_turbo" {
            workspace.steps = 4
            workspace.quantization = nil
        }
    }
    @Published var activeJob: GenerationJob?
    @Published var modelStatus = ModelRuntimeStatus.unloaded
    @Published var promptHelper = PromptHelperAvailability(available: false, model: nil, notice: nil)
    @Published var isLoading = true
    @Published var errorMessage: String?
    @Published var notice: String?
    @Published var promptImprovementNotice: String?
    @Published var showModels = false
    @Published var showUpscaleSheet = false
    @Published var showAdvanced = false
    @Published var projectsExpanded = true
    @Published var historyExpanded = true
    @Published var projectEditor: ProjectEditor?
    @Published var confirmation: Confirmation?

    var promptImprovement: Bool {
        get { defaults.object(forKey: "promptImprovement") as? Bool ?? true }
        set { defaults.set(newValue, forKey: "promptImprovement"); objectWillChange.send() }
    }
    var promptStrength: String {
        get { defaults.string(forKey: "promptStrength") ?? "normal" }
        set { defaults.set(newValue, forKey: "promptStrength"); objectWillChange.send() }
    }
    var modelRetention: String {
        get { defaults.string(forKey: "modelRetention") ?? "automatic" }
        set { defaults.set(newValue, forKey: "modelRetention"); objectWillChange.send() }
    }

    let backend = BackendController.shared
    private var pollTask: Task<Void, Never>?
    private var selectionRevision = 0
    @Published private(set) var preparingGeneration = false
    @Published private(set) var translatingPrompt = false

    struct ProjectEditor: Identifiable {
        let id = UUID()
        let projectId: String?
        var name: String
        var title: String { L10n.text(projectId == nil ? "New Project" : "Rename Project") }
    }

    struct Confirmation: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        let destructive: Bool
        let action: @MainActor () -> Void
    }

    private let defaults: UserDefaults
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        selectedImageModel = defaults.string(forKey: "generationModelID") ?? "flux2_klein_4b"
        helperModelID = defaults.string(forKey: "promptHelperModelID") ?? ""
        selectedProjectId = defaults.string(forKey: "selectedProjectID").flatMap { $0.isEmpty ? nil : $0 }
        lastHelperMetrics = defaults.data(forKey: "lastEnhanceMetrics").flatMap { try? JSONDecoder().decode(PromptHelperMetrics.self, from: $0) }
        workspace.modelId = selectedImageModel
        if selectedImageModel == "krea2_turbo" {
            workspace.steps = 8
            workspace.quantization = 8
        }
        workspace.projectId = selectedProjectId
        mediaWorkspace = MediaWorkspace(rawValue: defaults.string(forKey: "mediaWorkspace") ?? "images") ?? .images
        if let data = defaults.data(forKey: "videoDraft"), let draft = try? JSONDecoder().decode(VideoDraft.self, from: data) { videoDraft = draft }
    }

    private func loadBootstrap() async throws -> BootstrapResponse {
        let library = try await NativeLibrary.shared.snapshot()
        let helpers = await NativePromptService.shared.discoverAvailability(
            startOMLX: helperModelID.hasPrefix("omlx::") || helperModelID.isEmpty,
            startLMS: helperModelID.hasPrefix("lms::") || (!helperModelID.isEmpty && helperModelID != "off" && !helperModelID.contains("::"))
        )
        return BootstrapResponse(videos: library.videos, videoCapabilities: LocalModels.video, models: LocalModels.discover(),
                                 generations: library.generations, projects: library.projects, loras: try await NativeLibrary.shared.loras(),
                                 activeJob: activeJob, modelStatus: modelStatus, promptHelper: helpers,
                                 storage: StorageInfo(format: "Lossless PNG", archive: "Lossless WebP (method 6) inside ZIP"))
    }

    func load() async {
        isLoading = true
        backend.onModelStatus = { [weak self] in self?.modelStatus = $0 }
        do {
            try await NativeLibrary.shared.initialize()
            let bootstrap: BootstrapResponse = try await loadBootstrap()
            models = bootstrap.models
            generations = bootstrap.generations
            videos = bootstrap.videos ?? []
            videoCapabilities = bootstrap.videoCapabilities
            if let current = selectedVideo { selectedVideo = videos.first { $0.id == current.id } }
            projects = bootstrap.projects
            loras = bootstrap.loras
            modelStatus = bootstrap.modelStatus
            promptHelper = bootstrap.promptHelper
            restoreModelPreferences()
            restoreProjectSelection()
            if let active = bootstrap.activeJob {
                activeJob = active
                poll(jobId: active.id)
            }
            workspace.modelId = selectedImageModel
        } catch {
            errorMessage = error.localizedDescription
        }
        isLoading = false
    }

    func refresh() async {
        do {
            let bootstrap: BootstrapResponse = try await loadBootstrap()
            models = bootstrap.models
            generations = bootstrap.generations
            videos = bootstrap.videos ?? []
            videoCapabilities = bootstrap.videoCapabilities
            if let current = selectedVideo { selectedVideo = videos.first { $0.id == current.id } }
            projects = bootstrap.projects
            loras = bootstrap.loras
            modelStatus = bootstrap.modelStatus
            promptHelper = bootstrap.promptHelper
            reconcileProjectSelection()
        } catch { errorMessage = error.localizedDescription }
    }

    func newImage() {
        mediaWorkspace = .images
        selectionRevision += 1
        clearEnhancement()
        promptFocusRequest += 1
        promptImprovementNotice = nil
        let carried = workspace
        selectedGeneration = nil
        workspace = WorkspaceState(
            mode: .newImage,
            originalPrompt: "",
            modelId: selectedImageModel,
            width: carried.width,
            height: carried.height,
            steps: carried.steps,
            quantization: carried.quantization,
            // A fresh canvas should produce a fresh composition by default.
            // Regenerate and an explicitly disabled Random seed toggle remain
            // the paths for deterministic reuse of an existing seed.
            randomSeed: true,
            seed: carried.seed,
            variantCount: carried.variantCount,
            parentId: nil,
            projectId: selectedProjectId,
            referenceGenerationId: nil,
            referenceData: nil,
            referencePath: nil,
            referenceName: nil,
            loraId: carried.loraId,
            loraScale: carried.loraScale
        )
    }

    func select(_ generation: Generation) {
        mediaWorkspace = .images
        selectionRevision += 1
        clearEnhancement()
        promptImprovementNotice = nil
        selectedGeneration = generation
        // All Images intentionally permits a selection from any project.
        if selectedProjectId != nil { selectedProjectId = generation.projectId }
        workspace = WorkspaceState(
            mode: .viewing,
            originalPrompt: generation.originalPrompt,
            modelId: generation.isUpscale ? selectedImageModel : generation.modelId,
            width: generation.width,
            height: generation.height,
            steps: generation.steps,
            quantization: generation.quantization,
            // Selecting an image seeds the next ordinary Generate randomly.
            // Explicit Fork/Regenerate actions below opt back into its exact seed.
            randomSeed: true,
            seed: generation.seed,
            variantCount: 1,
            parentId: generation.id,
            projectId: generation.projectId,
            referenceGenerationId: nil,
            referenceData: nil,
            referencePath: nil,
            referenceName: nil,
            loraId: loras.first(where: { $0.name == generation.loraName })?.id,
            loraScale: generation.loraScale ?? 1
        )
    }

    func selectProject(_ id: String?) {
        guard id == nil || projects.contains(where: { $0.id == id }) else {
            recoverMissingProject()
            return
        }
        // A project row is a library filter. Always reveal its filtered image
        // results so clicking a folder cannot appear to do nothing.
        if id != nil {
            projectsExpanded = true
            historyExpanded = true
        }
        selectionRevision += 1
        selectedProjectId = id
        if mediaWorkspace == .videos {
            videoDraft.projectId = id.flatMap { value in projects.first { $0.id == value && !$0.archived }?.id }
            selectedVideo = visibleVideos.first
            return
        }
        if let selected = selectedGeneration,
           let current = generations.first(where: { $0.id == selected.id }),
           id == nil || current.projectId == id {
            select(current)
        } else if let first = generations.first(where: { id == nil || $0.projectId == id }) {
            select(first)
        } else {
            newImage()
        }
    }

    // Generation Settings changes the draft destination through the same active
    // project state. Preserve the user's prompt, but discard the old image source.
    func chooseDraftProject(_ id: String?) {
        guard id == nil || projects.contains(where: { $0.id == id && !$0.archived }) else {
            recoverMissingProject()
            return
        }
        let prompt = workspace.originalPrompt
        selectedProjectId = id
        newImage()
        workspace.originalPrompt = prompt
    }

    func restoreProjectSelection() { selectProject(selectedProjectId) }

    func newImage(in project: ProjectInfo) {
        guard let current = projects.first(where: { $0.id == project.id }), !current.archived else { return }
        selectedProjectId = current.id
        newImage()
    }

    private func clearEnhancement() {
        preEnhancementPrompt = nil
        isEnhanced = false
        promptImprovementNotice = nil
    }

    func enhancePrompt() async {
        guard activeJob == nil, !preparingGeneration, !isEnhancing, helperModelID != "off", !helperModelID.isEmpty else { return }
        let original = workspace.originalPrompt
        guard !original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        let revision = selectionRevision
        isEnhancing = true
        promptImprovementNotice = nil
        defer { isEnhancing = false }
        do {
            let response: PromptEnhancementResponse
            guard original.unicodeScalars.count <= 10_000 else { throw BackendError.message("The prompt is too long (10,000 character maximum).") }
            if workspace.modelId == "krea2_turbo", NativePromptService.needsTranslation(original) {
                response = try await NativePromptService.shared.enhanceJapanese(original, strength: promptStrength, selection: helperModelID)
            } else {
                response = try await NativePromptService.shared.enhance(original, selection: helperModelID, strength: promptStrength)
            }
            lastHelperMetrics = response.promptHelper.hasDisplayMetrics ? response.promptHelper : nil
            guard revision == selectionRevision else { return }
            guard workspace.originalPrompt == original else {
                promptImprovementNotice = L10n.text("Your prompt changed while enhancing. It was kept; click Enhance to try again.")
                return
            }
            applyEnhancement(response, original: original)
        } catch {
            lastHelperMetrics = nil
            guard revision == selectionRevision else { return }
            promptImprovementNotice = L10n.format("Enhancement failed: %@ Your prompt was kept; you can retry or Generate.", error.localizedDescription)
        }
    }

    func applyEnhancement(_ response: PromptEnhancementResponse, original: String) {
        guard response.enhanced else {
            promptImprovementNotice = response.notice.map(L10n.text) ?? L10n.text("Enhancement unavailable. Your prompt was kept; you can retry or Generate.")
            return
        }
        preEnhancementPrompt = original
        workspace.originalPrompt = response.prompt
        isEnhanced = true
        promptImprovementNotice = nil
        promptFocusRequest += 1
    }

    func revertPrompt() {
        guard let original = preEnhancementPrompt else { return }
        workspace.originalPrompt = original
        clearEnhancement()
        promptFocusRequest += 1
    }

    private func recoverMissingProject() {
        let prompt = workspace.originalPrompt
        selectedProjectId = nil
        newImage()
        workspace.originalPrompt = prompt
        notice = L10n.text("The selected project is no longer available. Your prompt was kept. Choose a project before generating again.")
    }

    // Called after library reloads, moves, deletion and request preflight. Never
    // leave an old generation or deleted destination in an active project.
    func reconcileProjectSelection() {
        if mediaWorkspace == .videos {
            if let id = selectedProjectId, !projects.contains(where: { $0.id == id }) { selectedProjectId = nil }
            if let id = videoDraft.projectId, !projects.contains(where: { $0.id == id && !$0.archived }) { videoDraft.projectId = nil }
            if let current = selectedVideo { selectedVideo = videos.first { $0.id == current.id } }
            return
        }
        if let id = selectedProjectId, !projects.contains(where: { $0.id == id }) {
            recoverMissingProject()
            return
        }
        if let selected = selectedGeneration {
            if let current = generations.first(where: { $0.id == selected.id }),
               selectedProjectId == nil || current.projectId == selectedProjectId {
                selectedGeneration = current
                workspace.projectId = current.projectId
            } else {
                let prompt = workspace.originalPrompt
                newImage()
                workspace.originalPrompt = prompt
            }
        }
        if let id = workspace.projectId, !projects.contains(where: { $0.id == id }) {
            recoverMissingProject()
        } else if let id = selectedProjectId, workspace.projectId != id {
            chooseDraftProject(id)
        }
    }

    // Returns false on disappearance/archival; never silently retarget this click
    // to All Images. The library rechecks the destination before saving.
    func validateGenerationDestination(projects currentProjects: [ProjectInfo], generations currentGenerations: [Generation]) -> Bool {
        let target = selectedProjectId ?? workspace.projectId
        projects = currentProjects
        generations = currentGenerations
        if let target, !projects.contains(where: { $0.id == target }) {
            recoverMissingProject()
            return false
        }
        reconcileProjectSelection()
        if let target, projects.first(where: { $0.id == target })?.archived == true {
            notice = L10n.text("Restore the selected project before generating into it. Your prompt was kept.")
            return false
        }
        return true
    }

    func forkSelected() {
        guard let generation = selectedGeneration else { return }
        select(generation)
        selectedGeneration = nil
        workspace.mode = .fork
        workspace.parentId = generation.id
        workspace.randomSeed = false
        workspace.referenceGenerationId = generation.referenceSourceId
        workspace.referencePath = generation.referenceSourceId == nil ? generation.referenceImagePath : nil
        workspace.referenceName = generation.referenceImagePath.map { URL(fileURLWithPath: $0).lastPathComponent }
        showInspector = true
    }

    func editSelected() {
        guard let generation = selectedGeneration else { return }
        let selectedModel = generation.isUpscale ? selectedImageModel : generation.modelId
        let editModel: ModelInfo?
        if selectedModel == "krea2_turbo" {
            let installedFluxModels = generationModels.filter {
                $0.id != "krea2_turbo" && $0.status == "Installed"
            }
            editModel = installedFluxModels.first(where: { $0.id == selectedImageModel })
                ?? installedFluxModels.first(where: { $0.id == "flux2_klein_4b" })
                ?? installedFluxModels.first
            guard editModel != nil else {
                errorMessage = L10n.text("Install a FLUX model before editing an image. Krea 2 Turbo does not support reference editing.")
                return
            }
        } else {
            editModel = nil
        }
        select(generation)
        selectedGeneration = nil
        workspace.mode = .edit
        workspace.parentId = generation.id
        workspace.referenceGenerationId = generation.id
        workspace.referenceName = generation.filename
        workspace.originalPrompt = ""
        workspace.randomSeed = true
        if let editModel {
            let previousModel = workspace.modelId
            workspace.modelId = editModel.id
            applyImageModelDefaults(for: editModel.id, replacingDefaultsFor: previousModel)
            notice = L10n.format("This reference edit will use %@; Krea 2 Turbo remains selected for new images.", editModel.label)
        }
        showInspector = true
    }

    func regenerateSelected() {
        guard let generation = selectedGeneration else { return }
        select(generation)
        selectedGeneration = nil
        workspace.mode = .fork
        workspace.parentId = generation.id
        workspace.randomSeed = false
        Task { await generate() }
    }

    func variationSelected() {
        guard let generation = selectedGeneration else { return }
        select(generation)
        selectedGeneration = nil
        workspace.mode = .fork
        workspace.parentId = generation.id
        workspace.randomSeed = true
        Task { await generate() }
    }

    func generate() async {
        if mediaWorkspace == .videos { await generateVideo(); return }
        guard libraryAvailable, !isEnhancing else { return }
        let prompt = workspace.originalPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else {
            errorMessage = L10n.text(workspace.mode == .edit ? "Describe what should change." : "Enter a prompt before generating.")
            return
        }
        preparingGeneration = true
        defer { preparingGeneration = false; translatingPrompt = false }
        let revision = selectionRevision
        do {
            let snapshot = try await NativeLibrary.shared.snapshot()
            guard revision == selectionRevision else { return }
            guard validateGenerationDestination(projects: snapshot.projects, generations: snapshot.generations) else { return }
            promptImprovementNotice = nil
            var payload = generationPayload()
            let source = workspace.originalPrompt
            if workspace.modelId == "krea2_turbo", NativePromptService.needsTranslation(source) {
                translatingPrompt = true
                let (translated, metrics) = try await NativePromptService.shared.translate(source, selection: helperModelID)
                translatingPrompt = false
                guard revision == selectionRevision, workspace.originalPrompt == source else { return }
                payload["prompt"] = translated
                payload["pre_enhancement_prompt"] = source
                var metadata: [String: Any] = ["model": metrics.model ?? NativePromptService.translationModel]
                if let value = metrics.totalTime { metadata["total_time"] = value }
                if let value = metrics.tokenCount { metadata["token_count"] = value }
                if let value = metrics.tokensPerSecond { metadata["tokens_per_second"] = value }
                payload["native_translation_metrics"] = metadata
            }
            let job: GenerationJob = try await backend.request(.generate, json: payload)
            activeJob = job
            poll(jobId: job.id, followSelection: selectionRevision == revision)
        } catch {
            if error.localizedDescription == "Project not found." {
                // A project can disappear between preflight and submission.
                await refresh()
                notice = L10n.text("The destination project disappeared before generation could start. Your prompt was kept; choose a project and try again.")
            } else { errorMessage = error.localizedDescription }
        }
    }

    func generationPayload() -> [String: Any] {
        let prompt = workspace.originalPrompt
        var payload: [String: Any] = [
            "prompt": prompt,
            "model_id": workspace.modelId,
            "width": workspace.width,
            "height": workspace.height,
            "steps": workspace.steps,
            "quantization": workspace.quantization.map(String.init) ?? "none",
            "random_seed": workspace.randomSeed,
            "seed": workspace.seed,
            "variant_count": workspace.variantCount,
            "prompt_is_final": true,
            "prompt_improvement": false,
            // Send empty string (no preference) vs "off" (explicitly disabled).
            // restoreModelPreferences() now preserves the user's persisted
            // choice even when unavailable, so helperModelID will carry that
            // canonical ID forward to the backend.
            "prompt_helper_model": helperModelID.isEmpty ? "" : helperModelID,
            "prompt_improvement_strength": promptStrength,
            "model_retention": modelRetention,
            "lora_scale": workspace.loraScale,
        ]
        if let parentId = workspace.parentId { payload["parent_id"] = parentId }
        if workspace.modelId == "krea2_turbo", let source = preEnhancementPrompt {
            payload["pre_enhancement_prompt"] = source
        }
        if let projectId = selectedProjectId ?? workspace.projectId { payload["project_id"] = projectId }
        if let reference = workspace.referenceGenerationId { payload["reference_generation_id"] = reference }
        if let data = workspace.referenceData { payload["reference_data"] = data }
        if let path = workspace.referencePath { payload["reference_path"] = path }
        if let lora = workspace.loraId { payload["lora_id"] = lora }
        return payload
    }

    private func poll(jobId: String, followSelection: Bool = true) {
        pollTask?.cancel()
        let revision = selectionRevision
        pollTask = Task {
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: 700_000_000)
                    let job: GenerationJob = try await backend.request(.job, json: ["id": jobId])
                    activeJob = job
                    if let status = job.modelStatus { modelStatus = status }
                    let followsWorkspace = followSelection && revision == selectionRevision
                    if followsWorkspace {
                        if let original = job.originalPrompt { workspace.originalPrompt = original }
                    }
                    promptImprovementNotice = job.promptNotice
                    if job.state == "complete" {
                        if let video = job.video {
                            videos.removeAll { $0.id == video.id }
                            videos.insert(video, at: 0)
                            if mediaWorkspace == .videos { selectedVideo = video }
                        }
                        let results = job.generations ?? job.generation.map { [$0] } ?? []
                        generations.insert(contentsOf: results.reversed(), at: 0)
                        if followsWorkspace, let first = results.first { select(first) }
                        // Keep the fallback status visible after selecting the result.
                        promptImprovementNotice = job.promptNotice
                        activeJob = nil
                        await refreshProjects()
                        await refreshStatus()
                        return
                    }
                    if job.state == "error" || job.state == "cancelled" {
                        if job.state == "error" { errorMessage = job.message }
                        activeJob = nil
                        await refreshStatus()
                        return
                    }
                } catch is CancellationError { return }
                catch { errorMessage = error.localizedDescription; activeJob = nil; return }
            }
        }
    }

    func refreshStatus() async {
        do {
            let status: StatusResponse = try await backend.request(.status)
            modelStatus = status.modelStatus
        } catch {}
    }

    func unloadForMemoryPressure() async {
        if let job = activeJob, job.kind == "video" || job.kind == "video_upscale" {
            await cancelVideo()
            errorMessage = L10n.text("Video processing stopped because macOS reported memory pressure. Free memory before trying again.")
            return
        }
        guard activeJob == nil, backend.isReady else { return }
        do {
            let response: UnloadResponse = try await backend.request(.unload)
            modelStatus = response.modelStatus
            notice = L10n.text("Model unloaded because macOS reported memory pressure.")
        } catch {}
    }



    func chooseReferenceImage() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .webP]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        if panel.runModal() == .OK, let url = panel.url { attachReference(url) }
    }

    func attachReference(_ url: URL) {
        do {
            let data = try Data(contentsOf: url)
            guard data.count <= 30 * 1024 * 1024 else { throw BackendError.message(L10n.text("Reference images must be smaller than 30 MB.")) }
            let type = UTType(filenameExtension: url.pathExtension.lowercased())
            let mime = type == .jpeg ? "image/jpeg" : type == .webP ? "image/webp" : "image/png"
            workspace.referenceData = "data:\(mime);base64,\(data.base64EncodedString())"
            workspace.referenceGenerationId = nil
            workspace.referencePath = nil
            workspace.referenceName = url.lastPathComponent
        } catch { errorMessage = error.localizedDescription }
    }

    func clearReference() {
        workspace.referenceData = nil
        workspace.referenceGenerationId = nil
        workspace.referencePath = nil
        workspace.referenceName = nil
    }

    func copyImage() {
        guard let path = selectedGeneration?.imagePath, let image = NSImage(contentsOfFile: path) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
        notice = L10n.text("Image copied.")
    }

    func exportImage() {
        if mediaWorkspace == .videos { exportVideo(); return }
        guard let generation = selectedGeneration, let image = NSImage(contentsOfFile: generation.imagePath) else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = generation.filename
        panel.allowedContentTypes = [.png, .jpeg]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            if url.pathExtension.lowercased() == "jpg" || url.pathExtension.lowercased() == "jpeg" {
                guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
                      let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.92]) else { throw BackendError.message(L10n.text("Could not encode JPEG.")) }
                try data.write(to: url, options: .atomic)
            } else {
                try FileManager.default.copyItem(at: URL(fileURLWithPath: generation.imagePath), to: url)
            }
            notice = L10n.text("Image exported.")
        } catch { errorMessage = error.localizedDescription }
    }

    func revealImage() {
        if mediaWorkspace == .videos { revealVideo(); return }
        guard let generation = selectedGeneration else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: generation.imagePath)])
    }

    @Published private(set) var changingLibrary = false
    private var libraryAvailable: Bool {
        activeJob == nil && !preparingGeneration && !videoSubmitting && !changingLibrary
    }

    private func reloadLibrary() async throws {
        let snapshot = try await NativeLibrary.shared.snapshot()
        projects = snapshot.projects
        generations = snapshot.generations
        videos = snapshot.videos
        if let id = videoDraft.sourceGenerationId, generations.contains(where: { $0.id == id }) ||
            !FileManager.default.fileExists(atPath: videoDraft.referencePath ?? "") {
            let source = generations.first { $0.id == id }
            videoDraft.referencePath = source?.imagePath
            videoDraft.sourceGenerationId = source?.id
        }
        if let video = selectedVideo { selectedVideo = videos.first { $0.id == video.id } }
        reconcileProjectSelection()
    }

    func requestDeleteGeneration(_ target: Generation? = nil) {
        guard activeJob == nil, !preparingGeneration, let generation = target ?? selectedGeneration else { return }
        confirmation = Confirmation(
            title: L10n.text("Delete Image?"),
            message: L10n.format("Delete “%@”? This removes its image file and metadata. Child images remain and are reattached to its parent.", String(generation.originalPrompt.prefix(100))),
            destructive: true
        ) { [weak self] in self?.deleteGeneration(generation) }
    }

    private func deleteGeneration(_ generation: Generation) {
        Task {
            guard libraryAvailable else { return }
            changingLibrary = true
            defer { changingLibrary = false }
            do {
                try await NativeLibrary.shared.delete(.image, id: generation.id)
                generations.removeAll { $0.id == generation.id }
                if selectedGeneration?.id == generation.id || workspace.parentId == generation.id || workspace.referenceGenerationId == generation.id {
                    newImage()
                }
                try await reloadLibrary()
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func createProject() { projectEditor = ProjectEditor(projectId: nil, name: "") }
    func editProject(_ project: ProjectInfo) { projectEditor = ProjectEditor(projectId: project.id, name: project.name) }

    func saveProjectEditor(_ editor: ProjectEditor) {
        guard activeJob == nil, !preparingGeneration else { return }
        Task {
            guard libraryAvailable else { return }
            changingLibrary = true
            defer { changingLibrary = false }
            do {
                if let id = editor.projectId {
                    try await NativeLibrary.shared.renameProject(id, name: editor.name)
                    try await reloadLibrary()
                } else {
                    let project = try await NativeLibrary.shared.createProject(name: editor.name)
                    activateCreatedProject(project)
                }
                projectEditor = nil
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func activateCreatedProject(_ project: ProjectInfo) {
        projects.removeAll { $0.id == project.id }
        projects.append(project)
        projects.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        // Only invoked with the successfully persisted backend response.
        selectProject(project.id)
    }

    func moveSelected(to projectId: String?) {
        guard let generation = selectedGeneration else { return }
        Task {
            guard libraryAvailable else { return }
            changingLibrary = true
            defer { changingLibrary = false }
            do {
                try await NativeLibrary.shared.move(.image, id: generation.id, to: projectId)
                selectedProjectId = projectId
                try await reloadLibrary()
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func archiveOrRestore(_ project: ProjectInfo) {
        Task {
            guard libraryAvailable else { return }
            changingLibrary = true
            defer { changingLibrary = false }
            do {
                try await NativeLibrary.shared.setArchived(!project.archived, id: project.id)
                try await reloadLibrary()
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func requestDeleteProject(_ project: ProjectInfo) {
        guard activeJob == nil, !preparingGeneration, let project = projects.first(where: { $0.id == project.id }) else { return }
        confirmation = Confirmation(
            title: L10n.format("Delete “%@”?", project.name),
            message: (project.videoCount ?? 0) > 0
                ? L10n.format("Delete this project, %d images and %d video copies? Imported originals are preserved.", project.generationCount, project.videoCount ?? 0)
                : L10n.format(project.generationCount == 1 ? "Delete project message — one image" : "Delete project message — multiple images", project.generationCount),
            destructive: true
        ) { [weak self] in self?.deleteProject(project) }
    }

    private func deleteProject(_ project: ProjectInfo) {
        Task {
            guard libraryAvailable else { return }
            changingLibrary = true
            defer { changingLibrary = false }
            do {
                try await NativeLibrary.shared.deleteProject(project.id)
                projects.removeAll { $0.id == project.id }
                generations.removeAll { $0.projectId == project.id }
                videos.removeAll { $0.projectId == project.id }
                if mediaWorkspace == .videos {
                    if selectedProjectId == project.id { selectedProjectId = nil }
                    if videoDraft.projectId == project.id { videoDraft.projectId = nil }
                    if selectedVideo?.projectId == project.id { selectedVideo = nil }
                } else if selectedProjectId == project.id || selectedGeneration?.projectId == project.id || workspace.projectId == project.id {
                    selectedProjectId = nil
                    newImage()
                }
                try await reloadLibrary()
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func revealProject(_ project: ProjectInfo) {
        Task {
            do {
                let url = try await NativeLibrary.shared.projectLocation(project.id)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            catch { errorMessage = error.localizedDescription }
        }
    }

    func revealModel(_ id: String) {
        guard let url = LocalModels.cache(id), NSWorkspace.shared.open(url) else {
            errorMessage = L10n.text("Installed model not found.")
            return
        }
    }

    func openLoRAFolder() {
        Task {
            let url = await NativeLibrary.shared.loraDirectory
            NSWorkspace.shared.open(url)
        }
    }

    func installSeedVR2() async {
        do {
            let _: OKResponse = try await backend.request(.installSeedVR2)
            notice = L10n.text("SeedVR2 7B installation started in background.")
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func refreshProjects() async {
        do { try await reloadLibrary() }
        catch { errorMessage = error.localizedDescription }
    }

    func showUpscaleNotice() {
        guard selectedGeneration != nil else { return }
        showUpscaleSheet = true
    }

    func performUpscale(job: UpscaleJob) async {
        guard libraryAvailable else { return }
        preparingGeneration = true
        defer { preparingGeneration = false }
        showUpscaleSheet = false
        errorMessage = nil
        do {
            // The same job observer drives generation and upscale presentation.
            // SeedVR2's backend, lineage, metadata and cleanup remain unchanged.
            let response: GenerationJob = try await backend.request(.upscale, json: job.requestPayload)
            activeJob = response
            poll(jobId: response.id)
        } catch { errorMessage = error.localizedDescription }
    }

    func group(for generation: Generation) -> HistorySection {
        let calendar = Calendar.current
        if calendar.isDateInToday(generation.date) { return .today }
        if calendar.isDateInYesterday(generation.date) { return .yesterday }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: generation.date), to: calendar.startOfDay(for: Date())).day ?? 999
        return days <= 7 ? .previous7Days : .older
    }

    func treeDepth(for generation: Generation) -> Int {
        var depth = 0
        var parent = generation.parentId
        var seen = Set<String>()
        while let id = parent, !seen.contains(id), depth < 4 {
            seen.insert(id)
            depth += 1
            parent = generations.first(where: { $0.id == id })?.parentId
        }
        return depth
    }

    var visibleHistory: [Generation] {
        let items = generations.filter { selectedProjectId == nil || $0.projectId == selectedProjectId }
        let ids = Set(items.map(\.id))
        var result: [Generation] = []
        var seen = Set<String>()
        func append(_ item: Generation) {
            guard seen.insert(item.id).inserted else { return }
            result.append(item)
            for child in items.reversed() where child.parentId == item.id { append(child) }
        }
        for item in items where item.parentId == nil || !ids.contains(item.parentId!) { append(item) }
        for item in items { append(item) }
        return result
    }

    func generations(in section: HistorySection) -> [Generation] {
        generations.filter { group(for: $0) == section }
    }
}


extension StudioStore {
    func newVideo() {
        mediaWorkspace = .videos
        selectedVideo = nil
        videoDraft.prompt = ""
        videoDraft.referencePath = nil
        videoDraft.sourceGenerationId = nil
        videoDraft.projectId = selectedProjectId.flatMap { value in projects.first { $0.id == value && !$0.archived }?.id }
    }

    func animate(_ generation: Generation? = nil) {
        guard let source = generation ?? selectedGeneration, !source.archived else { return }
        newVideo()
        videoDraft.prompt = source.improvedPrompt
        videoDraft.referencePath = source.imagePath
        videoDraft.sourceGenerationId = source.id
        videoDraft.projectId = source.projectId
        if source.height > source.width { videoDraft.width = 512; videoDraft.height = 960 }
        else { videoDraft.width = 960; videoDraft.height = 512 }
    }

    func chooseVideoReference() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .tiff, .heic, .webP]
        panel.allowsMultipleSelection = false
        if panel.runModal() == .OK, let url = panel.url { attachVideoReference(url) }
    }

    func attachVideoReference(_ url: URL) {
        guard url.isFileURL, NSImage(contentsOf: url) != nil else {
            errorMessage = "Choose a readable local image."; return
        }
        videoDraft.referencePath = url.path
        videoDraft.sourceGenerationId = nil
    }

    func generateVideo() async {
        guard libraryAvailable else { return }
        videoSubmitting = true
        defer { videoSubmitting = false }
        var payload: [String: Any] = ["prompt": videoDraft.prompt, "width": videoDraft.width,
            "height": videoDraft.height, "duration": videoDraft.duration, "seed": videoDraft.randomSeed ? -1 : videoDraft.seed]
        if let id = videoDraft.projectId { payload["project_id"] = id }
        if let id = videoDraft.sourceGenerationId { payload["source_generation_id"] = id }
        else if let path = videoDraft.referencePath { payload["reference_path"] = path }
        do {
            let job: GenerationJob = try await backend.request(.videoGenerate, json: payload)
            activeJob = job
            poll(jobId: job.id, followSelection: false)
        } catch { errorMessage = error.localizedDescription }
    }

    func cancelVideo() async {
        guard let job = activeJob else { return }
        do { let _: OKResponse = try await backend.request(.cancel, json: ["id": job.id]) }
        catch { errorMessage = error.localizedDescription }
    }

    func upscaleVideo() async {
        guard let video = selectedVideo, libraryAvailable else { return }
        videoSubmitting = true
        defer { videoSubmitting = false }
        do {
            let job: GenerationJob = try await backend.request(.videoUpscale, json: ["video_id": video.id])
            activeJob = job
            poll(jobId: job.id, followSelection: false)
        } catch { errorMessage = error.localizedDescription }
    }

    func importVideos() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.mpeg4Movie, .quickTimeMovie, .movie]
        panel.allowsMultipleSelection = true
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("LTX25-MLX/outputs")
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        let project = videoDraft.projectId
        Task {
            guard libraryAvailable else { return }
            videoSubmitting = true
            defer { videoSubmitting = false }
            do {
                for url in urls {
                    var payload: [String: Any] = ["path": url.path]
                    if let project { payload["project_id"] = project }
                    let video: VideoAsset = try await backend.request(.videoImport, json: payload)
                    videos.removeAll { $0.id == video.id }
                    videos.insert(video, at: 0)
                    selectedVideo = video
                }
                await refreshProjects()
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func reuseVideoSettings(_ video: VideoAsset) {
        newVideo()
        videoDraft.prompt = video.prompt
        let factor = video.upscaleMethod == nil ? 1 : 2
        let proposedWidth = max(256, (video.width / factor / 64) * 64)
        let proposedHeight = max(256, (video.height / factor / 64) * 64)
        let knownSizes = [(448,320), (960,512), (1280,704), (512,960), (704,1280), (768,768)]
        if knownSizes.contains(where: { $0.0 == proposedWidth && $0.1 == proposedHeight }) {
            videoDraft.width = proposedWidth; videoDraft.height = proposedHeight
        } else {
            videoDraft.width = video.height > video.width ? 512 : 960
            videoDraft.height = video.height > video.width ? 960 : 512
        }
        videoDraft.duration = max(1, min(20, Int(video.duration.rounded())))
        videoDraft.seed = video.seed ?? 42
        videoDraft.randomSeed = video.seed == nil
        videoDraft.referencePath = video.sourceImagePath
        videoDraft.sourceGenerationId = nil
        videoDraft.projectId = video.archived ? nil : video.projectId
    }

    func exportVideo() {
        guard let video = selectedVideo, !video.archived else { return }
        let panel = NSSavePanel()
        let source = URL(fileURLWithPath: video.videoPath)
        panel.allowedContentTypes = [UTType(filenameExtension: source.pathExtension) ?? .mpeg4Movie]
        panel.nameFieldStringValue = source.lastPathComponent
        guard panel.runModal() == .OK, let destination = panel.url, destination != source else { return }
        do {
            // NSSavePanel obtains overwrite consent; atomic write avoids partial exports.
            let data = try Data(contentsOf: source, options: .mappedIfSafe)
            try data.write(to: destination, options: .atomic)
        } catch { errorMessage = error.localizedDescription }
    }

    func revealVideo() {
        guard let video = selectedVideo else { return }
        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: video.videoPath)])
    }

    func moveVideo(to projectId: String?) {
        guard let video = selectedVideo, activeJob == nil else { return }
        Task {
            guard libraryAvailable else { return }
            changingLibrary = true
            defer { changingLibrary = false }
            do {
                try await NativeLibrary.shared.move(.video, id: video.id, to: projectId)
                try await reloadLibrary()
            } catch { errorMessage = error.localizedDescription }
        }
    }

    func deleteVideo(_ video: VideoAsset) {
        guard activeJob == nil else { return }
        confirmation = Confirmation(title: "Delete video?", message: "Delete this library copy? Imported originals are preserved.", destructive: true) {
            Task {
                guard self.libraryAvailable else { return }
                self.changingLibrary = true
                defer { self.changingLibrary = false }
                do {
                    try await NativeLibrary.shared.delete(.video, id: video.id)
                    try await self.reloadLibrary()
                } catch { self.errorMessage = error.localizedDescription }
            }
        }
    }
}
