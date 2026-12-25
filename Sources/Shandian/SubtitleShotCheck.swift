import AVFoundation
import Foundation

/// Check only proposed joins. Keep source timestamps intact even on variable-frame-rate material.
enum SubtitleShotCheck {
    static func isCut(_ before: [UInt8], _ after: [UInt8]) -> Bool {
        guard before.count == after.count, !before.isEmpty else { return false }
        let sum = zip(before, after).reduce(0) { $0 + abs(Int($1.0) - Int($1.1)) }
        guard sum > before.count * 42 else { return false }
        // A fast pan or scroll can change most pixels without changing the scene.
        // Require a substantial shift in the distribution of brightness as well.
        var difference = [Int](repeating: 0, count: 8)
        for (a, b) in zip(before, after) {
            difference[Int(a) / 32] += 1
            difference[Int(b) / 32] -= 1
        }
        return difference.map(abs).reduce(0, +) * 10 > before.count * 6
    }

    private static func thumbnail(_ image: CGImage) -> [UInt8]? {
        var pixels = [UInt8](repeating: 0, count: 16 * 9)
        let ok = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(data: buffer.baseAddress, width: 16, height: 9, bitsPerComponent: 8,
                                          bytesPerRow: 16, space: CGColorSpaceCreateDeviceGray(),
                                          bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: 16, height: 9))
            return true
        }
        return ok ? pixels : nil
    }

    static func group(_ input: [SubtitlePolisher.Cue], width: Int, video: URL, detailed: Bool) async -> [SubtitlePolisher.Cue] {
        let asset = AVURLAsset(url: video)
        let rate = try? await asset.loadTracks(withMediaType: .video).first?.load(.nominalFrameRate)
        let frame = rate.flatMap { $0.isFinite && $0 >= 10 && $0 <= 240 ? Int((1000 / $0).rounded()) : nil } ?? 40
        let proposed = SubtitlePhraseLayout.joinFragments(input, presentationWidth: width, frameMs: frame)
        guard detailed, rate != nil, proposed.count < input.count else { return proposed }
        let kept = Set(proposed.map(\.startMs))
        let candidates = input.map(\.startMs).filter { !kept.contains($0) }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.maximumSize = CGSize(width: 96, height: 96)
        let tolerance = CMTime(value: Int64(frame), timescale: 1000)
        generator.requestedTimeToleranceBefore = tolerance
        generator.requestedTimeToleranceAfter = tolerance
        let started = ContinuousClock.now
        var cuts = Set<Int>()
        // Distribute a bounded sample throughout long clips. Never introduce new joins on a second pass.
        let count = min(candidates.count, 48)
        var requests: [CMTime] = []
        var lookup: [CMTime: Int] = [:]
        for i in 0..<count {
            let t = candidates[i * candidates.count / count]
            for offset in [-2 * frame, 2 * frame] {
                let time = CMTime(value: Int64(max(0, t + offset)), timescale: 1000)
                requests.append(time)
                lookup[time] = t
            }
        }
        // One ordered decode pass lets adjacent samples share keyframes. Arrival order is not guaranteed.
        var first: [Int: [UInt8]] = [:]
        for await response in generator.images(for: requests) {
            if Task.isCancelled || started.duration(to: .now) > .seconds(4) {
                generator.cancelAllCGImageGeneration()
                break
            }
            guard case .success(let time, let image, _) = response,
                  let t = lookup[time], let pixels = thumbnail(image) else { continue }
            if let prior = first.removeValue(forKey: t) {
                if isCut(prior, pixels) { cuts.insert(t) }
            } else {
                first[t] = pixels
            }
        }
        guard !cuts.isEmpty else { return proposed }
        return SubtitlePhraseLayout.joinFragments(input, presentationWidth: width, cuts: cuts.union(kept), frameMs: frame)
    }
}
