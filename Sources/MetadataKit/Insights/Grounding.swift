import Foundation

/// A sentence of a reading, with the facts it rests on.
public struct Claim: Identifiable, Hashable, Sendable {
    public enum Kind: String, Sendable {
        /// The cited fields say it directly.
        case fact
        /// A conclusion drawn from the cited fields.
        case inference
    }

    /// A sentence as the model wrote it, before it is checked.
    public struct Draft: Sendable {
        public var text: String
        public var kind: Kind
        public var sources: [String]
    }

    public let text: String
    public let kind: Kind
    public let sources: [Fact]
    public var id: String { text }
}

/// Keeps a sentence only when what is easiest to make up, names and numbers, appears in the facts it cites.
/// Everything the model writes passes through here before it is shown.
public enum Grounding {
    /// What to do with a sentence that only repeats cited values: in an answer it is shown as those fields,
    /// in a reading it adds nothing and is left out.
    public enum BareValues: Sendable { case showAsFields, drop }

    /// Why a sentence was left out, for the log.
    public enum Rejection: Equatable, Sendable {
        case noSources
        case unknownSource
        case empty
        case bareValue
        /// Names or numbers that the cited facts do not contain.
        case unsupported([String])
        /// Cites names or a recorded change but keeps none of them as written.
        case rewordedNames
    }

    public static func check(_ draft: Claim.Draft, against sheet: FactSheet, language: String, bareValues: BareValues = .showAsFields) -> Claim? {
        if case .success(let claim) = evaluate(draft, against: sheet, language: language, bareValues: bareValues) { return claim }
        return nil
    }

    public static func evaluate(
        _ draft: Claim.Draft, against sheet: FactSheet, language: String, bareValues: BareValues = .showAsFields
    ) -> Result<Claim, RejectionError> {
        let sources = draft.sources.map { sheet.fact($0) }
        guard !sources.isEmpty else { return .failure(.init(.noSources)) }
        guard sources.allSatisfy({ $0 != nil }) else { return .failure(.init(.unknownSource)) }
        let facts = sources.compactMap { $0 }
        let text = cleaned(draft.text)
        guard !text.isEmpty else { return .failure(.init(.empty)) }
        // A bare value is shown as the field it comes from, which needs no checking. A recorded change repeated
        // as written is not one: it is the change itself.
        if isBareValue(text, of: facts.filter { !Evidence.statementGroups.contains($0.field.id.group) }) {
            guard bareValues == .showAsFields else { return .failure(.init(.bareValue)) }
            let separator = ["zh", "ja", "ko"].contains(String(language.prefix(2))) ? "：" : ": "
            return .success(Claim(text: facts.map { "\($0.name)\(separator)\($0.value)" }.joined(separator: "\n"), kind: .fact, sources: facts))
        }
        let evidence = ([sheet.fileName] + facts.flatMap { [$0.name, $0.value, $0.field.label] }).joined(separator: "\n")
        let missing = unsupported(in: text, evidence: evidence, language: language)
        guard missing.isEmpty else { return .failure(.init(.unsupported(missing))) }
        guard keepsNames(of: facts, in: text) else { return .failure(.init(.rewordedNames)) }
        return .success(Claim(text: text, kind: draft.kind, sources: facts))
    }

    public struct RejectionError: Error, Equatable {
        public let reason: Rejection
        init(_ reason: Rejection) { self.reason = reason }
    }

    /// Kinds of fields whose values are names: they must be copied, never translated or expanded.
    private static let nameKinds: Set<Finding.Kind> = [.people, .location, .device, .software]

    /// A sentence citing names, or a recorded change, must contain at least one of them as written: "Kingston",
    /// not a translation, and not "Ontario" for "Ont"; "Draft invoice", not a translation of it. Models often cite a
    /// field more than they use, so not every one is required.
    static func keepsNames(of facts: [Fact], in text: String) -> Bool {
        let lowered = text.lowercased()
        let names = facts.filter { fact in
            (fact.field.id.group == Evidence.changeGroup || Findings.kind(of: fact.field.id).map(nameKinds.contains) == true)
                && !latinWords(quoted(fact.value)).isEmpty
        }
        // A nearby camera name or date is not evidence for a rewritten person's name.
        for fact in names where Findings.kind(of: fact.field.id) == .people {
            let original = fact.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard lowered.contains(original.lowercased()) else { return false }
        }
        // Numbers quoted exactly count too: "1,000 → 10,000" keeps what matters in "Total: 1,000 USD".
        let said = Set(numbers(in: text))
        return names.isEmpty || names.contains { fact in
            let source = quoted(fact.value)
            return latinWords(source).contains { lowered.contains($0.lowercased()) }
                || numbers(in: source).contains { $0 >= 10 && said.contains($0) }
        }
    }

    /// The quoted texts of a recorded change ("“Draft invoice” changed to “Final invoice”"), or the whole value.
    private static func quoted(_ value: String) -> String {
        let ns = value as NSString
        guard let quotes = try? NSRegularExpression(pattern: "“([^”]*)”") else { return value }
        let inner = quotes.matches(in: value, range: NSRange(location: 0, length: ns.length)).map { ns.substring(with: $0.range(at: 1)) }
        return inner.isEmpty ? value : inner.joined(separator: " ")
    }

