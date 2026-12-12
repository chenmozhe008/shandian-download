import Foundation

enum RollingSubtitlePlayback {
    struct Word: Equatable { let text: String; let start: Int }
    private typealias Cue = SubtitlePolisher.Cue

    private static let boundary = try! NSRegularExpression(
        pattern: #"(?<=[.!?])\s+(?=[A-Z“"])|(?<=,)\s+|(?i)\s+(?=(?:using|so that|which|especially|because|but|and then|natively|mean\s+(?:it|they|you|we)|what\s+(?:people|you|we|they)|and\s+[a-z]+ing)\b)"#)
    private static let hardEnd = try! NSRegularExpression(pattern: #"[.!?]$"#)
    private static let abbreviation = try! NSRegularExpression(pattern: #"(?i)(?:\b(?:mr|mrs|ms|dr|prof|st|vs|etc)\.|\b[A-Z]\.)$"#)
    private static let terms = try! NSRegularExpression(pattern: #"[a-zA-Z]+(?:['’][a-zA-Z]+)?|[0-9]+"#)

    private static func parts(_ text: String, allowSoft: Bool) -> [String] {
        func matches(_ regex: NSRegularExpression, _ s: String) -> Bool {
            regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
        }
        var values: [String] = []
        var start = text.startIndex
        for hit in boundary.matches(in: text, range: NSRange(text.startIndex..., in: text)) {
            guard let span = Range(hit.range, in: text), span.lowerBound > start else { continue }
            let before = String(text[start..<span.lowerBound])
            let after = String(text[span.upperBound...])
            let sentence = matches(hardEnd, before)
            guard (sentence || allowSoft), !(sentence && matches(abbreviation, before)),
                  words(before).count >= (sentence ? 2 : 5),
                  words(after).count >= (sentence ? 2 : 3) else { continue }
            values.append(before)
            start = span.upperBound
        }
        values.append(String(text[start...]))
        return values
    }

    private static func words(_ text: String) -> [String] {
        terms.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap {
            Range($0.range, in: text).map { text[$0].lowercased().replacingOccurrences(of: "’", with: "'") }
        }
    }

    // Translation sentence boundaries are not display time codes. A split is
    // allowed only at a matching source boundary or an unambiguous audio anchor.
    static func timed(_ groups: [SubtitlePolisher.Cue], original: [SubtitlePolisher.Cue], audio: [Word]) -> [SubtitlePolisher.Cue] {
        let maxUnsplit = 5900
        var output: [Cue] = []
        var cursor = 0
        for group in groups {
            var source: [Cue] = []
            while cursor < original.count, original[cursor].startMs <= group.endMs {
                let item = original[cursor]
                guard item.startMs < group.endMs || (source.isEmpty && item.startMs == group.startMs) else { break }
                source.append(item)
                cursor += 1
            }
            guard !source.isEmpty, words(source.map(\.text).joined(separator: " ")) == words(group.text) else { return original }
            guard source.count > 1 else { output.append(group); continue }
            func plans(_ phrases: [String]) -> [Cue]? {
                guard phrases.count > 1 else { return nil }
                var starts = [group.startMs]
                for next in phrases.dropFirst() {
                    let keys = Array(words(next).prefix(3))
                    let lower = (starts.last ?? group.startMs) + 700
                    let upper = group.endMs - 650
                    guard keys.count >= 2, lower <= upper else { return nil }
                    func audioHits(_ prefix: [String]) -> [Int] {
                        audio.indices.filter { i in
                            let t = audio[i].start - 150
                            guard t >= lower, t <= upper, i + prefix.count <= audio.count else { return false }
                            return audio[i..<(i + prefix.count)].map(\.text) == prefix
                        }
                    }
                    let originalPrefix = Array(keys.prefix(2))
                    let sourceTimes = source.filter { $0.startMs >= lower && $0.startMs <= upper
                        && Array(words($0.text).prefix(2)) == originalPrefix }.map(\.startMs)
                    let hits = audioHits(keys)
                    if hits.count == 1 {
                        starts.append(audio[hits[0]].start - 150)
                    } else if sourceTimes.count == 1 {
                        starts.append(sourceTimes[0])
                    } else {
                        return nil
                    }
                }
                let ends = Array(starts.dropFirst()) + [group.endMs]
                guard zip(starts, ends).allSatisfy({ $1 - $0 <= 6650 }) else { return nil }
                return phrases.indices.map { i in
                    var cue = group
                    cue.startMs = starts[i]
                    cue.endMs = ends[i]
                    cue.text = phrases[i]
                    return cue
                }
            }
            let sentences = parts(group.text, allowSoft: false)
            if let timedSentences = plans(sentences) {
                output.append(contentsOf: timedSentences)
            } else if sentences.count == 1 && group.endMs - group.startMs <= maxUnsplit {
                output.append(group)
            } else if let timedPhrases = plans(parts(group.text, allowSoft: true)) {
                output.append(contentsOf: timedPhrases)
            } else {
                // No evidence for the split: leave the short original windows.
                output.append(contentsOf: source)
            }
        }
        // A malformed source must never lose a row because of this transform.
        return cursor == original.count ? output : original
    }

    static func whisperWords(_ data: Data) -> [Word] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let segments = root["transcription"] as? [[String: Any]] else { return [] }
        var output: [Word] = []
        for segment in segments {
            guard let tokens = segment["tokens"] as? [[String: Any]] else { continue }
            var raw = ""
            var time: Int?
            func flush() {
                if let time {
                    for word in words(raw) { output.append(.init(text: word, start: time)) }
                }
                raw = ""; time = nil
            }
            for token in tokens {
                guard let text = token["text"] as? String, !text.isEmpty, !text.hasPrefix("["),
                      let cs = token["t_dtw"] as? Int, (0...36_500).contains(cs) else { continue }
                if text.first?.isWhitespace == true { flush() }
                if time == nil { time = cs * 10 }
                raw += text
            }
            flush()
        }
        return output
    }

    static func audioWords(for media: URL, tools: SubtitleTranscriber.Tools, durationMs: Int) async -> [Word] {
        guard (1...360_000).contains(durationMs),
              let dtw = SubtitleTranscriber.dtwModelName(for: tools.model) else { return [] }
        let task = Task.detached(priority: .userInitiated) { () -> [Word] in
            let fm = FileManager.default
            let work = fm.temporaryDirectory.appendingPathComponent("shandian-align-" + UUID().uuidString, isDirectory: true)
            guard (try? fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])) != nil else { return [] }
            defer { try? fm.removeItem(at: work) }
            func run(_ executable: String, _ args: [String], timeout: TimeInterval) -> Bool {
                guard !Task.isCancelled else { return false }
                let p = Process()
                p.executableURL = URL(fileURLWithPath: executable)
                p.arguments = args
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                do { try p.run() } catch { return false }
                let deadline = Date().addingTimeInterval(timeout)
                while p.isRunning, Date() < deadline, !Task.isCancelled {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                if p.isRunning { p.terminate(); return false }
                return p.terminationStatus == 0
            }
            let wav = work.appendingPathComponent("audio.wav")
            guard run(tools.ffmpeg, ["-nostdin","-v","error","-i",media.path,"-map","0:a:0","-vn","-t","360","-ac","1","-ar","16000","-c:a","pcm_s16le",wav.path],timeout: 15) else { return [] }
            let transcript = work.appendingPathComponent("audio")
            guard run(tools.whisper, ["-m",tools.model,"-f",wav.path,"-l","en","-dtw",dtw,"-sow","-ojf","-of",transcript.path],timeout: 75),
                  let data = try? Data(contentsOf: transcript.appendingPathExtension("json")) else { return [] }
            return whisperWords(data)
        }
        return await withTaskCancellationHandler(operation: { await task.value }, onCancel: { task.cancel() })
    }
}
