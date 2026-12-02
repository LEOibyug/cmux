/// Text-only counterpart of OMP's Kitty placements; consulted on copy/export, never on paint.
enum TerminalMathMarker {
    nonisolated static let placeholder: Unicode.Scalar = "\u{10EEEE}"

    // Indices 0...255 of Kitty's rowcolumn-diacritics.txt, as in Ghostty's graphics_unicode.zig.
    private nonisolated static let diacritics: [UInt32] = [
        0x0305, 0x030D, 0x030E, 0x0310, 0x0312, 0x033D, 0x033E, 0x033F, 0x0346, 0x034A, 0x034B, 0x034C, 0x0350, 0x0351, 0x0352, 0x0357,
        0x035B, 0x0363, 0x0364, 0x0365, 0x0366, 0x0367, 0x0368, 0x0369, 0x036A, 0x036B, 0x036C, 0x036D, 0x036E, 0x036F, 0x0483, 0x0484,
        0x0485, 0x0486, 0x0487, 0x0592, 0x0593, 0x0594, 0x0595, 0x0597, 0x0598, 0x0599, 0x059C, 0x059D, 0x059E, 0x059F, 0x05A0, 0x05A1,
        0x05A8, 0x05A9, 0x05AB, 0x05AC, 0x05AF, 0x05C4, 0x0610, 0x0611, 0x0612, 0x0613, 0x0614, 0x0615, 0x0616, 0x0617, 0x0657, 0x0658,
        0x0659, 0x065A, 0x065B, 0x065D, 0x065E, 0x06D6, 0x06D7, 0x06D8, 0x06D9, 0x06DA, 0x06DB, 0x06DC, 0x06DF, 0x06E0, 0x06E1, 0x06E2,
        0x06E4, 0x06E7, 0x06E8, 0x06EB, 0x06EC, 0x0730, 0x0732, 0x0733, 0x0735, 0x0736, 0x073A, 0x073D, 0x073F, 0x0740, 0x0741, 0x0743,
        0x0745, 0x0747, 0x0749, 0x074A, 0x07EB, 0x07EC, 0x07ED, 0x07EE, 0x07EF, 0x07F0, 0x07F1, 0x07F3, 0x0816, 0x0817, 0x0818, 0x0819,
        0x081B, 0x081C, 0x081D, 0x081E, 0x081F, 0x0820, 0x0821, 0x0822, 0x0823, 0x0825, 0x0826, 0x0827, 0x0829, 0x082A, 0x082B, 0x082C,
        0x082D, 0x0951, 0x0953, 0x0954, 0x0F82, 0x0F83, 0x0F86, 0x0F87, 0x135D, 0x135E, 0x135F, 0x17DD, 0x193A, 0x1A17, 0x1A75, 0x1A76,
        0x1A77, 0x1A78, 0x1A79, 0x1A7A, 0x1A7B, 0x1A7C, 0x1B6B, 0x1B6D, 0x1B6E, 0x1B6F, 0x1B70, 0x1B71, 0x1B72, 0x1B73, 0x1CD0, 0x1CD1,
        0x1CD2, 0x1CDA, 0x1CDB, 0x1CE0, 0x1DC0, 0x1DC1, 0x1DC3, 0x1DC4, 0x1DC5, 0x1DC6, 0x1DC7, 0x1DC8, 0x1DC9, 0x1DCB, 0x1DCC, 0x1DD1,
        0x1DD2, 0x1DD3, 0x1DD4, 0x1DD5, 0x1DD6, 0x1DD7, 0x1DD8, 0x1DD9, 0x1DDA, 0x1DDB, 0x1DDC, 0x1DDD, 0x1DDE, 0x1DDF, 0x1DE0, 0x1DE1,
        0x1DE2, 0x1DE3, 0x1DE4, 0x1DE5, 0x1DE6, 0x1DFE, 0x20D0, 0x20D1, 0x20D4, 0x20D5, 0x20D6, 0x20D7, 0x20DB, 0x20DC, 0x20E1, 0x20E7,
        0x20E9, 0x20F0, 0x2CEF, 0x2CF0, 0x2CF1, 0x2DE0, 0x2DE1, 0x2DE2, 0x2DE3, 0x2DE4, 0x2DE5, 0x2DE6, 0x2DE7, 0x2DE8, 0x2DE9, 0x2DEA,
        0x2DEB, 0x2DEC, 0x2DED, 0x2DEE, 0x2DEF, 0x2DF0, 0x2DF1, 0x2DF2, 0x2DF3, 0x2DF4, 0x2DF5, 0x2DF6, 0x2DF7, 0x2DF8, 0x2DF9, 0x2DFA,
        0x2DFB, 0x2DFC, 0x2DFD, 0x2DFE, 0x2DFF, 0xA66F, 0xA67C, 0xA67D, 0xA6F0, 0xA6F1, 0xA8E0, 0xA8E1, 0xA8E2, 0xA8E3, 0xA8E4, 0xA8E5,
    ]

    private struct Cell {
        let id: UInt32
        let row: Int
        let column: Int
        let end: String.Index
    }

