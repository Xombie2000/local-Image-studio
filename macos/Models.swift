import AppKit
import Foundation

struct ModelInfo: Codable, Identifiable, Hashable {
    let id: String
    let label: String
    let purpose: String?
    var supportsGeneration: Bool { purpose == "generation" || (purpose == nil && !id.hasPrefix("seedvr")) }
    let tagline: String
    let status: String
    let approxSize: String?
}

struct LoRAInfo: Codable, Identifiable, Hashable {
    let id: String
    let name: String
}

struct ProjectInfo: Codable, Identifiable, Hashable {
    let id: String
    var name: String
    var archived: Bool
    var generationCount: Int
    var videoCount: Int? = nil
    let createdAt: String
    var updatedAt: String
}

struct PromptHelperMetrics: Codable, Hashable {
    let model: String?
    let tokensPerSecond: Double?
    let timeToFirstToken: Double?
    let tokenCount: Int?
    let totalTime: Double?
}

struct PromptEnhancementResponse: Codable {
    let prompt: String
    let enhanced: Bool
    let notice: String?
    let promptHelper: PromptHelperMetrics
}

struct Generation: Codable, Identifiable, Hashable {
    let id: String
    let parentId: String?
    var projectId: String?
    let originalPrompt: String
    let improvedPrompt: String
    let promptImprovementModel: String?
    let promptImprovementStrength: String?
    let promptHelper: PromptHelperMetrics
    let modelId: String
    let model: String
    let quantization: Int?
    let quantizationLabel: String
    let seed: Int
    let width: Int
    let height: Int
    let steps: Int
    let generationTime: Double
    let secondsPerImage: Double
    let stepsPerSecond: Double
    let peakMemoryBytes: Int64?
    let gpuUtilization: Double?
    let referenceUsed: Bool
    let referenceSourceId: String?
    let referenceImagePath: String?
    let loraName: String?
    let loraScale: Double?
    let variantGroupId: String?
    let variantIndex: Int
    let variantCount: Int
    let generationGroupId: String?
    let createdAt: String
    let imagePath: String
    let thumbnailPath: String?
    let filename: String
    let archived: Bool
    // Upscale metadata
    let upscaleSourceWidth: Int
    let upscaleSourceHeight: Int
    let upscaleScaleFactor: String?
    let upscaleModelVariant: String?
    let upscalePrecision: String?

    var date: Date {
        ISO8601DateFormatter.studio.date(from: createdAt) ?? .distantPast
    }

    var isUpscale: Bool {
        modelId == "seedvr2_7b"
    }
}

struct ModelRuntimeStatus: Codable, Hashable {
    let status: String
    let modelId: String?
    let activeMemoryBytes: Int64?

    static let unloaded = ModelRuntimeStatus(status: "unloaded", modelId: nil, activeMemoryBytes: nil)
}

struct PromptHelperAvailability: Codable, Hashable {
    var models: [String] = []
    let available: Bool
    let model: String?
    let notice: String?
}

struct StorageInfo: Codable, Hashable {
    let format: String
    let archive: String
}

struct BootstrapResponse: Codable {
    var videos: [VideoAsset]? = nil
    var videoCapabilities: VideoCapabilities? = nil
    let models: [ModelInfo]
    var generations: [Generation]
    var projects: [ProjectInfo]
    let loras: [LoRAInfo]
    let activeJob: GenerationJob?
    let modelStatus: ModelRuntimeStatus
    var promptHelper: PromptHelperAvailability
    let storage: StorageInfo
}

struct GenerationJob: Codable, Identifiable {
    var video: VideoAsset? = nil
    var kind: String? = nil
    let id: String
    var state: String
    var phase: String?
    var message: String
    var createdAt: String?
    var step: Int?
    var steps: Int?
    var variantIndex: Int?
    var variantCount: Int?
    var elapsed: Double?
    var peakMemoryBytes: Int64?
    var originalPrompt: String?
    var improvedPrompt: String?
    var promptNotice: String?
    var promptHelper: PromptHelperMetrics?
    var generation: Generation?
    var generations: [Generation]?
    var modelStatus: ModelRuntimeStatus?
    // Upscale-specific fields
    var sourceGenerationId: String?
    var scale: String?
    var softness: Double?
    var outputPath: String?
}

