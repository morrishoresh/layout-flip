import AppKit
import Carbon
import os

/// Decides whether a word was typed on the wrong layout, using the macOS spelling dictionaries.
@MainActor
enum WrongLayoutDetector {
    /// Letters needed in words that are correct only when converted, to convert a single word or several together.
    private static let minimumLetters = (oneWord: 4, severalWords: 3)

    struct Result {
        let target: KeyboardLayout
        /// How many of the last words to convert.
        let wordCount: Int
    }

    /// What to convert once the last of `words` is typed; nil unless exactly one other layout fits. The last word has
    /// to be correctly spelled when converted, and the converted words need `minimumLetters` letters in words that
    /// are misspelled as typed.
    static func detect(_ words: [[KeyStroke]], typedOn source: KeyboardLayout, among layouts: [KeyboardLayout]) -> Result? {
        guard let last = words.last, let typed = text(of: last, on: source) else { return nil }
        var results: [(text: String, result: Result)] = []
        for target in layouts where target.id != source.id {
            guard let converted = text(of: last, on: target), converted != typed,
                  !results.contains(where: { $0.text == converted }),
                  let wordCount = wrongWordCount(in: words, from: source, to: target) else { continue }
            results.append((converted, Result(target: target, wordCount: wordCount)))
        }
        return results.count == 1 ? results[0].result : nil
    }

    /// Counts back from the last word while the words are correctly spelled when converted. Those also correct as
    /// typed are decided by the words around them: they count if they follow a word that is correct only when
    /// converted or start the sentence, but not if they follow a word that isn't converted.
    private static func wrongWordCount(in words: [[KeyStroke]], from source: KeyboardLayout, to target: KeyboardLayout) -> Int? {
        guard let sourceLanguages = dictionaries(for: source), let targetLanguages = dictionaries(for: target) else { return nil }
        // Back to the earliest word that is correct only when converted, and to the earliest one correct when converted.
        var certain = 0
        var possible = 0
        var evidence = 0
        var startsSentence = true
        for (index, strokes) in words.reversed().enumerated() {
            guard let typed = text(of: strokes, on: source), let converted = text(of: strokes, on: target) else {
                startsSentence = false
                break
            }
            // The same on both layouts, e.g. a number.
            if typed == converted { continue }
            guard let word = word(in: converted), isSpelledCorrectly(word, in: targetLanguages) else {
                startsSentence = typed.last.map { ".!?".contains($0) } ?? false
                break
            }
            possible = index + 1
            if !isSpelledCorrectly(typed, in: sourceLanguages) {
                certain = possible
                evidence += word.filter(\.isLetter).count
            }
        }
        let count = startsSentence ? possible : certain
        return evidence >= (count > 1 ? minimumLetters.severalWords : minimumLetters.oneWord) ? count : nil
    }

    static func text(of strokes: [KeyStroke], on layout: KeyboardLayout) -> String? {
        let characters = strokes.compactMap { layout.output[$0] }
        return characters.count == strokes.count ? characters.joined() : nil
    }

    /// Marks that may appear inside a word: apostrophes, geresh and gershayim.
    private static let innerMarks: Set<Character> = ["'", "\u{2019}", "\"", "\u{5F3}", "\u{5F4}"]

    /// The text without surrounding punctuation; nil when it isn't a plain word.
    private static func word(in text: String) -> String? {
        let word = text.trimmingCharacters(in: .punctuationCharacters)
        guard !word.isEmpty, word.allSatisfy({ $0.isLetter || innerMarks.contains($0) }) else { return nil }
        // The spell checker accepts any all-caps word as an acronym.
        return word == word.uppercased() ? word.lowercased() : word
    }

