import Foundation

/// One display line of a unified diff, classified for coloring. For paired
/// deletion/addition lines, `emphasizedRanges` marks the changed words within the
/// line (GitHub-style intraline highlighting); empty when nothing is emphasized.
public struct DiffLine: Equatable {
    /// `Hashable` so a renderer can key its per-kind resources (GTK text tags,
    /// a colour table) off the kind directly instead of re-switching per line.
    public enum Kind: Hashable {
        case fileHeader   // diff --git, index, ---/+++ paths
        case hunk         // @@ … @@
        case addition
        case deletion
        case context
        case meta         // new file mode, Binary files …, \ No newline
    }

    public let kind: Kind
    public let text: String
    public var emphasizedRanges: [Range<String.Index>] = []
}

public enum DiffParser {

    /// Classifies unified-diff output into display lines. Very large diffs are
    /// capped to keep the UI responsive; a synthetic note line marks the cutoff.
    ///
    /// **Input contract: git's own diff output**, from `diff`, `diff --no-index`
    /// or `show` — the last always with `--format=` (`commitFileDiff`), so no
    /// commit message reaches here. That matters: a message body arrives while
    /// `inHunk` is false, where a bullet starting `-` would colour as a deletion
    /// and a quoted `@@` line would open a phantom hunk. Any new `show` caller
    /// must empty the format too. Every one of those emits a `diff --git` (and `index`) line
    /// between files, which is what closes a hunk here. A *separator-less*
    /// multi-file patch — a hand-pasted `diff -u`, an LLM-generated patch —
    /// would leave the second file's `--- `/`+++ ` headers inside the first
    /// file's still-open hunk, coloured as a deletion/addition pair.
    ///
    /// That is out of contract rather than unnoticed. Closing it means trusting
    /// the `@@ -a,b +c,d @@` line counts to find the boundary, and a header that
    /// a truncated or hand-edited patch got wrong then silently swallows or
    /// spills real lines — a worse failure than a miscoloured header, and one
    /// this parser cannot detect. The no-`@@` fallback in `classifyOutsideHunk`
    /// is likewise a degradation path for partial git output, not support for
    /// arbitrary patches; do not read it as widening this contract.
    public static func parse(_ diff: String, maxLines: Int = 4000) -> [DiffLine] {
        var lines: [DiffLine] = []
        lines.reserveCapacity(min(diff.count / 40, maxLines + 1))
        var count = 0
        // Where we are matters, because a diff's line prefixes are ambiguous
        // out of context. Inside a hunk the leading character belongs to the
        // diff, not to the content, so a deleted "--- " (every YAML document
        // separator, every SQL/Lua/Haskell comment) arrives as "----" and an
        // added "++i;" arrives as "+++i;". Classifying those by prefix alone
        // painted them as file headers — grey, in the pane whose only job is
        // showing what changed. File headers only ever appear *outside* a hunk.
        var inHunk = false
        // How many marker columns the current hunk's body lines carry. A normal
        // diff has one; a combined diff (`git diff` on a conflicted path, a
        // merge under `show -m`) opens with `@@@` and carries one column *per
        // parent*. Derived from the `@` run rather than assumed, so a three-way
        // `@@@@` works too.
        var markerColumns = 1
        // Split on Git's LF scalar. On Linux a character-based split can
        // keep CRLF together and concatenate consecutive changed lines.
        var rawLines = diff.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false)
            .map { String($0) }
        // Git's output always ends in a newline, so the split leaves a phantom
        // empty final component. Drop exactly that one — an empty line *inside*
        // the body is a context line whose trailing space some tool stripped,
        // and the in-hunk branch below still keeps it.
        if rawLines.last?.isEmpty == true { rawLines.removeLast() }
        for rawLine in rawLines {
            if count >= maxLines {
                lines.append(DiffLine(kind: .meta, text: "… diff truncated after \(maxLines) lines …"))
                break
            }
            count += 1
            let kind: DiffLine.Kind
            // Shape, not just prefix. Every git hunk header is an `@` run
            // followed by " -" — `@@ -1,3 +1,3 @@`, combined `@@@ -1,3 -1,3
            // +1,7 @@@` (one extra `@` per parent, so an octopus merge's `@@@@`
            // is a real header too), and the `--function-context` form that
            // trails a signature after the closing run.
            //
            // Requiring the " -" only matters off the happy path, which is
            // precisely where it is worth having: `parse` is public and
            // `classifyOutsideHunk` exists for partial output, so a bare `@@`
            // prefix match would let a stray `@@@@` open a hunk three columns
            // wide, after which an ordinary context line `" a-b"` reads as a
            // deletion — one junk line poisoning every line after it.
            let atRun = rawLine.prefix(while: { $0 == "@" })
            if atRun.count >= 2, rawLine.dropFirst(atRun.count).hasPrefix(" -") {
                inHunk = true
                // "@@" → 1 column, "@@@" → 2, and so on: one per parent.
                markerColumns = max(1, atRun.count - 1)
                kind = .hunk
            } else if inHunk, rawLine.hasPrefix("\\") {
                kind = .meta                     // "\ No newline at end of file"
            } else if inHunk, !rawLine.isEmpty {
                // Every line git emits inside a hunk carries a marker in each
                // column. Anything else is the next file's header, so the hunk
                // has ended and the line falls through to the header rules.
                //
                // A combined diff's columns are read together: ` +OURS` is an
                // *addition* relative to the second parent even though its first
                // column is a space. Classifying on `rawLine.first` alone called
                // that a context line — i.e. told the user, mid-conflict, that
                // their own side's new line was unchanged.
                // Git writes one ASCII scalar per parent. A leading combining
                // mark in the content can share a Character with the last marker.
                let columns = rawLine.unicodeScalars.prefix(markerColumns)
                if columns.contains(where: { $0 == "+" }) {
                    kind = .addition
                } else if columns.contains(where: { $0 == "-" }) {
                    kind = .deletion
                } else if columns.allSatisfy({ $0 == " " }) {
                    kind = .context
                } else {
                    // In git's output the only thing that can appear here is the
                    // next file's section, which always opens with `diff --git`,
                    // `diff --cc` or `index`. A plain `diff -u` patch without
                    // those separators would need the `@@` line counts to find
                    // the boundary; every producer feeding this parser is git
                    // (`diff`, `diff --no-index`, `show`), so it does not.
                    inHunk = false
                    kind = Self.classifyOutsideHunk(rawLine)
                }
            } else if inHunk {
                // An empty line: a context line whose trailing space some tool
                // stripped. Still hunk content, so stay in the hunk.
                kind = .context
            } else {
                kind = Self.classifyOutsideHunk(rawLine)
            }
            lines.append(DiffLine(kind: kind, text: rawLine))
        }
        return emphasizeIntralineChanges(lines)
    }

    /// Classification for a line that is not inside a hunk, where a leading
    /// `---`/`+++` really is a file header rather than content.
    ///
    /// The `--- `/`+++ ` forms require the space git always writes after them
    /// (`--- a/path`, `--- /dev/null`, and `--- path` under `--no-prefix`). That
    /// costs nothing on real output and, in a hand-fed fragment with no `@@`
    /// line — where the hunk state cannot help — keeps a deleted `--x` comment
    /// from reading as a header. Only the unspaced form: a deleted `-- x`
    /// arrives as `--- x`, which is indistinguishable from a header there and
    /// still shows grey.
    private static func classifyOutsideHunk(_ rawLine: String) -> DiffLine.Kind {
        // `diff --cc` (and the older `diff --combined`) open a *combined* diff,
        // which is what `git diff` emits for a conflicted path. Without them the
        // boundary line renders as hunk content in the one state — mid-merge —
        // where the diff pane is doing the most work.
        if rawLine.hasPrefix("diff --git") || rawLine.hasPrefix("diff --cc")
            || rawLine.hasPrefix("diff --combined") || rawLine.hasPrefix("index ")
            || rawLine.hasPrefix("--- ") || rawLine.hasPrefix("+++ ")
            || rawLine.hasPrefix("old mode") || rawLine.hasPrefix("new mode")
            || rawLine.hasPrefix("similarity index") || rawLine.hasPrefix("dissimilarity index")
            || rawLine.hasPrefix("rename from") || rawLine.hasPrefix("rename to")
            || rawLine.hasPrefix("copy from") || rawLine.hasPrefix("copy to") {
            return .fileHeader
        }
        if rawLine.hasPrefix("new file mode") || rawLine.hasPrefix("deleted file mode")
            || rawLine.hasPrefix("Binary files") || rawLine.hasPrefix("GIT binary patch")
            // The payload headers `GIT binary patch` introduces. Without these
            // the section opener renders as diff content between two meta
            // lines; the base85 rows after them already fall to context.
            //
            // They fall there for a structural reason, not a lucky one, and
            // it is worth writing down because git's base85 alphabet does
            // contain `+`, `-` and `@`. Column 0 of a payload row is never
            // part of the payload: it is a length prefix, `A`–`Z` for 1–26
            // bytes and `a`–`z` for 27–52 (`emit_binary_diff_body` in git's
            // diff.c). Measured on a real `git diff --binary`, 19 rows
            // contained one of those three characters and none began with
            // one. So no payload row can open a phantom hunk or colour as a
            // change, however the alphabet reads.
            || rawLine.hasPrefix("literal ") || rawLine.hasPrefix("delta ")
            || rawLine.hasPrefix("\\") || rawLine.hasPrefix("Submodule") {
            return .meta
        }
        // A fragment handed to the parser without its `@@` line still colours
        // its changes, rather than falling silently to context.
        if rawLine.unicodeScalars.first == "+" { return .addition }
        if rawLine.unicodeScalars.first == "-" { return .deletion }
        return .context
    }

    // MARK: - Intraline (word-level) emphasis

    /// For each run of deletions directly followed by a run of additions (git's
    /// standard shape for a changed block), the k-th deletion is paired with the
    /// k-th addition and the changed words in each pair are emphasized. A
    /// trim-the-ends heuristic on whitespace-delimited tokens: identical leading
    /// and trailing words are left plain, the middle is emphasized. Imperfect for
    /// reordered text — like every diff UI short of a full diff algorithm — but
    /// right for the common edited-word case, and it never emphasizes the +/-
    /// prefix column.
    private static func emphasizeIntralineChanges(_ lines: [DiffLine]) -> [DiffLine] {
        var result = lines
        var index = 0
        var markerColumns = 1
        while index < result.count {
            if result[index].kind == .hunk {
                markerColumns = result[index].text.prefix(while: { $0 == "@" }).count - 1
            } else if result[index].kind == .fileHeader {
                markerColumns = 1
            }
            guard result[index].kind == .deletion else {
                index += 1
                continue
            }
            var deletions: [Int] = []
            while index < result.count, result[index].kind == .deletion {
                deletions.append(index)
                index += 1
            }
            // Git puts this annotation between the two runs when the old
            // file lacked a final newline. Keep its row, but skip it for pairing.
            if index < result.count, result[index].kind == .meta,
               result[index].text == "\\ No newline at end of file" {
                index += 1
            }
            var additions: [Int] = []
            while index < result.count, result[index].kind == .addition {
                additions.append(index)
                index += 1
            }
            guard !additions.isEmpty else { continue }
            for pair in 0..<min(deletions.count, additions.count) {
                let (oldRanges, newRanges) = changedWordRanges(
                    old: result[deletions[pair]].text,
                    new: result[additions[pair]].text,
                    markerColumns: markerColumns)
                result[deletions[pair]].emphasizedRanges = oldRanges
                result[additions[pair]].emphasizedRanges = newRanges
            }
        }
        return result
    }

    /// Ranges of the changed words in a paired -/+ line, or empty arrays when the
    /// lines' word content is identical. Skip every parent column, keeping
    /// the ranges on Character boundaries for both renderers.
    private static func changedWordRanges(old: String, new: String, markerColumns: Int)
        -> ([Range<String.Index>], [Range<String.Index>]) {
        let oldTokens = wordTokens(of: old.dropFirst(markerColumns))
        let newTokens = wordTokens(of: new.dropFirst(markerColumns))

        var start = 0
        while start < oldTokens.count, start < newTokens.count,
              oldTokens[start].text == newTokens[start].text {
            start += 1
        }
        var oldEnd = oldTokens.count
        var newEnd = newTokens.count
        while oldEnd > start, newEnd > start,
              oldTokens[oldEnd - 1].text == newTokens[newEnd - 1].text {
            oldEnd -= 1
            newEnd -= 1
        }
        guard oldEnd > start || newEnd > start else { return ([], []) }

        func span(of tokens: [(text: Substring, range: Range<String.Index>)],
                  from: Int, to: Int) -> [Range<String.Index>] {
            guard from < to else { return [] }
            // Shrink whitespace-only tokens off the span's edges: when one side
            // runs out of middle tokens first, the trim loop stops early and the
            // other side's span would otherwise swallow the separating space
            // ("brave " instead of "brave").
            var first = from
            var last = to
            while first < last, tokens[first].text.allSatisfy(\.isWhitespace) { first += 1 }
            while last > first, tokens[last - 1].text.allSatisfy(\.isWhitespace) { last -= 1 }
            guard first < last else { return [] }
            return [tokens[first].range.lowerBound..<tokens[last - 1].range.upperBound]
        }
        return (span(of: oldTokens, from: start, to: oldEnd),
                span(of: newTokens, from: start, to: newEnd))
    }

    /// Maximal runs of non-whitespace, and runs of whitespace, each as one token.
    /// Takes the content substring (the line minus its +/- prefix), whose indices
    /// map straight back onto the original line.
    private static func wordTokens(of line: Substring)
        -> [(text: Substring, range: Range<String.Index>)] {
        // The LF split leaves a CR on lines from a CRLF file. Exclude it
        // from suffix comparison without changing the displayed line or indices.
        let line = line.last == "\r" ? line.dropLast() : line
        var tokens: [(text: Substring, range: Range<String.Index>)] = []
        var index = line.startIndex
        while index < line.endIndex {
            let tokenIsWhitespace = line[index].isWhitespace
            var end = line.index(after: index)
            while end < line.endIndex, line[end].isWhitespace == tokenIsWhitespace {
                end = line.index(after: end)
            }
            tokens.append((line[index..<end], index..<end))
            index = end
        }
        return tokens
    }
}
