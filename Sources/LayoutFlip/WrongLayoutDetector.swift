import AppKit
import Carbon

/// Decides whether the last words were typed on the wrong layout, using the macOS spelling dictionaries and link detector.
///
/// The limits below were measured. A mistyped 4-letter English word is a Hebrew word on the other layout 8% of the time,
/// a 5-letter one 0.3%; a mistyped 4-letter Hebrew word is an English one 1% of the time. macOS has a correction for 93%
/// of mistyped English words, but for only 20% of Hebrew words typed on an English layout.
@MainActor
enum WrongLayoutDetector {
    typealias Word = TypingHistory.Word

    struct Result {
        let target: KeyboardLayout
        /// How many of the last words to convert.
        let wordCount: Int
    }

    /// Letters needed in words that only make sense converted: in a single word, or in several converted together or in
    /// a sentence that already has words typed on the other layout.
    private static let minimumLetters = (oneWord: 4, inContext: 3)
    /// Words up to this length may be typos that happen to make sense converted.
    private static let maximumTypoLetters = 4
    /// Written without most vowels, so many short letter combinations are words.
    private static let denseLanguages: Set<String> = ["he", "ar"]

    /// Real words of one or two letters. The dictionaries accept about half of all letter pairs.
    private static let shortWords = [
        "en": """
            a i am an as at be by do ex go he hi id if in is it me my no of oh ok on or pm so to up us we \
            ai cd cp db ip ls mv os pr qa rm ui
            """,
        "he": """
            אב אד אה או אז אח אט אי אך אל אם אף אץ אש את בא בה בו בז בי בך בל בם בן בר בת גב גג גז גל גם גן גס גע גר גת \
            דג דו די דל דם דן דע דף דק דת הא הד הו הי הם הן הס הר וו וי זה זו זז זך זן זע זר חג חד חי חל חם חן חס חף חץ חק \
            חש טו טח טל טס טף יד ים ין יש כד כה כו כי כך כל כן כס כף כת לא לב לה לו לח לי לך לן לץ מד מה מו מח מט מי מן מס \
            מץ מק מר מת נא נד נו נח נט נס נע נץ נר סב סד סט סך סל סם סס סע סף סר עב עד עז עט על עם עף עץ ער עש עת פג פה פו \
            פז פח פי פן פס פק פת צא צב צג צד צו צח צי צל צם צף צץ צר קו קח קט קל קם קן קץ קר קש רב רד רז רך רם רע רף רץ רק \
            רש שב שד שה שו שח שט שי של שם שן שק שר שש שת תא תג תה תו תל תם תן תף תר תת
            """,
    ].mapValues { Set($0.split(separator: " ").map(String.init)) }

    /// How a word typed on one layout fits another.
    private enum Fit {
        /// Looks the same on both, e.g. a number.
        case same
        case stays(isCorrect: Bool)
        /// A word on both, e.g. "to" and "אם".
        case either
        /// Only makes sense converted; `letters` says how strongly.
        case converts(letters: Int, isURL: Bool = false)
    }

    /// What to convert once the last of `words` is typed; nil unless exactly one other layout fits.
    static func detect(
        _ words: [Word], typedOn source: KeyboardLayout, among layouts: [KeyboardLayout], except rejected: Set<[KeyStroke]> = []
    ) -> Result? {
        guard let last = words.last else { return nil }
        var results: [String: Result] = [:]
        for target in layouts where target.id != source.id {
            guard let converted = text(of: last.strokes, on: target), results[converted] == nil,
                  let count = wrongWordCount(in: words, from: source, to: target, except: rejected) else { continue }
            results[converted] = Result(target: target, wordCount: count)
        }
        return results.count == 1 ? results.values.first : nil
    }

