import Foundation

// Hold the inventory, questions and executor fixed. The rules arm stops at the first
// unresolved question. The hybrid arm sends just that question to the model.
extension FileDecisions.Question {
    func explicitAnswer(in request: String) -> String? {
        let text = request.lowercased()
        func has(_ pattern: String) -> Bool {
            text.range(of: pattern, options: .regularExpression) != nil
        }
        let preview = has(#"\b(preview|overwrite|overwritten|occupied|already exists?|is (?:it|the name|the destination) free)\b"#)
            || has(#"\b(if i|would|whether)\b.*\b(free|path|land|go|replace)\b"#)
        let direct = has(#"^(?:please |(?:can|could|would) you (?:please )?)?(?:move|copy|duplicate)\b"#)
        switch key {
        case "purpose":
            if preview { return "preview" }
            if has(#"\b(how to|how (?:can|could|do|would) i|do nothing|leave .* alone)\b"#) { return "advice" }
            if direct && !has(#"\b(if|unless|later|instead|except|or)\b"#) { return "perform" }
            if !has(#"\b(move|copy|duplicate|put|transfer|send|rename)\b"#),
               has(#"\b(paths?|list|which|how many|count|total|size)\b"#) { return "lookup" }
        case "result":
            if preview { return "preview" }
            if has(#"\b(relative paths?|file paths?)\b"#) { return "paths" }
            if has(#"\b(how many bytes|total size|combined .*size|sum of .*sizes)\b"#) { return "bytes" }
            if has(#"\b(how many|number of files|count the)\b"#) && !has(#"\bbytes?\b"#) { return "count" }
            if has(#"\b(which|list|paths?|find|where)\b"#) && !has(#"\btotal\b"#) { return "paths" }
        case "effect":
            let copy = has(#"\b(copy|duplicate)\b"#)
            let move = has(#"\bmove\b"#)
            if copy != move { return move ? "move" : "copy" }
        case "destination":
            let options = choices.filter {
                let folder = NSRegularExpression.escapedPattern(for: $0.lowercased())
                return has(#"\b(?:to|into) (?:the )?"# + folder + #"\b"#)
            }
            if options.count == 1 { return options.first }
        case "match":
            if has(#""text" in (?:the |their |its )?(?:file)?names?\b"#)
                || has(#"\b(?:file)?names? (?:that )?(?:include|contain)\w* "text""#) { return "names" }
            if has(#"\b(?:mention|contain)\w* (?:the (?:text|phrase) |both \S+ and )?"text""#)
                || has(#""text" (?:in|inside) (?:their |the )?(?:text|contents?)\b"#) { return "contents" }
        case "next":
            if has(#"\b(?:named|called|copy|move|duplicate|copy of)\s*___$"#) { return "filename" }
            if has(#"\b(?:mention|contain)\w* (?:both |the (?:phrase|text) )?___$"#) { return "contents" }
        case "rank":
            if has(#"\b(?:smallest|smaller|small|shortest|least|fewest|largest|larger|biggest|most|size|space|big|bigger)\b"#) { return nil }
            return "all"
        default: break
        }
        return nil
    }
}
