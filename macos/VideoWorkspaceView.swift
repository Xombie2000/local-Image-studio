import AppKit
import AVKit
import SwiftUI
import UniformTypeIdentifiers

struct VideoWorkspaceView: View {
    @EnvironmentObject private var store: StudioStore
    var body: some View {
        HSplitView {
            VStack(spacing: 0) {
                ZStack {
                    Color.black.opacity(0.92)
                    if let video = store.selectedVideo, !video.archived {
                        NativeVideoPlayer(path: video.videoPath).id(video.id)
                    } else {
                        VStack(spacing: 14) {
                            Image(systemName: store.selectedVideo?.archived == true ? "archivebox" : "film.stack")
                                .font(.system(size: 44, weight: .light)).foregroundStyle(.secondary)
                            Text(store.selectedVideo?.archived == true ? "Restore this project to play its videos" : "Bring your ideas into motion")
                                .font(.title2)
                            Text("Generate with LTX-2.5, animate an image, or import a local video.")
                                .font(.callout).foregroundStyle(.secondary)
                        }.padding(24).foregroundStyle(.white)
                    }
                }.frame(minHeight: 220, maxHeight: .infinity)
                if let video = store.selectedVideo {
                    HStack {
                        Text(video.summary).font(.caption.monospacedDigit())
                        Spacer()
                        Button("Reuse settings") { store.reuseVideoSettings(video) }
                        Button("Reveal", systemImage: "folder") { store.revealVideo() }.disabled(video.archived)
                        Menu {
                            Button("No Project") { store.moveVideo(to: nil) }
                            ForEach(store.projects.filter { !$0.archived }) { project in
                                Button(project.name) { store.moveVideo(to: project.id) }
                            }
                        } label: { Image(systemName: "folder.badge.plus") }.help("Move to Project")
                        .disabled(store.activeJob != nil || video.archived)
                        Button("2× Upscale (non-AI)") { Task { await store.upscaleVideo() } }
                            .disabled(store.activeJob != nil || video.archived || store.videoSubmitting)
                    }.padding(12)
                }
                Divider()
                HStack {
                    Text("Video Library").font(.headline)
                    Text("\(store.visibleVideos.count)").foregroundStyle(.secondary)
                    Spacer()
                    Button("Import Videos…", systemImage: "square.and.arrow.down") { store.importVideos() }
                        .disabled(store.activeJob != nil || store.videoSubmitting)
                }.padding(.horizontal, 14).padding(.top, 10)
                ScrollView(.horizontal) {
                    HStack(spacing: 12) {
                        ForEach(store.visibleVideos) { video in
                            Button { store.selectedVideo = video } label: {
                                VStack(alignment: .leading, spacing: 5) {
                                    ZStack(alignment: .bottomTrailing) {
                                        if let image = NSImage(contentsOfFile: video.thumbnailPath) {
                                            Image(nsImage: image).resizable().scaledToFill()
                                                .frame(width: 160, height: 90).clipped()
                                        } else { Color.gray.opacity(0.2).frame(width: 160, height: 90) }
                                        Text(String(format: "%.1f s", video.duration)).font(.caption2.monospacedDigit())
                                            .padding(4).background(.black.opacity(0.7)).foregroundStyle(.white)
                                    }.clipShape(RoundedRectangle(cornerRadius: 6))
                                    Text(video.title).font(.caption).lineLimit(1)
                                    Text(video.upscaleMethod == nil ? video.model : "2× · non-AI")
                                        .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }.frame(width: 160).padding(6)
                                    .background(store.selectedVideo?.id == video.id ? Color.accentColor.opacity(0.16) : .clear)
                                    .clipShape(RoundedRectangle(cornerRadius: 9))
                                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(store.selectedVideo?.id == video.id ? Color.accentColor : .clear))
                            }.buttonStyle(.plain)
                            .contextMenu {
                                Button("Reuse settings") { store.reuseVideoSettings(video) }
                                Button("Delete library copy", role: .destructive) { store.deleteVideo(video) }
                                    .disabled(video.archived || store.activeJob != nil)
                            }
                        }
                        if store.visibleVideos.isEmpty {
                            Text("Your videos will appear here. Imported originals stay in place.")
                                .font(.callout).foregroundStyle(.secondary).frame(height: 126)
                        }
                    }.padding(12)
                }.frame(height: 164)
            }.frame(minWidth: 380)
            VideoControlsView().frame(minWidth: 300, idealWidth: 330, maxWidth: 390)
        }
    }
}