    /// Counts back from the last word while the words make sense converted. Those that make sense on both layouts are
    /// decided by the words around them: they count if they follow a word that only makes sense converted or start the
    /// sentence, but not if they follow a word that stays as typed.
    private static func wrongWordCount(
        in words: [Word], from source: KeyboardLayout, to target: KeyboardLayout, except rejected: Set<[KeyStroke]>
    ) -> Int? {
        guard let sourceLanguage = dictionary(for: source), let targetLanguage = dictionary(for: target) else { return nil }
        // Back to the earliest word that only makes sense converted, and to the earliest one that makes sense converted.
        var certain = 0
        var possible = 0
        var evidence: [(letters: Int, typed: String)] = []
        var startsSentence = true
        var followsCorrectWord = false
        var precedesURL = false
        scan: for (index, word) in words.reversed().enumerated() {
            guard word.isTyped(on: source), !rejected.contains(word.strokes) else { break }
            switch fit(of: word, from: sourceLanguage, to: target, targetLanguage) {
            case .same:
                if index == 0 { return nil }
            case .stays(let isCorrect):
                if index == 0 { return nil }
                startsSentence = word.text.last.map { ".!?".contains($0) } ?? false
                followsCorrectWord = isCorrect && !startsSentence
                break scan
            case .either:
                // A sentence in any language can contain a URL, so it says nothing about the words before it.
                if !precedesURL { possible = index + 1 }
            case .converts(let letters, let isURL):
                possible = index + 1
                certain = possible
                evidence.append((letters, word.text))
                precedesURL = isURL
            }
        }
        let isMixed = words.contains { $0.isTyped(on: target) }
        // In the middle of a sentence in one language, a single typo is likelier than a forgotten layout switch.
        if followsCorrectWord, !isMixed, denseLanguages.contains(targetLanguage), evidence.count == 1,
           evidence[0].letters <= maximumTypoLetters, hasCorrection(evidence[0].typed, in: sourceLanguage) { return nil }
        let count = startsSentence ? possible : certain
        let needed = count > 1 || isMixed ? minimumLetters.inContext : minimumLetters.oneWord
        return count > 0 && evidence.reduce(0) { $0 + $1.letters } >= needed ? count : nil
    }

    private static func fit(
        of word: Word, from sourceLanguage: String, to target: KeyboardLayout, _ targetLanguage: String
    ) -> Fit {
        let typed = word.text
        guard let converted = text(of: word.strokes, on: target) else {
            return .stays(isCorrect: isWord(typed, in: sourceLanguage))
        }
        if converted == typed { return .same }
        // Checked before capitals, which a URL can have anywhere. Without "www." it may be an ordinary word converted:
        // "yflt.cm" is "надеюсь" on the Russian layout.
        if isURL(converted), !isURL(typed), converted.hasPrefix("www.") || !isPlausible(typed, in: sourceLanguage) {
            return .converts(letters: maximumTypoLetters + 1, isURL: true)
        }
        if hasLostCapital(word, on: target) {
            // Certain, even for names and acronyms the dictionary doesn't know. For those the capital has to come first:
            // after a quote, Shift may just have been held too long.
            let isRetyped = isFirstLetterRetyped(in: word)
            guard isWord(converted, in: targetLanguage) && !isAbbreviation(converted)
                    || converted.first?.isUppercase == true && !isRetyped else { return .stays(isCorrect: false) }
            // Unless the word is correct apart from a slip of Shift, which adds a mark to some letters and types nothing
            // for the others.
            let unmarked = String(typed.unicodeScalars.filter { $0.properties.generalCategory != .nonspacingMark })
            let isSlip = (isRetyped || !word.keys[0].text.isEmpty) && isWord(unmarked, in: sourceLanguage)
            return isSlip ? .either : .converts(letters: maximumTypoLetters + 1)
        }
        let isCorrect = isWord(typed, in: sourceLanguage)
        guard isWord(converted, in: targetLanguage) else {
            // Not a known word on either layout, e.g. a name, but impossible as typed.
            let isLikelyWrong = !isCorrect && isImpossible(typed) && plainWord(in: converted) != nil && !isImpossible(converted)
            return isLikelyWrong ? .converts(letters: 2) : .stays(isCorrect: isCorrect)
        }
        if isCorrect { return isAbbreviation(converted) ? .stays(isCorrect: true) : .either }
        let parts = converted.split(separator: "-").map { $0.filter(\.isLetter).count }
        return .converts(letters: parts.max() ?? 0)
    }

    // MARK: Words

    static func text(of strokes: [KeyStroke], on layout: KeyboardLayout) -> String? {
        let characters = strokes.compactMap { layout.output[$0] }
        return characters.count == strokes.count ? characters.joined() : nil
    }

    /// Whether the word has a capital letter that the layout it was typed on has no letter for. On the Hebrew layout
    /// Shift with a letter types nothing, a letter with a mark ("שׁ") or punctuation.
    private static func hasLostCapital(_ word: Word, on target: KeyboardLayout) -> Bool {
        word.keys.contains { key in
            key.stroke.shift && target.output[key.stroke]?.first?.isUppercase == true
                && (key.text.unicodeScalars.count != 1 || key.text.first?.isLetter != true)
        }
    }

    /// Whether the first letter typed nothing with Shift and was then typed again without it.
    private static func isFirstLetterRetyped(in word: Word) -> Bool {
        guard let first = word.keys.first, first.text.isEmpty else { return false }
        return word.keys.first { !$0.text.isEmpty }?.stroke == KeyStroke(keyCode: first.stroke.keyCode, shift: false)
    }