    private nonisolated static func coordinate(_ scalar: Unicode.Scalar) -> Int? {
        var lo = 0, hi = diacritics.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if diacritics[mid] < scalar.value { lo = mid + 1 } else { hi = mid }
        }
        return lo < diacritics.count && diacritics[lo] == scalar.value ? lo : nil
    }

    private nonisolated static func cell(in s: String.UnicodeScalarView, at start: String.Index) -> Cell? {
        var i = s.index(after: start)
        guard i < s.endIndex, let row = coordinate(s[i]) else { return nil }
        s.formIndex(after: &i)
        guard i < s.endIndex, let column = coordinate(s[i]) else { return nil }
        s.formIndex(after: &i)
        guard i < s.endIndex, s[i].value == diacritics[0x5A] else { return nil }
        s.formIndex(after: &i)
        var id: UInt32 = 0
        for _ in 0..<8 {
            guard i < s.endIndex, (0xE0100...0xE010F).contains(s[i].value) else { return nil }
            id = (id << 4) | (s[i].value - 0xE0100)
            s.formIndex(after: &i)
        }
        guard (0x5A00_0001...0x5A00_8000).contains(id),
              i == s.endIndex || !s[i].properties.isGraphemeExtend else { return nil }
        return Cell(id: id, row: row, column: column, end: i)
    }

    /// A VT export can contain OSC 8 link targets and other control strings. Neither their
    /// contents nor their terminators are printable cells. Never insert source into them.
    private nonisolated static func afterControl(in s: String.UnicodeScalarView, at start: String.Index) -> String.Index {
        var kind = s[start].value, i = s.index(after: start)
        if kind == 0x1B {
            guard i < s.endIndex else { return i }
            kind = s[i].value
            s.formIndex(after: &i)
            if (0x40...0x5F).contains(kind) { kind += 0x40 }  // ESC Fe → C1
            else {
                while (0x20...0x2F).contains(kind), i < s.endIndex {
                    kind = s[i].value
                    s.formIndex(after: &i)
                }
                return i
            }
        }
        switch kind {
        case 0x9B: // CSI, through its final byte
            while i < s.endIndex {
                let c = s[i].value
                s.formIndex(after: &i)
                if (0x40...0x7E).contains(c) { break }
            }
        case 0x90, 0x98, 0x9D, 0x9E, 0x9F: // DCS, SOS, OSC, PM, APC
            while i < s.endIndex {
                let c = s[i].value
                s.formIndex(after: &i)
                if c == 0x9C || (kind == 0x9D && c == 7) { break }
                if c == 0x1B, i < s.endIndex, s[i] == "\\" { return s.index(after: i) }
            }
        default: break
        }
        return i
    }

    // Drop the single physical line break and its indentation inside one placement. Keep
    // all Ghostty style transitions, and leave gaps containing any actual prose/UI untouched.
    private nonisolated static func appendGap(_ gap: String.UnicodeScalarView.SubSequence, continuing: Bool, to result: inout String) {
        guard !gap.isEmpty else { return }
        guard continuing, gap.contains("\n") else {
            result.unicodeScalars.append(contentsOf: gap)
            return
        }
        var i = gap.startIndex, sawBreak = false, styles = ""
        while i < gap.endIndex {
            let start = i, c = gap[i]
            gap.formIndex(after: &i)
            switch c {
            case " ", "\t": continue
            case "\r" where i < gap.endIndex && gap[i] == "\n": continue
            case "\n" where !sawBreak: sawBreak = true; continue
            case "\u{1B}" where i < gap.endIndex && gap[i] == "[":
                gap.formIndex(after: &i)
                while i < gap.endIndex, (0x30...0x3B).contains(gap[i].value) { gap.formIndex(after: &i) }
                if i < gap.endIndex, gap[i] == "m" {
                    gap.formIndex(after: &i)
                    styles.unicodeScalars.append(contentsOf: gap[start..<i])
                    continue
                }
            default: break
            }
            result.unicodeScalars.append(contentsOf: gap)
            return
        }
        result += styles
    }

    nonisolated static func source(tex: String, display: Bool) -> String {
        let delimiter = display ? "$$" : "$"
        var result = delimiter, previousCR = false
        for s in tex.unicodeScalars {
            // Source can end up in a replayed VT stream. Keep text layout, not terminal
            // commands or lone carriage returns that move back over preceding prose.
            switch s.value {
            case 13: result.append("\n")
            case 10 where previousCR: break
            case 9, 10: result.unicodeScalars.append(s)
            case 0...31, 127...159: result.append("\u{FFFD}")
            default: result.unicodeScalars.append(s)
            }
            previousCR = s.value == 13
        }
        result += delimiter
        return result
    }

    nonisolated static func replacingAnchors(
        in text: String,
        lookup: (UInt32) -> (tex: String, display: Bool, columns: Int)?
    ) -> String {
        let s = text.unicodeScalars
        guard s.contains(placeholder) else { return text }
        var cursor = s.startIndex, copyFrom = cursor
        var previous: Cell?
        var formula: (tex: String, display: Bool, columns: Int)?
        var result = ""
        while cursor < s.endIndex {
            let c = s[cursor]
            if c.value == 0x1B || (0x80...0x9F).contains(c.value) {
                cursor = afterControl(in: s, at: cursor)
                continue
            }
            guard c == placeholder, let next = cell(in: s, at: cursor) else {
                s.formIndex(after: &cursor)
                continue
            }
            if previous?.id != next.id { formula = lookup(next.id) }
            guard let formula, next.column < formula.columns, formula.display || next.row == 0 else {
                previous = nil
                cursor = next.end
                continue
            }
            // Starting midway through any row still emits the complete source. A repeated
            // placement of the very same image restarts its coordinates, not its image ID.
            let continuing = previous.map {
                $0.id == next.id && (($0.row == next.row && $0.column + 1 == next.column) || $0.row + 1 == next.row)
            } ?? false
            appendGap(s[copyFrom..<cursor], continuing: continuing, to: &result)
            if !continuing { result += source(tex: formula.tex, display: formula.display) }
            previous = next
            cursor = next.end
            copyFrom = cursor
        }
        guard copyFrom != s.startIndex else { return text }
        result.unicodeScalars.append(contentsOf: s[copyFrom...])
        return result
    }
}