struct UpscaleJob: Identifiable {
    var requestPayload: [String: Any] {
        var payload: [String: Any] = ["source_generation_id": sourceGenerationId,
                                    "scale": scale, "softness": softness, "seed": seed]
        if let projectId { payload["project_id"] = projectId }
        return payload
    }

    let id = UUID()
    var sourceGenerationId: String
    var scale: String = "2x"
    var softness: Double = 0.5
    var quantization: Int? = nil
    var seed: Int = 42
    var projectId: String?
    var isRunning: Bool = false
    var errorMessage: String?
}

struct StatusResponse: Codable {
    let activeJob: GenerationJob?
    let modelStatus: ModelRuntimeStatus
}

struct OKResponse: Codable { let ok: Bool }

struct ErrorResponse: Codable { let error: String }

extension ISO8601DateFormatter {
    static let studio: ISO8601DateFormatter = {
        let value = ISO8601DateFormatter()
        value.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return value
    }()
}

enum WorkspaceMode: String {
    case newImage
    case viewing
    case fork
    case edit
}

struct WorkspaceState {
    var mode: WorkspaceMode = .newImage
    var originalPrompt = ""
    var modelId = "flux2_klein_4b"
    var width = 1024
    var height = 1024
    var steps = 4
    var quantization: Int? = nil
    var randomSeed = true
    var seed = 42
    var variantCount = 1
    var parentId: String? = nil
    var projectId: String? = nil
    var referenceGenerationId: String? = nil
    var referenceData: String? = nil
    var referencePath: String? = nil
    var referenceName: String? = nil
    var loraId: String? = nil
    var loraScale = 1.0
}

struct UpscaleJobResponse: Codable, Identifiable {
    let id: String
}

struct UpscaleJobStatus: Codable, Identifiable {
    let id: String?
    let state: String?
    let message: String?
}

enum HistorySection: String, CaseIterable, Identifiable {
    case today = "Today"
    case yesterday = "Yesterday"
    case previous7Days = "Previous 7 Days"
    case older = "Older"
    var id: String { rawValue }
    var localizedName: String { L10n.text(rawValue) }
}

// Fit uses viewport geometry, never the image's native display size. Upscaling
// low-resolution images is intentional; the image aspect ratio is preserved.
enum CanvasSizing {
    static func fit(image: CGSize, viewport: CGSize, margin: CGFloat = 20) -> CGSize {
        guard image.width > 0, image.height > 0 else { return .zero }
        let scale = min(max(0, viewport.width - margin * 2) / image.width,
                        max(0, viewport.height - margin * 2) / image.height)
        return CGSize(width: image.width * scale, height: image.height * scale)
    }
}

// Presentation only: picker tags and request IDs always retain the server ID.
enum HelperPresentation {
    static func name(for id: String) -> String {
        let parts = id.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        let provider: String?
        let modelID: String
        if parts.count == 3, parts[1].isEmpty {
            provider = parts[0] == "lms" ? "LMS" : parts[0] == "omlx" ? "oMLX" : parts[0] == "ollama" ? "Ollama" : String(parts[0])
            modelID = String(parts[2])
        } else {
            provider = nil
            modelID = id
        }
        let known = [
            "qwen/qwen3-4b-2507": "Qwen3 4B Instruct",
            "qwen/qwen3.5-4b": "Qwen3.5 4B",
            "qwen3.5-4b-mlx-4bit": "Qwen3.5 4B",
            "qwen3.6-35b-a3b-mlx": "Qwen3.6 35B A3B",
            "google/gemma-4-26b-a4b-qat": "Gemma 4 26B A4B",
            "ternary-bonsai-27b-mlx": "Ternary Bonsai 27B",
            "muse-glimmer-30b": "Muse Glimmer 30B"
        ]
        let modelName: String
        if let name = known[modelID.lowercased()] {
            modelName = name
        } else {
            // A v1 model listing need not include quantization or a marketing name.
            // Humanize unfamiliar IDs without inferring missing model properties.
            modelName = (modelID.split(separator: "/").last.map(String.init) ?? modelID)
                .replacingOccurrences(of: "_", with: " ")
                .replacingOccurrences(of: "-", with: " ").capitalized
        }
        return provider.map { "\($0) — \(modelName)" } ?? modelName
    }
}

