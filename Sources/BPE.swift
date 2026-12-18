import Foundation

/// HF ByteLevel BPE tokenizer (count-only), loaded from tokenizer.json.
///
/// Exact for the Qwen3 tokenizer.json files: NFC normalizer, Split(Regex, Isolated),
/// ByteLevel(add_prefix_space: false, use_regex: false), BPE model.
/// Validated against the HF `tokenizers` reference on a 75-sample corpus (real journal
/// texts + edge cases) for all 3 local tokenizers — 100% exact.
///
/// BPE note: merge elements can be MULTI-CHAR tokens formed by earlier merges, so the
/// rank table is built topologically in merge order with a string->id map (single chars
/// are byte values 0..255). Do not key merges by their first characters only.
/// See BUILD-PROMPT.md section 3.3.
final class BPE {
    /// Byte-alphabet character -> byte value (the token id of a single-character token).
    static let charCode: [Character: UInt32] = {
        var m: [Character: UInt32] = [:]
        for (i, s) in ByteTable.table.enumerated() {
            if let c = s.first { m[c] = UInt32(i) }
        }
        return m
    }()

    let regex: Regex<Substring>
    let addPrefixSpace: Bool
    private let useNFC: Bool
    /// (tokenIdA << 32) | tokenIdB -> (merge priority << 32) | id of the merged token.
    /// One table rather than one per value: a table's size is mostly its key and
    /// bucket overhead, and a piece needs both values for every pair it looks up.
    private let merges: [UInt64: UInt64]

    init?(_ path: String) {
        guard
            let data = FileManager.default.contents(atPath: path),
            let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let model = root["model"] as? [String: Any]
        else { return nil }

        var nfc = false
        if let n = root["normalizer"] as? [String: Any] {
            switch n["type"] as? String {
            case "NFC": nfc = true
            case nil: nfc = false
            default: return nil   // unsupported normalizer -> do not claim exactness
            }
        }

        var addPrefix = false
        var pattern: String?
        if let pt = root["pre_tokenizer"] as? [String: Any] {
            let items: [[String: Any]]
            if (pt["type"] as? String) == "Sequence" {
                items = (pt["pretokenizers"] as? [[String: Any]]) ?? [pt]
            } else {
                items = [pt]
            }
            for item in items {
                switch item["type"] as? String {
                case "Split":
                    if let p = item["pattern"] as? [String: Any], let re = p["Regex"] as? String {
                        pattern = re
                    }
                case "ByteLevel":
                    addPrefix = (item["add_prefix_space"] as? Bool) ?? false
                default:
                    return nil   // unknown pre-tokenizer step
                }
            }
        }
        guard let pat = pattern else { return nil }
        do { self.regex = try Regex<Substring>(pat) } catch { return nil }
        self.addPrefixSpace = addPrefix
        self.useNFC = nfc

        // Collect merge pairs (both array and legacy string formats).
        var pairs: [(String, String)] = []
        if let merges = model["merges"] as? [[String]] {
            pairs.reserveCapacity(merges.count)
            for pair in merges where pair.count == 2 {
                pairs.append((pair[0], pair[1]))
            }
        } else if let merges = model["merges"] as? [String] {
            pairs.reserveCapacity(merges.count)
            for s in merges {
                let p = s.split(separator: " ")   // byte alphabet never contains U+0020
                if p.count == 2 { pairs.append((String(p[0]), String(p[1]))) }
            }
        } else {
            return nil
        }

        // Topological build: merges only reference tokens formed by EARLIER merges.
        var str2id: [String: UInt32] = [:]
        str2id.reserveCapacity(pairs.count + 256)
        for (i, s) in ByteTable.table.enumerated() {
            str2id[s] = UInt32(i)
        }
        var table: [UInt64: UInt64] = [:]
        table.reserveCapacity(pairs.count)
        var nextId: UInt32 = 256
        for (i, (aStr, bStr)) in pairs.enumerated() {
            guard let a = str2id[aStr], let b = str2id[bStr] else { continue }
            let key = (UInt64(a) << 32) | UInt64(b)
            let merged = aStr + bStr
            var mid = str2id[merged]
            if mid == nil {
                mid = nextId
                nextId &+= 1
                str2id[merged] = mid
            }
            // A repeated pair keeps its last priority and merge, as before.
            table[key] = (UInt64(i) << 32) | UInt64(mid!)
        }
        self.merges = table
    }

    /// Token count for `raw` with add_special_tokens == false.
    func count(_ raw: String) -> Int {
        let t0 = useNFC ? raw.precomposedStringWithCanonicalMapping : raw
        var t = t0
        if addPrefixSpace, let f = t.unicodeScalars.first, !CharacterSet.whitespaces.contains(f) {
            t = " " + t
        }
        var total = 0
        for range in t.ranges(of: regex) {
            total += countPiece(String(t[range]))
        }
        return total
    }

    private func countPiece(_ piece: String) -> Int {
        var toks: [UInt32] = []
        toks.reserveCapacity(piece.utf8.count)
        for b in piece.utf8 { toks.append(UInt32(b)) }
        guard toks.count > 1 else { return toks.count }
        while true {
            // (a) lowest-rank pair present in the piece
            var best = Int.max
            var found = false
            let n = toks.count
            for i in 0..<(n - 1) {
                let k = (UInt64(toks[i]) << 32) | UInt64(toks[i + 1])
                if let m = merges[k], Int(m >> 32) < best {
                    best = Int(m >> 32)
                    found = true
                }
            }
            if !found { break }
            // (b) merge ALL occurrences of that pair in one pass (required for exact match)
            var out: [UInt32] = []
            out.reserveCapacity((n + 1) / 2)
            var i = 0
            while i < n {
                if i + 1 < n {
                    let k = (UInt64(toks[i]) << 32) | UInt64(toks[i + 1])
                    if let m = merges[k], Int(m >> 32) == best {
                        out.append(UInt32(truncatingIfNeeded: m))
                        i += 2
                        continue
                    }
                }
                out.append(toks[i])
                i += 1
            }
            toks = out
        }
        return toks.count
    }
}
