/// The word being typed and the few before it, so that deleting back into them and retyping keeps track of whole words.
struct TypingHistory {
    struct Key: Equatable {
        let stroke: KeyStroke
        /// Nil when typed with Option or Caps Lock, whose characters `KeyboardLayout.output` doesn't cover.
        let layoutID: String?
    }

    struct Word: Equatable {
        var keys: [Key] = []
        /// False when text not seen being typed may precede `keys` in the same word.
        var startIsKnown = true
    }

    private static let maximumWords = 10

    private(set) var current = Word()
    /// Earlier words, each followed by one space.
    private(set) var previous: [Word] = []

    mutating func type(_ key: Key) {
        current.keys.append(key)
    }

    /// Ends the current word and returns it.
    mutating func space() -> Word {
        let word = current
        previous.append(word)
        if previous.count > Self.maximumWords { previous.removeFirst() }
        current = Word()
        return word
    }

    mutating func backspace() {
        if !current.keys.isEmpty {
            current.keys.removeLast()
        } else if current.startIsKnown, let word = previous.popLast() {
            // Deleted the space, so the caret is at the end of the word before it.
            current = word
        } else {
            reset(startIsKnown: false)
        }
    }

    mutating func reset(startIsKnown: Bool = true) {
        current = Word(startIsKnown: startIsKnown)
        previous = []
    }

    /// Records that the last `count` words before the caret are now typed on another layout.
    mutating func convertLastWords(_ count: Int, to layoutID: String) {
        for index in previous.indices.suffix(count) {
            previous[index].keys = previous[index].keys.map { Key(stroke: $0.stroke, layoutID: layoutID) }
        }
    }
}
