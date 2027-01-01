import AVFoundation
import Foundation

// Opt-in local-media playback test; no inference or network access.
@main struct VideoPlaybackTests {
    @MainActor static func main() async throws {
        for path in CommandLine.arguments.dropFirst() {
            let asset = AVURLAsset(url: URL(fileURLWithPath: path))
            let playable = try await asset.load(.isPlayable)
            precondition(playable, "AVFoundation cannot play \(path)")
            let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
            player.isMuted = true
            player.play()
            for _ in 0..<100 {
                if player.currentTime().seconds > 0.15 { break }
                if player.currentItem?.status == .failed { throw player.currentItem!.error! }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            precondition(player.currentTime().seconds > 0.15, "Playback did not advance")
            print("PASS: native playback advanced: \(URL(fileURLWithPath: path).lastPathComponent)")
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
    }
}