    /// A "sentence" that only repeats a cited value ("Adobe Photoshop 7.0", "1").
    static func isBareValue(_ text: String, of facts: [Fact]) -> Bool {
        var rest = text
        for fact in facts { rest = rest.replacingOccurrences(of: fact.value, with: "", options: .caseInsensitive) }
        return rest.filter(\.isLetter).count < 4
    }

    private static func latinWords(_ text: String) -> [String] {
        text.split(whereSeparator: { !$0.isLetter }).map(String.init).filter { $0.count >= 2 && $0.allSatisfy { $0.isASCII || $0.isLetter && !$0.isCJK } }
    }

    /// The text without repeated citations or leftovers of the response format.
    static func cleaned(_ text: String) -> String {
        var result = withoutFactIDs(text)
        // Leftovers start at the first closing brace or bracket that follows the sentence.
        // Square brackets come from the fact lines' "[Group:Tag]" and never belong in a sentence.
        result = result.replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "")
        if let junk = result.range(of: "[\"\\}\\]`][\\s\"{}\\[\\],`:]*$", options: .regularExpression) { result.removeSubrange(junk) }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Numbers and name-like words in the text that the evidence does not contain.
    static func unsupported(in text: String, evidence: String, language: String) -> [String] {
        let known = Set(numbers(in: evidence))
        let lowered = evidence.lowercased()
        let missingNumbers = numbers(in: text).filter { !known.contains($0) }.map(String.init)
        let missingWords = names(in: text, language: language).filter { !lowered.contains($0.lowercased()) }
        return missingNumbers + missingWords
    }

    /// "(F3)", "F3, F4" and the like: the model sometimes repeats its citations in the sentence.
    static func withoutFactIDs(_ text: String) -> String {
        let pattern = "\\s*[(（\\[]?\\bF\\d+(?:\\s*[,，、]\\s*F\\d+)*[)）\\]]?"
        return text.replacingOccurrences(of: pattern, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// Every number, so "2004:02:26" and "2004年2月26日" agree, and "10,000" and "10000" too.
    static func numbers(in text: String) -> [Int] {
        let ns = text as NSString
        guard let thousands else { return [] }
        return thousands.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { m in
            Int(ns.substring(with: m.range).replacingOccurrences(of: ",", with: "").prefix(12))
        }
    }

    /// A number with thousands separators, or any run of digits.
    private static let thousands = try? NSRegularExpression(pattern: "\\d{1,3}(?:,\\d{3})+(?!\\d)|\\d+")

    /// Words in Latin script that name something. In Chinese, Japanese and Korean every such word does; in
    /// English, French and Spanish a capital inside a sentence marks one; German capitalises every noun, so
    /// there only words with digits, inner capitals or all capitals count, as they do everywhere.
    static func names(in text: String, language: String) -> [String] {
        let code = String(language.prefix(2)).lowercased()
        let everyWord = ["zh", "ja", "ko"].contains(code)
        let capitalsCount = ["en", "fr", "es"].contains(code)
        guard let regex = try? NSRegularExpression(pattern: "\\p{Latin}[\\p{Latin}\\p{N}'’-]*") else { return [] }
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            // A closing ’ or ' is a quotation mark, not part of the word.
            let word = ns.substring(with: match.range).trimmingCharacters(in: CharacterSet(charactersIn: "'’-"))
            guard word.count >= 2, !calendarWords.contains(word.lowercased()) else { return nil }
            if everyWord || isDistinctive(word) { return word }
            if capitalsCount, word.first?.isUppercase == true, !startsSentence(ns, at: match.range.location) { return word }
            return nil
        }
    }

    private static func isDistinctive(_ word: String) -> Bool {
        word.contains(where: \.isNumber)
            || word.dropFirst().contains(where: \.isUppercase)
            || (word.count >= 2 && word.allSatisfy { $0.isUppercase || !$0.isLetter })
    }

    private static func startsSentence(_ text: NSString, at location: Int) -> Bool {
        var i = location - 1
        while i >= 0 {
            let c = Character(UnicodeScalar(text.character(at: i)) ?? " ")
            if c == " " || c == "\"" || c == "“" || c == "«" || c == "„" || c == "(" { i -= 1; continue }
            return ".!?:;\n".contains(c)
        }
        return true
    }

    /// Month and day names, which a model writes for dates stored as numbers.
    private static let calendarWords: Set<String> = Set("""
        january february march april may june july august september october november december
        monday tuesday wednesday thursday friday saturday sunday am pm utc gmt
        janvier février mars avril mai juin juillet août septembre octobre novembre décembre
        enero febrero marzo abril mayo junio julio agosto septiembre octubre noviembre diciembre
        januar februar märz april mai juni juli august september oktober november dezember
        """.split(whereSeparator: \.isWhitespace).map(String.init))
}