    /// Every installed variant (en, en_GB, ...) of the layout's main language; nil when there is no dictionary.
    private static func dictionaries(for layout: KeyboardLayout) -> [String]? {
        let languages: [String]? = layout.source.property(kTISPropertyInputSourceLanguages)
        guard let base = languages?.first?.split(whereSeparator: { "-_".contains($0) }).first else { return nil }
        let matching = NSSpellChecker.shared.availableLanguages.filter {
            $0.split(whereSeparator: { "-_".contains($0) }).first == base
        }
        return matching.isEmpty ? nil : matching
    }

    private static func isSpelledCorrectly(_ text: String, in languages: [String]) -> Bool {
        languages.contains { language in
            NSSpellChecker.shared.checkSpelling(
                of: text, startingAt: 0, language: language, wrap: false, inSpellDocumentWithTag: 0, wordCount: nil
            ).location == NSNotFound
        }
    }
}

/// Watches typing and, on Space, converts a word typed on the wrong layout. Typed keys are kept in memory only,
/// for the last few words, and are never logged.
@MainActor
final class AutoFlip {
    private struct Flip {
        /// The word that caused the flip.
        let word: String
        /// Everything that was converted, including earlier words.
        let typed: String
        let converted: String
        let wordCount: Int
        let source: KeyboardLayout
    }

    private static let enabledKey = "autoFlip"
    private static let appOverridesKey = "autoFlipApps"

    static var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    private static let codeEditorBundleIDs: Set<String> = [
        "com.apple.dt.Xcode", "com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "dev.zed.Zed",
        "com.sublimetext.4", "com.google.android.studio", "com.panic.Nova", "org.vim.MacVim",
    ]

    /// Off by default in terminals and code editors; `setAllowed` overrides that per app.
    static func isAllowed(in bundleID: String) -> Bool {
        let overrides = UserDefaults.standard.dictionary(forKey: appOverridesKey) as? [String: Bool]
        if let allowed = overrides?[bundleID] { return allowed }
        return !AppDelegate.terminalBundleIDs.contains(bundleID) && !codeEditorBundleIDs.contains(bundleID)
            && !bundleID.hasPrefix("com.jetbrains.")
    }

    static func setAllowed(_ allowed: Bool, in bundleID: String) {
        var overrides = UserDefaults.standard.dictionary(forKey: appOverridesKey) as? [String: Bool] ?? [:]
        overrides[bundleID] = allowed
        UserDefaults.standard.set(overrides, forKey: appOverridesKey)
    }

    private let log = Logger(subsystem: "com.morrishoresh.LayoutFlip", category: "autoflip")
    private let onFlip: (_ source: KeyboardLayout, _ target: KeyboardLayout) -> Void
    private var tap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var layouts: [KeyboardLayout] = []

    private var history = TypingHistory()
    /// Counts key presses and clicks, to notice any that arrive while a flip is pending.
    private var eventCount = 0
    private var lastFlip: Flip?
    /// Words whose flip was undone; not flipped again until the app restarts.
    private var rejectedWords: Set<String> = []

    var isRunning: Bool { tap != nil }

