import Foundation

enum DiffKind { case same, removed, added }

struct DiffPiece {
    let text: String
    let kind: DiffKind
}

/// Word-level diff between what you typed and the corrected text.
enum WordDiff {
    static func tokens(_ s: String) -> [String] {
        var out: [String] = []
        var cur = ""
        var curIsWord: Bool? = nil
        for ch in s {
            let isWord = ch.isLetter || ch.isNumber || ch == "'" || ch == "’" || ch == "-"
            if ch.isWhitespace {
                if !cur.isEmpty { out.append(cur); cur = "" }
                out.append(String(ch)); curIsWord = nil
                continue
            }
            if let c = curIsWord, c == isWord, isWord {
                cur.append(ch)
            } else {
                if !cur.isEmpty { out.append(cur) }
                cur = String(ch); curIsWord = isWord
            }
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    static func diff(_ a: String, _ b: String) -> [DiffPiece] {
        let x = tokens(a), y = tokens(b)
        let n = x.count, m = y.count
        if n * m > 400_000 { return [DiffPiece(text: b, kind: .same)] }
        var lcs = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                lcs[i][j] = x[i] == y[j] ? lcs[i + 1][j + 1] + 1 : max(lcs[i + 1][j], lcs[i][j + 1])
            }
        }
        var pieces: [DiffPiece] = []
        func push(_ t: String, _ k: DiffKind) {
            if let last = pieces.last, last.kind == k {
                pieces[pieces.count - 1] = DiffPiece(text: last.text + t, kind: k)
            } else { pieces.append(DiffPiece(text: t, kind: k)) }
        }
        var i = 0, j = 0
        while i < n || j < m {
            if i < n, j < m, x[i] == y[j] { push(x[i], .same); i += 1; j += 1 }
            else if j < m, i == n || lcs[i][j + 1] >= lcs[i + 1][j] { push(y[j], .added); j += 1 }
            else { push(x[i], .removed); i += 1 }
        }
        // Group so removed text comes before added text in each changed run.
        var grouped: [DiffPiece] = []
        var rem = "", add = ""
        func flush() {
            var tail = ""
            while !rem.isEmpty, !add.isEmpty, rem.last == " ", add.last == " " {
                rem.removeLast(); add.removeLast(); tail += " "
            }
            if !rem.isEmpty { grouped.append(DiffPiece(text: rem, kind: .removed)) }
            if !add.isEmpty { grouped.append(DiffPiece(text: add, kind: .added)) }
            if !tail.isEmpty { grouped.append(DiffPiece(text: tail, kind: .same)) }
            rem = ""; add = ""
        }
        for p in pieces {
            switch p.kind {
            case .same:
                // a lone space between two changes stays inside the change
                if p.text.allSatisfy({ $0 == " " }), !(rem.isEmpty && add.isEmpty) {
                    rem += p.text; add += p.text
                } else { flush(); grouped.append(p) }
            case .removed: rem += p.text
            case .added: add += p.text
            }
        }
        flush()
        return grouped
    }
}