extension PromptHelperMetrics {
    var displayParts: [String] {
        var parts: [String] = []
        if let rate = tokensPerSecond, rate.isFinite, rate > 0 {
            parts.append(rate < 0.01 ? L10n.text("<0.01 tok/s") : rate < 1 ? L10n.format("%.2f tok/s", rate) : L10n.format("%.0f tok/s", rate))
        }
        if let latency = totalTime, latency.isFinite, latency > 0 {
            parts.append(latency < 0.1 ? L10n.text("<0.1 s") : L10n.format("%.1f s", latency))
        }
        if let count = tokenCount, count > 0 { parts.append(L10n.format("%d tokens", count)) }
        return parts
    }
    var hasDisplayMetrics: Bool { model != nil && model != "Edited by user" && !displayParts.isEmpty }
}

// Keep the prompt comfortable at rest, grow for wrapped text, and leave room for
// the canvas once the editor reaches its automatic or manually selected limit.
enum PromptEditorSizing {
    static let minimumHeight: CGFloat = 88
    static let defaultHeight: CGFloat = 108
    static let maximumAutomaticHeight: CGFloat = 224
    static let maximumManualHeight: CGFloat = 360

    static func height(for prompt: String, width: CGFloat = 600) -> CGFloat {
        let availableWidth = max(80, width - 24)
        let text = prompt.isEmpty ? " " : prompt + "\n"
        let bounds = (text as NSString).boundingRect(
            with: CGSize(width: availableWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: NSFont.systemFont(ofSize: NSFont.systemFontSize)]
        )
        return min(maximumAutomaticHeight, max(minimumHeight, ceil(bounds.height) + 20))
    }

    static func clampManualHeight(_ height: CGFloat) -> CGFloat {
        min(maximumManualHeight, max(minimumHeight, height))
    }
}

// Video records coexist with legacy image generations in the same library.
enum MediaWorkspace: String, Codable { case images, videos }

struct VideoAsset: Codable, Identifiable, Hashable {
    let id: String
    let projectId: String?
    let parentId: String?
    let sourceGenerationId: String?
    let videoPath: String
    let thumbnailPath: String
    let importedFrom: String?
    let createdAt: String
    let prompt: String
    let seed: Int?
    let model: String
    let quantization: String?
    let generationTime: Double?
    let duration: Double
    let frames: Int
    let fps: Double
    let width: Int
    let height: Int
    let mode: String
    let sourceImagePath: String?
    let upscaleMethod: String?
    let archived: Bool
    var title: String { prompt.isEmpty ? URL(fileURLWithPath: importedFrom ?? videoPath).deletingPathExtension().lastPathComponent : prompt }
    var summary: String { "\(width) × \(height) · \(String(format: "%.2f", duration)) s" }
}

struct VideoCapabilities: Codable {
    let available: Bool
    let model: String
    let notice: String?
    let aiUpscaleNotice: String?
}

struct VideoDraft: Codable {
    var prompt = ""
    var width = 960
    var height = 512
    var duration = 2
    var seed = 42
    var randomSeed = true
    var referencePath: String?
    var sourceGenerationId: String?
    var projectId: String?
}
struct UnloadResponse: Codable { let ok: Bool; let modelStatus: ModelRuntimeStatus }
