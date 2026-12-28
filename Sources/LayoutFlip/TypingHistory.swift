/// The word being typed and the few before it, so that deleting back into them and retyping keeps track of whole words.
struct TypingHistory {
    struct Key: Equatable {
        let stroke: KeyStroke
        /// Nil when typed with Option or Caps Lock, whose characters `KeyboardLayout.output` doesn't cover.
        let layoutID: String?
        /// What the key put on screen. Empty for letters the layout can't type, e.g. Shift+T on the Hebrew layout.
        var text: String
    }

    struct Word: Equatable {
        var keys: [Key] = []

        var text: String { keys.map(\.text).joined() }
        var strokes: [KeyStroke] { keys.map(\.stroke) }

        /// Whether the whole word was typed on the layout.
        func isTyped(on layout: KeyboardLayout) -> Bool {
            !keys.isEmpty && keys.allSatisfy { $0.layoutID == layout.id }
        }
    }

    private static let maximumWords = 10

    private(set) var current = Word()
    /// Earlier words, each followed by one space.
    private(set) var previous: [Word] = []

    mutating func type(_ key: Key) {
        current.keys.append(key)
    }

    mutating func space() {
        previous.append(current)
        if previous.count > Self.maximumWords { previous.removeFirst() }
        current = Word()
    }

    /// `wholeCharacter`: whether the app deletes a letter together with its marks ("שׁ"), or the last mark by itself.
    mutating func backspace(wholeCharacter: Bool) {
        // There is nothing on screen to delete for these.
        while current.keys.last?.text.isEmpty == true { current.keys.removeLast() }
        guard var key = current.keys.popLast() else {
            // Deletes the space, so the caret is at the end of the word before it, or in text not typed here.
            current = previous.popLast() ?? Word()
            return
        }
        guard !wholeCharacter else { return }
        key.text.unicodeScalars.removeLast()
        if !key.text.isEmpty { current.keys.append(key) }
    }

    mutating func reset() {
        self = TypingHistory()
    }

    /// Replaces the words before the last space with as many others, e.g. the same ones on another layout.
    mutating func replaceLastWords(with words: [Word]) {
        previous.replaceSubrange((previous.count - words.count)..., with: words)
    }
}
