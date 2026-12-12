import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

/// Restores a spoken address only when the source, target and local picture all agree.
enum SubtitleSpokenURL {
    struct Address: Equatable, Sendable {
        let host: String
        let path: String

        var key: String { Self.hostKey(host) + "/" + path }
        static func hostKey(_ host: String) -> String {
            let folded = host.lowercased()
            return folded.hasPrefix("www.") ? String(folded.dropFirst(4)) : folded
        }
    }

    struct Candidate {
        let address: Address
        let replacedTail: Range<String.Index>
    }

    private static let host = #"(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,16}"#
    private static let spoken = try! NSRegularExpression(
        pattern: #"(?i)(?<![A-Za-z0-9_./@-])("# + host + #")[ \t]+(?:backslash|forward slash|slash)[ \t]+([a-z][a-z0-9-]{0,63})[.!?]?[ \t]*$"#)
    private static let pictured = try! NSRegularExpression(
        pattern: #"(?i)(?<![a-z0-9_.@/-])((?:https?://)?)("# + host + #")/([a-z][a-z0-9-]{0,63})(?![a-z0-9_./%?#&=~+:-])"#)
    private static let targetTail = try! NSRegularExpression(
        pattern: #"(?i)(?:前往|访问|打开|转到|登陆|登录|到|进入|网址(?:是|为)?)[ \t]*((?:("# + host + #")|(?:[\p{Han}]{1,4})?(?:官方网站|官网|网站))?[ \t]*(?:\b(?:backslash|forward slash|slash)\b|反斜杠|斜杠)[ \t]*([\p{Han}]{1,12}|[a-z][a-z0-9-]{0,63}(?:页面|页)?))(?=[.!?。！？ \t]*$)"#)
    private static let unsafeTail = try! NSRegularExpression(pattern: #"(?:然后|之后|就能|就可|或者|否则|无需|但是|不必|并且|同时|即可|点击|办理|获取|申请|登记|注册|查看|登录|提交|下载)"#)

    static func needsAddressCheck(source: String, target: String) -> Bool {
        guard let match = spoken.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
              let domain = capture(1, of: match, in: source), let path = capture(2, of: match, in: source) else { return false }
        return !pictured.matches(in: target, range: NSRange(target.startIndex..., in: target)).contains {
            capture(2, of: $0, in: target).map(Address.hostKey) == Address.hostKey(domain)
                && capture(3, of: $0, in: target) == path
        }
    }

    static func candidate(source: String, target: String) -> Candidate? {
        let fullSource = NSRange(source.startIndex..., in: source)
        guard !source.contains(where: \.isNewline),
              !target.contains(where: \.isNewline),
              source != target,
              let voice = spoken.firstMatch(in: source, range: fullSource),
              let sourceHost = capture(1, of: voice, in: source),
              let sourcePath = capture(2, of: voice, in: source) else { return nil }
        let addr = Address(host: sourceHost, path: sourcePath)
        let fullTarget = NSRange(target.startIndex..., in: target)
        // Do not replace or warn about an already-correct clickable-style address.
        if pictured.matches(in: target, range: fullTarget).contains(where: {
            capture(2, of: $0, in: target).map(Address.hostKey) == Address.hostKey(sourceHost)
                && capture(3, of: $0, in: target) == sourcePath
        }) { return nil }
        // Only replace a destination noun phrase after a navigation verb.
        if let tail = target.range(of: #"(?<=前往|访问|打开|进入)[\p{Han}]{1,6}官网[\p{Han}]{1,12}页面(?=[。！？ ]*$)"#, options: .regularExpression),
           String(target[tail]).range(of: #"(?:申请|并|后|或|点击|提交|办理|登录|下载|如果|前往|访问|无需|可以|然后)"#, options: .regularExpression) == nil {
            return Candidate(address: addr, replacedTail: tail)
        }
        guard let bad = targetTail.firstMatch(in: target, range: fullTarget),
              let tail = Range(bad.range(at: 1), in: target),
              let translatedPath = capture(3, of: bad, in: target),
              tail.lowerBound != target.startIndex else { return nil }
        // Require an intact destination clause; never replace arbitrary dialogue or a whole subtitle.
        guard unsafeTail.firstMatch(in: translatedPath, range: NSRange(translatedPath.startIndex..., in: translatedPath)) == nil else { return nil }
        if let translatedHost = capture(2, of: bad, in: target),
           Address.hostKey(translatedHost) != Address.hostKey(sourceHost) { return nil }
        return Candidate(address: addr, replacedTail: tail)
    }

    // Some models swap two consecutive subtitles: a later application clause
    // appears before the spoken address. Require corroborating source, target,
    // same host, and the full visible address before swapping them back.
    static func borrowedAddress(source: String, following: String, target: String, nextTarget: String) -> Address? {
        guard !target.contains(where: \.isNewline), !nextTarget.contains(where: \.isNewline),
              source.range(of: #"(?i)\b(?:go to|visit|navigate to)\s+"#, options: .regularExpression) != nil,
              following.range(of: #"(?i)^\s*(?:and\s+)?(?:apply|register|sign up)\b"#, options: .regularExpression) != nil,
              target.range(of: #"^\s*(?:并|然后)?(?:申请|申领|申办|办理)[\p{Han} ]{2,22}[。！？]?$"#,
                           options: .regularExpression) != nil,
              let match = spoken.firstMatch(in: source, range: NSRange(source.startIndex..., in: source)),
              let domain = capture(1, of: match, in: source), let path = capture(2, of: match, in: source),
              let navigation = nextTarget.range(of: #"(?:前往|访问|打开|进入)[ \t]*"#, options: .regularExpression)
        else { return nil }
        let destination = String(nextTarget[navigation.upperBound...])
        guard destination.range(of: #"(?i)^"# + host + #"[ \t]*(?:网站|官网|网页)?[。！？. \t]*$"#,
                                            options: .regularExpression) != nil,
              let plain = destination.range(of: #"(?i)^"# + host, options: .regularExpression),
              Address.hostKey(String(destination[plain])) == Address.hostKey(domain) else { return nil }
        return Address(host: domain, path: path)
    }

    static func restoreBorrowedAddress(_ candidate: Address, target: String, nextTarget: String,
                                       frames: [[String]]) -> (first: String, second: String)? {
        guard let link = verifiedAddress(for: candidate, frames: frames),
              let navigation = nextTarget.range(of: #"(?:前往|访问|打开|进入)[ \t]*"#,
                                                options: .regularExpression) else { return nil }
        let prefix = nextTarget[..<navigation.upperBound].trimmingCharacters(in: .whitespaces)
        return (prefix + " " + link, target)
    }

    static func verifiedAddress(for candidate: Address, frames: [[String]]) -> String? {
        var observed: [String: Int] = [:]
        for strings in frames {
            let urls = Set(strings.flatMap { text in
                pictured.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match -> String? in
                    Range(match.range, in: text).map { String(text[$0]) }
                }
            })
            // Multiple unrelated URLs within a frame are not corroboration.
            guard urls.count == 1, let value = urls.first,
                  let match = pictured.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)),
                  let seenHost = capture(2, of: match, in: value),
                  capture(3, of: match, in: value) == candidate.path,
                  Address.hostKey(seenHost) == Address.hostKey(candidate.host) else { continue }
            observed[value, default: 0] += 1
        }
        // Prefer exact characters as shown on screen, not a URL assembled from guesses.
        return observed.sorted { $0.value > $1.value }.first { $0.value >= 2 }?.key
    }

    static func apply(_ target: String, using candidate: Candidate, frames: [[String]]) -> String? {
        guard let onScreen = verifiedAddress(for: candidate.address, frames: frames) else { return nil }
        return target.replacingSubrangeWithSpace(candidate.replacedTail, onScreen)
    }

    static func scan(_ video: URL, endingAt endMs: Int) async -> [[String]] {
        guard video.isFileURL, FileManager.default.fileExists(atPath: video.path) else { return [] }
        return await Task.detached(priority: .utility) {
            let frames = AVAssetImageGenerator(asset: AVURLAsset(url: video))
            frames.appliesPreferredTrackTransform = true
            frames.maximumSize = CGSize(width: 1600, height: 1600)
            frames.requestedTimeToleranceBefore = CMTime(value: 100, timescale: 1000)
            frames.requestedTimeToleranceAfter = CMTime(value: 100, timescale: 1000)
            var output: [[String]] = []
            var actualFrames: Set<Int64> = []
            var visionUnavailable = false
            for offset in [0, 700, 1400, 2100] {
                let point = CMTime(value: Int64(max(0, endMs + offset)), timescale: 1000)
                guard let (image, actual) = try? await frames.image(at: point),
                      actual.isNumeric, actual.seconds.isFinite,
                      actualFrames.insert(Int64((actual.seconds * 1000).rounded())).inserted else { continue }
                if !visionUnavailable {
                    if let native = await recognizeWithVisionPromptly(image) {
                        output.append(native)
                        continue
                    }
                    // A cold/unavailable Vision backend must not stall successful subtitle export.
                    visionUnavailable = true
                }
                if let fallback = recognizeWithInstalledTesseract(image) {
                    output.append(fallback)
                } else {
                    break
                }
            }
            return output
        }.value
    }

    private static func recognizeWithVisionPromptly(_ image: CGImage) async -> [String]? {
        let (results, result) = AsyncStream<[String]?>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let vision = Task.detached(priority: .utility) {
            result.yield(try? recognizeWithVision(image))
            result.finish()
        }
        let timer = Task.detached(priority: .utility) {
            do { try await Task.sleep(for: .milliseconds(900)) }
            catch { return }
            result.yield(nil)
            result.finish()
        }
        defer {
            result.finish()
            vision.cancel()
            timer.cancel()
        }
        return await results.first(where: { _ in true }) ?? nil
    }

    private static func recognizeWithVision(_ image: CGImage) throws -> [String] {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        return (request.results ?? []).compactMap { observation in
            guard let top = observation.topCandidates(1).first, top.confidence >= 0.45 else { return nil }
            return top.string
        }
    }

    /// Optional system tool, never installed/downloaded by the app. Wholly local image and text.
    private static func recognizeWithInstalledTesseract(_ image: CGImage) -> [String]? {
        let fm = FileManager.default
        guard let executable = ["/opt/homebrew/bin/tesseract", "/usr/local/bin/tesseract"]
            .first(where: { fm.isExecutableFile(atPath: $0) }) else { return nil }
        let folder = fm.temporaryDirectory.appending(path: "shandian-ocr-" + UUID().uuidString, directoryHint: .isDirectory)
        guard (try? fm.createDirectory(at: folder, withIntermediateDirectories: false,
                                       attributes: [.posixPermissions: 0o700])) != nil else { return nil }
        defer { try? fm.removeItem(at: folder) }
        let file = folder.appending(path: "frame.jpg")
        guard let destination = CGImageDestinationCreateWithURL(file as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.90] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        let child = Process()
        let output = Pipe()
        child.executableURL = URL(fileURLWithPath: executable)
        child.arguments = [file.path, "stdout", "-l", "eng", "--psm", "11"]
        child.standardInput = FileHandle.nullDevice
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        guard (try? child.run()) != nil else { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        child.waitUntilExit()
        guard child.terminationStatus == 0, let text = String(data: data, encoding: .utf8) else { return nil }
        return text.split(whereSeparator: \.isNewline).map(String.init)
    }

    private static func capture(_ index: Int, of match: NSTextCheckingResult, in text: String) -> String? {
        Range(match.range(at: index), in: text).map { String(text[$0]) }
    }
}

private extension String {
    func replacingSubrangeWithSpace(_ range: Range<Index>, _ address: String) -> String {
        let prefix = self[..<range.lowerBound]
        return String(prefix) + (prefix.last?.isWhitespace == true ? "" : " ") + address + self[range.upperBound...]
    }
}
