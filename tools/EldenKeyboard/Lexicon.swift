// SPDX-License-Identifier: BSD-2-Clause-Patent
import Foundation

struct Suggestion: Equatable {
    let text: String
    let consumed: Int
}

enum NineKey {
    // Keep the key legends and the dictionary encoding in sync. Pinyin uses v for ü.
    static let groups = ["", "", "ABC", "DEF", "GHI", "JKL", "MNO", "PQRS", "TUV", "WXYZ"]
    private static let digits = Dictionary(uniqueKeysWithValues: groups.enumerated().flatMap { digit, letters in
        letters.lowercased().utf8.map { ($0, UInt8(48 + digit)) }
    })

    static func encode(_ reading: String) -> String? {
        let bytes = reading.utf8.compactMap { digits[$0] }
        guard !bytes.isEmpty, bytes.count == reading.utf8.count else { return nil }
        return String(decoding: bytes, as: UTF8.self)
    }
}

struct Lexicon: Sendable {
    static let pairs = ["zh/z", "ch/c", "sh/s", "n/l", "f/h", "an/ang", "en/eng", "in/ing"]
    private struct Entry: Sendable {
        let word: String
        let frequency: Int
    }
    private var index = [String: [Entry]]()
    // Index readings once. Never expand a digit string into all possible letter combinations.
    private var readings = [String: [String]]()
    // Prefixes with no selectable syllable yet, but at least one valid continuation.
    private var pendingDigits = Set<String>()
    private var gestures = [String: [String]]()
    private var english = [String: [String]]()

    init(url: URL) throws {
        try self.init(url: url, extraPackURLs: [])
    }

    init(url: URL?, extraPackURLs: [URL]) throws {
        if let url {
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
        }
        // Merge optional community `keyboard.lexicon` packs (bounded <= 4 MiB / 100k entries per pack).
        var extraCount = 0
        let maxExtraEntries = 100_000
        let maxFileBytes = 4 * 1024 * 1024
        for packURL in extraPackURLs {
            guard extraCount < maxExtraEntries,
                  let attrs = try? FileManager.default.attributesOfItem(atPath: packURL.path),
                  let fsize = attrs[.size] as? Int, fsize > 0, fsize <= maxFileBytes else {
                continue
            }
            if packURL.pathExtension.lowercased() == "json",
               let raw = try? Data(contentsOf: packURL),
               let obj = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
               let entries = obj["entries"] as? [[String: Any]] {
                for item in entries {
                    guard extraCount < maxExtraEntries else { break }
                    guard let code = (item["code"] as? String)?.lowercased(),
                          !code.isEmpty, code.count <= 30,
                          let word = item["word"] as? String,
                          !word.isEmpty, word.count <= 32 else { continue }
                    let freq = max(1, (item["freq"] as? Int) ?? 100_000)
                    if index[code] == nil {
                        gestures[Self.ends(code), default: []].append(code)
                    }
                    index[code, default: []].append(Entry(word: word, frequency: freq))
                    extraCount += 1
                }
            } else if let text = try? String(contentsOf: packURL, encoding: .utf8) {
                for line in text.split(separator: "\n") {
                    guard extraCount < maxExtraEntries else { break }
                    if line.hasPrefix("#") { continue }
                    let parts = line.split(whereSeparator: { $0 == "\t" || $0 == " " })
                    guard parts.count >= 2 else { continue }
                    let code = String(parts[0]).lowercased()
                    let word = String(parts[1])
                    guard !code.isEmpty, code.count <= 30, !word.isEmpty, word.count <= 32 else { continue }
                    let freq = parts.count >= 3 ? max(1, Int(parts[2]) ?? 100_000) : 100_000
                    if index[code] == nil {
                        gestures[Self.ends(code), default: []].append(code)
                    }
                    index[code, default: []].append(Entry(word: word, frequency: freq))
                    extraCount += 1
                }
            }
        }
        // Keep each reading sorted by final frequency so phrase scoring and prefix truncation
        // always see the highest-frequency entries first (matching candidate ranking).
        for key in index.keys {
            index[key]?.sort { $0.frequency > $1.frequency }
        }
        for code in index.keys {
            if let digits = NineKey.encode(code) { readings[digits, default: []].append(code) }
        }
        let entries = index
        for digits in readings.keys {
            for length in 1..<digits.count {
                let prefix = String(digits.prefix(length))
                if readings[prefix] != nil { break }
                pendingDigits.insert(prefix)
            }
            readings[digits]?.sort {
                let a = entries[$0]!.first!.frequency, b = entries[$1]!.first!.frequency
                return a == b ? $0 < $1 : a > b
            }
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
    private func phrase(_ code: String, nineKey: Bool = false) -> String? {
        let letters = Array(code.utf8)
        var best = Array(repeating: Double.infinity, count: letters.count + 1)
        var text = Array(repeating: "", count: letters.count + 1)
        best[0] = 0
        for start in letters.indices where best[start].isFinite {
            for end in (start + 1)...letters.count {
                let key = String(decoding: letters[start..<end], as: UTF8.self)
                let reading = nineKey ? readings[key]?.first : key
                guard let reading, let match = index[reading]?.first else { continue }
                let cost = best[start] + log(2_000_000 / Double(max(1, match.frequency)))
                if cost < best[end] {
                    best[end] = cost
                    text[end] = text[start] + match.word
                }
            }
        }
        return best.last!.isFinite ? text.last : nil
    }

    func canContinueDigits(_ digits: String) -> Bool {
        pendingDigits.contains(digits)
    }

    // Longer prefixes come first. Selecting a shorter reading consumes only its own digits.
    func spellings(for digits: String) -> [String] {
        guard (1...30).contains(digits.count), digits.utf8.allSatisfy({ (50...57).contains($0) }) else { return [] }
        return (1...digits.count).reversed().flatMap { readings[String(digits.prefix($0))] ?? [] }
    }

    func lookupDigits(_ digits: String, spelling: String? = nil, traditional: Bool) -> [Suggestion] {
        guard (1...30).contains(digits.count), digits.utf8.allSatisfy({ (50...57).contains($0) }) else { return [] }
        if let spelling {
            guard let prefix = NineKey.encode(spelling), digits.hasPrefix(prefix) else { return [] }
            return lookup(spelling, rules: [], traditional: traditional).filter { $0.consumed == spelling.count }
        }
        return candidates(digits, rules: [], traditional: traditional, nineKey: true)
    }

    func lookup(_ code: String, rules: Set<String>, traditional: Bool) -> [Suggestion] {
        candidates(code, rules: rules, traditional: traditional, nineKey: false)
    }

    private func candidates(_ code: String, rules: Set<String>, traditional: Bool, nineKey: Bool) -> [Suggestion] {
        guard !code.isEmpty, code.count <= 30 else { return [] }
        var seen = Set<String>()
        var result = [Suggestion]()
        for length in (1...code.count).reversed() {
            let prefix = String(code.prefix(length))
            let keys = nineKey ? (readings[prefix] ?? []) : variants(prefix, rules: rules)
            let matches = keys.enumerated().flatMap { position, key in
                (index[key] ?? []).prefix(96).map { ($0.word, $0.frequency / (nineKey || position == 0 ? 1 : 4)) }
            }.sorted { $0.1 > $1.1 }
            if length == code.count, matches.isEmpty, let sentence = phrase(code, nineKey: nineKey) {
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
