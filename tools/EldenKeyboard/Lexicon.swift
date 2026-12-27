// SPDX-License-Identifier: BSD-2-Clause-Patent
import Foundation

struct Suggestion: Equatable {
    let text: String
    let consumed: Int
}

struct Lexicon: Sendable {
    static let pairs = ["zh/z", "ch/c", "sh/s", "n/l", "f/h", "an/ang", "en/eng", "in/ing"]
    private struct Entry: Sendable {
        let word: String
        let frequency: Int
    }
    private var index = [String: [Entry]]()
    private var gestures = [String: [String]]()
    private var english = [String: [String]]()

    init(url: URL) throws {
        let data = try String(contentsOf: url, encoding: .utf8)
        for line in data.split(separator: "\n") {
            let parts = line.split(separator: " ")
            guard parts.count == 3, let freq = Int(parts[2]) else { continue }
            let code = String(parts[0])
            if index[code] == nil {
                gestures[Self.ends(code), default: []].append(code)
            }
            index[code, default: []].append(Entry(word: String(parts[1]), frequency: freq))
        }
        for code in index.keys {
            index[code]?.sort { $0.frequency > $1.frequency }
        }
        // The system word list stays on the Mac. Prefer everyday words when paths tie.
        let common =
            "hello world how are you thank thanks good morning night sorry yes please okay apple mac keyboard love welcome great nice today tomorrow home work time happy birthday friend about test help have what where when would could should this that there from input phone computer text message swipe quick brown fox jump over lazy dog code swift"
        for word in common.split(separator: " ") {
            english[Self.ends(String(word)), default: []].append(String(word))
        }
        if let list = try? String(contentsOfFile: "/usr/share/dict/words", encoding: .utf8) {
            for word in list.split(separator: "\n")
            where (3...14).contains(word.utf8.count)
                && word.utf8.allSatisfy({ (97...122).contains($0) })
            {
                let code = String(word)
                english[Self.ends(code), default: []].append(code)
            }
        }
    }

    private static func ends(_ s: String) -> String { String(s.prefix(1)) + s.suffix(1) }

    // Bound expansion even with every rule enabled. A final may precede the next initial.
    private func variants(_ raw: String, rules: Set<String>) -> [String] {
        var result = [raw]
        for rule in Self.pairs where rules.contains(rule) {
            let pair = rule.components(separatedBy: "/")
            for code in result {
                for i in 0...1 {
                    let source = pair[i]
                    for offset in code.indices where code[offset...].hasPrefix(source) {
                        let tail = code[offset...].dropFirst(source.count)
                        if rule.contains("an") || rule.contains("en") || rule.contains("in") {
                            if tail.first == "g" && !source.hasSuffix("g") { continue }
                        } else {
                            if offset != code.startIndex && !"aeiouvng".contains(code[code.index(before: offset)]) {
                                continue
                            }
                            if tail.first == "h" && pair[0].hasSuffix("h") { continue }
                        }
                        let next = String(code[..<offset]) + pair[1 - i] + tail
                        if !result.contains(next) { result.append(next) }
                        if result.count == 24 { return result }
                    }
                }
            }
        }
        return result
    }

    // Find a complete phrase without discarding shorter, selectable prefixes.
    // Costs are negative log probabilities with a small per-word penalty.
    private func phrase(_ code: String) -> String? {
        let letters = Array(code.utf8)
        var best = Array(repeating: Double.infinity, count: letters.count + 1)
        var text = Array(repeating: "", count: letters.count + 1)
        best[0] = 0
        for start in letters.indices where best[start].isFinite {
            for end in (start + 1)...letters.count {
                let key = String(decoding: letters[start..<end], as: UTF8.self)
                guard let match = index[key]?.first else { continue }
                let cost = best[start] + log(2_000_000 / Double(max(1, match.frequency)))
                if cost < best[end] {
                    best[end] = cost
                    text[end] = text[start] + match.word
                }
            }
        }
        return best.last!.isFinite ? text.last : nil
    }

    func lookup(_ code: String, rules: Set<String>, traditional: Bool) -> [Suggestion] {
        guard !code.isEmpty, code.count <= 30 else { return [] }
        var seen = Set<String>()
        var result = [Suggestion]()
        for length in (1...code.count).reversed() {
            let prefix = String(code.prefix(length))
            let matches = variants(prefix, rules: rules).enumerated().flatMap { position, key in
                (index[key] ?? []).prefix(96).map { ($0.word, $0.frequency / (position == 0 ? 1 : 4)) }
            }.sorted { $0.1 > $1.1 }
            if length == code.count, matches.isEmpty, let sentence = phrase(code) {
                let text =
                    traditional
                    ? sentence.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? sentence : sentence
                seen.insert(text)
                result.append(Suggestion(text: text, consumed: length))
            }
            for (word, _) in matches {
                let text =
                    traditional ? word.applyingTransform(StringTransform("Hans-Hant"), reverse: false) ?? word : word
                if seen.insert(text).inserted { result.append(Suggestion(text: text, consumed: length)) }
                if result.count == 96 { return result }
            }
        }
        return result
    }

    // Compare equal arc-length samples. Crossing unrelated keys along a straight
    // segment costs nothing, while a turn away from the intended path does.
    static func samples(_ points: [CGPoint]) -> [CGPoint] {
        guard let start = points.first else { return [] }
        var lengths = [CGFloat.zero]
        for (a, b) in zip(points, points.dropFirst()) {
            lengths.append(lengths.last! + hypot(b.x - a.x, b.y - a.y))
        }
        guard let total = lengths.last, total > 0 else { return [start] }
        var j = 1
        return (0..<24).map { i in
            let distance = total * (CGFloat(i) / 23)
            while j < points.count - 1 && lengths[j] < distance { j += 1 }
            let t = (distance - lengths[j - 1]) / max(0.001, lengths[j] - lengths[j - 1])
            let a = points[j - 1]
            let b = points[j]
            return CGPoint(x: a.x + t * (b.x - a.x), y: a.y + t * (b.y - a.y))
        }
    }

    func glide(path: [CGPoint], ends: String, centers: [Character: CGPoint], chinese: Bool) -> [String] {
        let reference = Self.samples(path)
        guard reference.count == 24 else { return [] }
        let pool = (chinese ? gestures : english)[ends] ?? []
        var scores = [(String, CGFloat)]()
        for (rank, word) in pool.enumerated() {
            let shape = Self.samples(word.compactMap { centers[$0] })
            guard shape.count == 24 else { continue }
            var error = CGFloat(rank) * 0.01
            for (a, b) in zip(reference, shape) { error += pow(a.x - b.x, 2) + pow(a.y - b.y, 2) }
            scores.append((word, error))
        }
        var unique = Set<String>()
        return scores.sorted { $0.1 < $1.1 }.compactMap { unique.insert($0.0).inserted ? $0.0 : nil }.prefix(8).map {
            $0
        }
    }
}

enum GlideGesture {
    static func started(from start: CGPoint, to point: CGPoint, key: CGSize) -> Bool {
        hypot((point.x - start.x) / max(key.width, 1),
              (point.y - start.y) / max(key.height, 1)) >= 0.72
    }

    static func endpoint(_ point: CGPoint, centers: [Character: CGPoint], key: CGSize) -> Character? {
        var distance: CGFloat = 0.90
        var nearest: Character?
        for (letter, center) in centers {
            let d = hypot((point.x - center.x) / max(key.width, 1),
                          (point.y - center.y) / max(key.height, 1))
            if d < distance {
                nearest = letter
                distance = d
            }
        }
        return nearest
    }
}