    init(onFlip: @escaping (_ source: KeyboardLayout, _ target: KeyboardLayout) -> Void) {
        self.onFlip = onFlip
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.userActed() }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name(kTISNotifyEnabledKeyboardInputSourcesChanged as String), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.layouts = KeyboardLayout.enabled() }
        }
    }

    /// Starts or stops watching to match `isEnabled`. False when macOS refused the event tap (missing permission).
    @discardableResult
    func update() -> Bool {
        guard Self.isEnabled else {
            stop()
            return true
        }
        guard tap == nil else { return true }
        let types: [CGEventType] = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << CGEventMask($1.rawValue)) }
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .tailAppendEventTap, options: .listenOnly, eventsOfInterest: mask,
            callback: { _, type, event, userInfo in
                let autoFlip = Unmanaged<AutoFlip>.fromOpaque(userInfo!).takeUnretainedValue()
                MainActor.assumeIsolated { autoFlip.handle(type, event) }
                return Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else { return false }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        self.tap = tap
        runLoopSource = source
        layouts = KeyboardLayout.enabled()
        userActed()
        return true
    }

    private func stop() {
        if let runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes) }
        if let tap { CFMachPortInvalidate(tap) }
        tap = nil
        runLoopSource = nil
        userActed()
    }

    /// Restores the word flipped last if nothing was typed or clicked since. Returns the layout it was typed on.
    func undoLastFlip() -> KeyboardLayout? {
        guard let flip = lastFlip else { return nil }
        lastFlip = nil
        rejectedWords.insert(flip.word)
        Keyboard.replace(last: flip.converted.count, with: flip.typed)
        history.convertLastWords(flip.wordCount, to: flip.source.id)
        flip.source.select()
        return flip.source
    }

    // MARK: Events

    private func handle(_ type: CGEventType, _ event: CGEvent) {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            userActed()
            return
        }
        guard event.getIntegerValueField(.eventSourceUserData) != Keyboard.eventTag else { return }
        guard type == .keyDown else { return userActed() }

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let flags = event.flags
        if isShortcut(keyCode, flags) {
            // Unless it undoes a flip, the shortcut converts text that `history` can't follow.
            if lastFlip == nil {
                history.reset(startIsKnown: history.current.keys.isEmpty && history.current.startIsKnown)
            }
            return
        }
        eventCount += 1
        lastFlip = nil

        if !flags.isDisjoint(with: [.maskCommand, .maskControl]) { return history.reset() }
        if keyCode == UInt16(kVK_Delete) {
            // Option-Delete removes a word in some apps and a character in others.
            if flags.contains(.maskAlternate) { history.reset(startIsKnown: false) } else { history.backspace() }
            return
        }
        let stroke = KeyStroke(keyCode: keyCode, shift: flags.contains(.maskShift))
        let layoutID = KeyboardLayout.currentID()
        guard let layout = layouts.first(where: { $0.id == layoutID }) else {
            // An input method, which composes text itself.
            return history.reset(startIsKnown: false)
        }
        // Return, Tab, arrows, Escape, ...
        guard let character = layout.output[stroke] else { return history.reset() }
        if character == " " {
            wordEnded(history.space(), on: layout)
            return
        }
        let isPlain = flags.isDisjoint(with: [.maskAlternate, .maskAlphaShift])
        history.type(.init(stroke: stroke, layoutID: isPlain ? layout.id : nil))
    }

    private func isShortcut(_ keyCode: UInt16, _ flags: CGEventFlags) -> Bool {
        var modifiers = 0
        if flags.contains(.maskCommand) { modifiers |= cmdKey }
        if flags.contains(.maskAlternate) { modifiers |= optionKey }
        if flags.contains(.maskControl) { modifiers |= controlKey }
        if flags.contains(.maskShift) { modifiers |= shiftKey }
        return Shortcut(keyCode: UInt32(keyCode), modifiers: UInt32(modifiers)) == Shortcut.saved
    }

    private func userActed() {
        eventCount += 1
        lastFlip = nil
        history.reset()
    }

    // MARK: Flipping

    private func wordEnded(_ word: TypingHistory.Word, on layout: KeyboardLayout) {
        guard !word.keys.isEmpty else { return }
        guard word.startIsKnown else {
            log.info("Skipped: start of the word not seen")
            return
        }
        guard word.keys.allSatisfy({ $0.layoutID != nil }) else {
            log.info("Skipped: typed with Option or Caps Lock")
            return
        }
        guard word.keys.allSatisfy({ $0.layoutID == layout.id }) else {
            log.info("Skipped: layout changed within the word")
            return
        }
        let strokes = word.keys.map(\.stroke)
        guard let typed = WrongLayoutDetector.text(of: strokes, on: layout) else { return }
        // Words typed before this one on the same layout, nearest last, back to one whose flip was undone.
        let candidates = Array(history.previous.dropLast().reversed().prefix { word in
            word.startIsKnown && !word.keys.isEmpty && word.keys.allSatisfy { $0.layoutID == layout.id }
                && !rejectedWords.contains(WrongLayoutDetector.text(of: word.keys.map(\.stroke), on: layout) ?? "")
        }.reversed()).map { $0.keys.map(\.stroke) }
        guard let result = WrongLayoutDetector.detect(candidates + [strokes], typedOn: layout, among: layouts) else { return }
        let words = (candidates + [strokes]).suffix(result.wordCount)
        // The last word by itself, if it alone is reason enough to flip.
        let lastWord = WrongLayoutDetector.detect([strokes], typedOn: layout, among: layouts) == nil ? nil : [strokes]
        // From here on the word would be flipped. Reasons for not doing so are logged without the word.
        guard let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, Self.isAllowed(in: bundleID) else {
            log.info("Skipped: off in this app")
            return
        }
        guard !rejectedWords.contains(typed) else {
            log.info("Skipped: flip of this word was undone before")
            return
        }
        // Terminals don't autocorrect, and the caret they report needn't be where a full-screen program draws it.
        let checksCaret = !AppDelegate.terminalBundleIDs.contains(bundleID)
        func flip(_ words: [[KeyStroke]]) -> Flip {
            func line(on layout: KeyboardLayout) -> String {
                words.map { (WrongLayoutDetector.text(of: $0, on: layout) ?? "") + " " }.joined()
            }
            return Flip(
                word: typed, typed: line(on: layout), converted: line(on: result.target), wordCount: words.count,
                source: layout
            )
        }
        let count = eventCount
        Task {
            // Let the app insert the space (and autocorrect the word) first. Skip if the user is already typing on,
            // since the backspaces would delete the wrong characters.
            try? await Task.sleep(for: .milliseconds(30))
            guard eventCount == count else {
                log.info("Skipped: typing continued")
                return
            }
            // If an earlier word isn't in the text as typed, try only the last one.
            let options = [Array(words), lastWord].compactMap { $0 }.map(flip)
            guard let flip = options.first(where: { !checksCaret || Self.textBeforeCaretMatches($0.typed) }) else {
                log.info("Skipped: different text before the caret in \(bundleID, privacy: .public)")
                return
            }
            Keyboard.replace(last: flip.typed.count, with: flip.converted)
            history.convertLastWords(flip.wordCount, to: result.target.id)
            result.target.select()
            lastFlip = flip
            onFlip(layout, result.target)
        }
    }

    /// False when the focused element shows, via Accessibility, that the text before the caret isn't `text` as a
    /// whole word (e.g. the app autocorrected it). True when it matches or the app doesn't expose its text.
    private static func textBeforeCaretMatches(_ text: String) -> Bool {
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.1)
        guard let focused: AXUIElement = system.attribute(kAXFocusedUIElementAttribute) else { return true }
        AXUIElementSetMessagingTimeout(focused, 0.1)
        guard let selection: AXValue = focused.attribute(kAXSelectedTextRangeAttribute) else { return true }
        var caret = CFRange()
        guard AXValueGetValue(selection, .cfRange, &caret) else { return true }
        // One more character than `text`, to see what precedes the word.
        let length = min(caret.location, text.utf16.count + 1)
        var range = CFRange(location: caret.location - length, length: length)
        var result: CFTypeRef?
        guard length > 0, let rangeValue = AXValueCreate(.cfRange, &range),
              AXUIElementCopyParameterizedAttributeValue(
                  focused, kAXStringForRangeParameterizedAttribute as CFString, rangeValue, &result
              ) == .success,
              let before = result as? String, !before.isEmpty else { return true }
        // Web editors insert a no-break space at the end of a line.
        let normalized = before.replacingOccurrences(of: "\u{A0}", with: " ")
        guard caret.length == 0, normalized.hasSuffix(text) else { return false }
        return normalized.dropLast(text.count).allSatisfy(\.isWhitespace)
    }
}