    private static let openingMarks: Set<Character> = ["\"", "“", "„", "״", "(", ")", "[", "]", "{", "}"]
    private static let closingMarks = openingMarks.union(["”", ".", ",", ":", ";", "!", "?", "…"])
    /// Apostrophes, hyphen, geresh and gershayim.
    private static let innerMarks: Set<Character> = ["'", "’", "-", "\"", "׳", "״"]
    /// Characters that only end a word: punctuation and the Hebrew final letters.
    private static let finalCharacters: Set<Character> = [".", ",", ":", ";", "!", "?", "ך", "ם", "ן", "ף", "ץ"]

    /// The text without the punctuation natural around a word; nil when it isn't a plain word.
    private static func plainWord(in text: String) -> String? {
        var word = text.drop(while: openingMarks.contains)
        while let last = word.last, closingMarks.contains(last) { word.removeLast() }
        guard word.first?.isLetter == true, word.allSatisfy({ $0.isLetter || innerMarks.contains($0) }) else { return nil }
        return String(word)
    }

    /// Whether the text can't be a word, known or not.
    private static func isImpossible(_ text: String) -> Bool {
        zip(text, text.dropFirst()).contains { finalCharacters.contains($0) && $1.isLetter }
    }

    /// Whether the text may be meant as typed: a possible word, or correct words without a space between them ("ναι.δε").
    private static func isPlausible(_ text: String, in language: String) -> Bool {
        if plainWord(in: text) != nil, !isImpossible(text) { return true }
        return text.split { !$0.isLetter }.allSatisfy { isWord(String($0), in: language) }
    }

    private static let linkDetector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    /// Whether macOS would make the text a link: a URL, also without "https://", or an email address.
    private static func isURL(_ text: String) -> Bool {
        guard let link = linkDetector?.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)),
              let range = Range(link.range, in: text) else { return false }
        return text[..<range.lowerBound].allSatisfy(openingMarks.contains)
            && text[range.upperBound...].allSatisfy(closingMarks.contains)
    }

    /// A Latin word without a vowel, e.g. "tbh". macOS knows many of these.
    private static func isAbbreviation(_ text: String) -> Bool {
        text.allSatisfy(\.isASCII) && !text.lowercased().contains(where: "aeiouy".contains)
    }

    // MARK: Dictionaries

    /// The dictionary of the layout's main language: the general one ("en") or else a regional one ("pt_BR").
    private static func dictionary(for layout: KeyboardLayout) -> String? {
        func base(_ language: String) -> Substring { language.prefix { !"-_".contains($0) } }
        let languages: [String]? = layout.source.property(kTISPropertyInputSourceLanguages)
        guard let language = languages?.first.map(base) else { return nil }
        return NSSpellChecker.shared.availableLanguages.filter { base($0) == language }.min { $0.count < $1.count }
    }

    private static func isWord(_ text: String, in language: String) -> Bool {
        guard var word = plainWord(in: text) else { return false }
        // The spell checker accepts any all-caps word as an acronym.
        if word == word.uppercased() { word = word.lowercased() }
        if word.count <= 2, let words = shortWords[language] { return words.contains(word.lowercased()) }
        // It also splits words at a geresh or gershayim, so "שמד׳קר" passes. The dictionary itself has the ASCII marks.
        let dictionaryForm = word.replacingOccurrences(of: "׳", with: "'").replacingOccurrences(of: "״", with: "\"")
        return isSpelledCorrectly(dictionaryForm, in: language) || hasLoanwordGeresh(word) && isSpelledCorrectly(word, in: language)
    }

    /// Whether every geresh in the word follows a letter that takes one in loanwords, as in "ג׳ירפה". The dictionary
    /// lacks many of those.
    private static func hasLoanwordGeresh(_ word: String) -> Bool {
        word.contains("׳") && zip(word, word.dropFirst()).allSatisfy { $1 != "׳" || "גזצ".contains($0) }
    }

    private static func isSpelledCorrectly(_ text: String, in language: String) -> Bool {
        NSSpellChecker.shared.checkSpelling(
            of: text, startingAt: 0, language: language, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil
        ).location == NSNotFound
    }

    /// Whether macOS would autocorrect the text.
    private static func hasCorrection(_ text: String, in language: String) -> Bool {
        NSSpellChecker.shared.correction(
            forWordRange: NSRange(location: 0, length: text.utf16.count), in: text, language: language, inSpellDocumentWithTag: 0
        ) != nil
    }
}