// Persistent SwiftUI controls keep playback discoverable and accessible while
// AVKit owns rendering, decoding and audio. Observers are released on selection.
@MainActor final class VideoPlaybackState: ObservableObject {
    let player = AVPlayer()
    @Published var playing = false
    @Published var position: Double = 0
    @Published var duration: Double = 1
    @Published var muted = false
    private var observer: Any?
    private var endObserver: NSObjectProtocol?
    private var status: NSKeyValueObservation?
    private var path: String?

    func load(_ path: String) {
        guard self.path != path else { return }
        stop()
        self.path = path
        let item = AVPlayerItem(url: URL(fileURLWithPath: path))
        player.replaceCurrentItem(with: item)
        endObserver = NotificationCenter.default.addObserver(forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.playing = false
                self.position = self.duration
            }
        }
        status = item.observe(\.status, options: [.new]) { item, _ in
            Task { @MainActor in
                if item.status == .failed { StudioStore.shared.errorMessage = item.error?.localizedDescription ?? L10n.text("This video could not be played.") }
            }
        }
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main) { [weak self] time in
            Task { @MainActor in
                guard let self else { return }
                self.position = time.seconds.isFinite ? time.seconds : 0
                let length = self.player.currentItem?.duration.seconds ?? 0
                if length.isFinite && length > 0 { self.duration = length }
                self.playing = self.player.rate > 0
            }
        }
    }
    func toggle() {
        if playing { player.pause(); playing = false }
        else {
            if position >= duration - 0.05 { seek(0) }
            player.play(); playing = true
        }
    }
    func seek(_ seconds: Double) {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        position = seconds
    }
    func stop() {
        player.pause()
        if let observer { player.removeTimeObserver(observer) }
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        observer = nil
        endObserver = nil
        status = nil
        player.replaceCurrentItem(with: nil)
        playing = false
        position = 0
        path = nil
    }
}

@MainActor struct NativeVideoPlayer: View {
    let path: String
    @StateObject private var playback = VideoPlaybackState()
    var body: some View {
        VStack(spacing: 0) {
            VideoSurface(player: playback.player)
            HStack(spacing: 12) {
                Button { playback.seek(0) } label: { Image(systemName: "backward.end.fill") }
                    .help("Restart video").accessibilityLabel("Restart video")
                Button { playback.toggle() } label: { Image(systemName: playback.playing ? "pause.fill" : "play.fill") }
                    .accessibilityLabel(playback.playing ? "Pause video" : "Play video")
                Slider(value: Binding(get: { playback.position }, set: { playback.seek($0) }), in: 0...max(playback.duration, playback.position, 0.01))
                    .accessibilityLabel("Video position")
                Text(String(format: "%.1f / %.1f s", playback.position, playback.duration))
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                Button {
                    playback.muted.toggle()
                    playback.player.isMuted = playback.muted
                } label: { Image(systemName: playback.muted ? "speaker.slash" : "speaker.wave.2") }
                    .accessibilityLabel("Toggle video sound")
            }.buttonStyle(.plain).padding(12).background(Color(nsColor: .windowBackgroundColor))
        }
        .onAppear { playback.load(path) }
        .onDisappear { playback.stop() }
    }
}

struct VideoSurface: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        view.player = player
        return view
    }
    func updateNSView(_ view: AVPlayerView, context: Context) { view.player = player }
    static func dismantleNSView(_ view: AVPlayerView, coordinator: ()) { view.player = nil }
}

