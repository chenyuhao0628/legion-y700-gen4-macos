// SPDX-License-Identifier: BSD-2-Clause-Patent
import CoreGraphics

// One continuous, frequency-ordered collection. The first pages cover ordinary
// Chinese and English writing; mathematical and technical marks follow.
enum SymbolPager {
    static let pageSize = 30
    static let marks = [
        // Everyday Chinese and English punctuation.
        "，", "。", ",", ".", "？", "?", "！", "!", "、", "：",
        ":", "；", ";", "“", "”", "‘", "’", "\"", "'", "（",
        "）", "(", ")", "@", "/", "……", "…", "-", "_", "~",
        // Brackets, quotation variants and common ASCII symbols.
        "～", "·", "—", "——", "《", "》", "【", "】", "[", "]",
        "{", "}", "<", ">", "「", "」", "『", "』", "#", "$",
        "%", "&", "*", "+", "=", "\\", "`", "^", "|", "•",
        // Currency, arithmetic and measurement.
        "￥", "¥", "€", "£", "₩", "₹", "₽", "¢", "₫", "₪",
        "₦", "₱", "฿", "₴", "₸", "₺", "＋", "－", "×", "÷",
        "＝", "≠", "≈", "≤", "≥", "±", "‰", "℃", "℉", "°",
        // Higher mathematics.
        "∞", "√", "∛", "∜", "∑", "∏", "∫", "∮", "∂", "∆",
        "∇", "∈", "∉", "∋", "∌", "∩", "∪", "⊂", "⊃", "⊆",
        "⊇", "∅", "∀", "∃", "¬", "∧", "∨", "⊕", "⊗", "⊥",
        // Arrows, confirmation and favourites.
        "→", "←", "↑", "↓", "↔", "↕", "⇒", "⇐", "⇑", "⇓",
        "⇔", "↗", "↘", "↙", "↖", "⇄", "⇅", "⇆", "⇵", "↩",
        "↪", "↺", "↻", "✓", "✔", "✕", "✗", "✘", "★", "☆",
        // Shapes, publishing marks and less frequent technical symbols.
        "◦", "●", "○", "◆", "◇", "■", "□", "▲", "△", "▼",
        "▽", "§", "¶", "†", "‡", "©", "®", "™", "¡", "¿",
        "〈", "〉", "∥", "∠", "∝", "∴", "∵", "≡", "µ", "々",
    ]

    static var pageCount: Int { (marks.count + pageSize - 1) / pageSize }

    static func page(_ index: Int) -> [String] {
        guard index >= 0, index < pageCount else { return [] }
        let start = index * pageSize
        return Array(marks[start..<min(start + pageSize, marks.count)])
    }

    static func direction(from start: CGPoint, to end: CGPoint) -> Int {
        let dx = end.x - start.x, dy = end.y - start.y
        guard abs(dx) >= 22, abs(dx) > abs(dy) * 1.25 else { return 0 }
        return dx < 0 ? 1 : -1
    }

    static func destination(current: Int, from start: CGPoint, to end: CGPoint) -> Int {
        max(0, min(pageCount - 1, current + direction(from: start, to: end)))
    }
}