struct VideoControlsView: View {
    @EnvironmentObject private var store: StudioStore
    @State private var targeted = false
    private var busy: Bool { store.activeJob != nil || store.videoSubmitting }
    private var resolution: Binding<String> {
        Binding(get: { "\(store.videoDraft.width)x\(store.videoDraft.height)" }, set: { value in
            let size = value.split(separator: "x").compactMap { Int($0) }
            if size.count == 2 { store.videoDraft.width = size[0]; store.videoDraft.height = size[1] }
        })
    }
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Create Video").font(.title2.weight(.semibold))
                        Text("LTX-2.5 · Distilled Q8").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Image(systemName: "sparkles.tv").font(.title2).foregroundStyle(Color.accentColor)
                }
                if let notice = store.videoCapabilities?.notice {
                    Label(notice, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
                }
                VStack(alignment: .leading, spacing: 7) {
                    Text("Prompt").font(.headline)
                    TextEditor(text: $store.videoDraft.prompt).font(.body)
                        .frame(minHeight: 110, maxHeight: 150).padding(6)
                        .background(Color(nsColor: .textBackgroundColor))
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.2)))
                        .accessibilityLabel("Video prompt")
                    Text("Describe the scene, motion, camera and sound.").font(.caption).foregroundStyle(.secondary)
                }
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Reference image").font(.headline)
                        Spacer()
                        if store.videoDraft.referencePath != nil {
                            Button("Clear") { store.videoDraft.referencePath = nil; store.videoDraft.sourceGenerationId = nil }
                        }
                    }
                    Button { store.chooseVideoReference() } label: {
                        HStack(spacing: 10) {
                            if let path = store.videoDraft.referencePath, let image = NSImage(contentsOfFile: path) {
                                Image(nsImage: image).resizable().scaledToFit().frame(width: 56, height: 52)
                                Text(URL(fileURLWithPath: path).lastPathComponent).lineLimit(2)
                            } else {
                                Image(systemName: "photo.badge.plus").font(.title2)
                                Text("Drop an image or browse\nOptional · first frame").font(.caption)
                            }
                            Spacer()
                        }.padding(12).frame(maxWidth: .infinity, minHeight: 74)
                            .background(Color.accentColor.opacity(targeted ? 0.16 : 0.05))
                            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.accentColor.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [5])))
                    }.buttonStyle(.plain)
                    .onDrop(of: [UTType.fileURL], isTargeted: $targeted) { providers in
                        guard let provider = providers.first else { return false }
                        _ = provider.loadObject(ofClass: URL.self) { url, _ in
                            if let url { Task { @MainActor in store.attachVideoReference(url) } }
                        }
                        return true
                    }
                }
                Divider()
                Picker("Resolution", selection: resolution) {
                    Text("448 × 320 · Quick test").tag("448x320")
                    Text("960 × 512 · Landscape").tag("960x512")
                    Text("1280 × 704 · Landscape").tag("1280x704")
                    Text("512 × 960 · Portrait").tag("512x960")
                    Text("704 × 1280 · Portrait").tag("704x1280")
                    Text("768 × 768 · Square").tag("768x768")
                }
                Stepper("Duration: \(store.videoDraft.duration) s", value: $store.videoDraft.duration, in: 1...20)
                Text("24 fps · Actual duration \(String(format: "%.2f", Double(store.videoDraft.duration) + 1.0 / 24)) s")
                    .font(.caption).foregroundStyle(.secondary)
                HStack {
                    Toggle("Random seed", isOn: $store.videoDraft.randomSeed)
                    if !store.videoDraft.randomSeed { TextField("Seed", value: $store.videoDraft.seed, format: .number).frame(width: 115) }
                }
                Picker("Project", selection: $store.videoDraft.projectId) {
                    Text("No Project").tag(String?.none)
                    ForEach(store.projects.filter { !$0.archived }) { project in Text(project.name).tag(Optional(project.id)) }
                }
                Button {
                    Task { await store.generateVideo() }
                } label: {
                    Label(store.videoDraft.referencePath == nil ? "Generate Video" : "Animate Image", systemImage: "play.rectangle.fill")
                        .frame(maxWidth: .infinity).padding(.vertical, 5)
                }.buttonStyle(.borderedProminent).controlSize(.large)
                    .disabled(busy || store.videoDraft.prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || store.videoCapabilities?.available != true)
                if let job = store.activeJob {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text(job.phase?.capitalized ?? "Processing").font(.headline)
                            Spacer()
                            if job.kind == "video" || job.kind == "video_upscale" {
                                Button("Cancel") { Task { await store.cancelVideo() } }
                            }
                        }
                        Text(job.message).font(.caption).lineLimit(3).textSelection(.enabled)
                        if let elapsed = job.elapsed { Text(String(format: "%.0f seconds elapsed", elapsed)).font(.caption.monospacedDigit()).foregroundStyle(.secondary) }
                    }.padding(12).background(.quaternary).clipShape(RoundedRectangle(cornerRadius: 8))
                }
                Text("Runs locally. Image and video jobs share one processing slot. Models unload before video generation.")
                    .font(.caption).foregroundStyle(.secondary)
                if let video = store.selectedVideo {
                    Divider()
                    Text("Video Info").font(.headline)
                    Text(video.title).font(.callout).textSelection(.enabled)
                    Text("\(video.model) · \(video.quantization ?? "—")\n\(video.summary)\nSeed: \(video.seed.map(String.init) ?? "Unknown")")
                        .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    Text(video.createdAt).font(.caption2).foregroundStyle(.secondary)
                    if let elapsed = video.generationTime { Text(String(format: "Processing: %.1f s", elapsed)).font(.caption) }
                    if let method = video.upscaleMethod { Text(method).font(.caption) }
                    if video.sourceGenerationId != nil { Label("Animated from an image in this library", systemImage: "photo").font(.caption) }
                    if video.parentId != nil { Label("Derived from a video in this library", systemImage: "arrow.triangle.branch").font(.caption) }
                }
                Divider()
                Text("Video upscaling uses FFmpeg Lanczos (non-AI). AI temporal upscaling is not enabled.")
                    .font(.caption2).foregroundStyle(.secondary)
            }.padding(18)
        }.background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
    }
}
