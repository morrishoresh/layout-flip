import AppKit
import Carbon
import os

/// Watches typing and, on Space, converts words typed on the wrong layout. Typed keys are kept in memory only, for the
/// last few words, and are never logged.
@MainActor
final class AutoFlip {
    private struct Flip {
        let typed: [TypingHistory.Word]
        let converted: [TypingHistory.Word]
        let source: KeyboardLayout
        let target: KeyboardLayout

        init(_ words: [TypingHistory.Word], from source: KeyboardLayout, to target: KeyboardLayout) {
            typed = words
            converted = words.map { word in
                .init(keys: word.strokes.map { .init(stroke: $0, layoutID: target.id, text: target.output[$0] ?? "") })
            }
            self.source = source
            self.target = target
        }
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
    private var rejectedWords: Set<[KeyStroke]> = []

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

    /// Restores the words flipped last if nothing was typed or clicked since. Returns the layout they were typed on.
    func undoLastFlip() -> KeyboardLayout? {
        guard let flip = lastFlip else { return nil }
        lastFlip = nil
        if let word = flip.typed.last { rejectedWords.insert(word.strokes) }
        replace(flip.converted, with: flip.typed, on: flip.source)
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
            if lastFlip == nil { history.reset() }
            return
        }
        eventCount += 1
        lastFlip = nil

        if !flags.isDisjoint(with: [.maskCommand, .maskControl]) { return history.reset() }
        if keyCode == UInt16(kVK_Delete) {
            // Option-Delete removes a word in some apps and a character in others.
            if flags.contains(.maskAlternate) { history.reset() } else { history.backspace(wholeCharacter: isTerminal) }
            return
        }
        let stroke = KeyStroke(keyCode: keyCode, shift: flags.contains(.maskShift))
        let layoutID = KeyboardLayout.currentID()
        // Return, Tab, arrows, Escape, ... type nothing on any layout. An input method composes text itself.
        guard let layout = layouts.first(where: { $0.id == layoutID }),
              layouts.contains(where: { $0.output[stroke] != nil }) else { return history.reset() }
        let text = layout.output[stroke] ?? ""
        if text == " " {
            history.space()
            wordEnded(on: layout)
            return
        }
        let isPlain = flags.isDisjoint(with: [.maskAlternate, .maskAlphaShift])
        history.type(.init(stroke: stroke, layoutID: isPlain ? layout.id : nil, text: isPlain ? text : "?"))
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

    /// Whether text goes to a terminal. Terminals don't autocorrect, and delete a letter together with its marks.
    private var isTerminal: Bool {
        AppDelegate.terminalBundleIDs.contains(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "")
    }

    private func wordEnded(on layout: KeyboardLayout) {
        guard let last = history.previous.last, !last.keys.isEmpty else { return }
        guard last.keys.allSatisfy({ $0.layoutID != nil }) else {
            log.info("Skipped: typed with Option or Caps Lock")
            return
        }
        guard last.isTyped(on: layout) else {
            log.info("Skipped: layout changed within the word")
            return
        }
        func flip(_ words: [TypingHistory.Word]) -> Flip? {
            WrongLayoutDetector.detect(words, typedOn: layout, among: layouts, except: rejectedWords).map {
                Flip(words.suffix($0.wordCount), from: layout, to: $0.target)
            }
        }
        guard let whole = flip(history.previous) else { return }
        // From here on the word would be flipped. Reasons for not doing so are logged without the word.
        guard let bundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, Self.isAllowed(in: bundleID) else {
            log.info("Skipped: off in this app")
            return
        }
        guard !rejectedWords.contains(last.strokes) else {
            log.info("Skipped: flip of this word was undone before")
            return
        }
        // If an earlier word isn't in the text as typed, the last one may be reason enough to flip by itself.
        let flips = [whole, flip([last])].compactMap { $0 }
        // The caret a terminal reports needn't be where a full-screen program draws it.
        let checksCaret = !isTerminal
        let count = eventCount
        Task {
            // Let the app insert the space first; some take longer. Skip if the user is already typing on, since the
            // backspaces would delete the wrong characters.
            for _ in 0..<5 {
                try? await Task.sleep(for: .milliseconds(30))
                let flip = flips.first { !checksCaret || Self.isBeforeCaret($0.typed.screenText) }
                // Let the event tap deliver keys pressed during a slow check.
                if checksCaret { try? await Task.sleep(for: .milliseconds(1)) }
                guard eventCount == count else {
                    log.info("Skipped: typing continued")
                    return
                }
                guard let flip else { continue }
                replace(flip.typed, with: flip.converted, on: flip.target)
                lastFlip = flip
                onFlip(flip.source, flip.target)
                return
            }
            log.info("Skipped: different text before the caret in \(bundleID, privacy: .public)")
        }
    }

    /// Replaces the words before the caret with others, typed on `layout`.
    private func replace(_ words: [TypingHistory.Word], with others: [TypingHistory.Word], on layout: KeyboardLayout) {
        // First, so that it takes effect before the next key.
        layout.select()
        let text = words.screenText
        // Text fields delete the marks of a Hebrew letter one by one.
        Keyboard.replace(last: isTerminal ? text.count : text.unicodeScalars.count, with: others.screenText)
        history.replaceLastWords(with: others)
    }

    /// False when the focused element shows, via Accessibility, that the text before the caret isn't `text` starting at
    /// a word (e.g. the app autocorrected it). True when it is or the app doesn't expose its text.
    private static func isBeforeCaret(_ text: String) -> Bool {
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
        return caret.length == 0 && matches(before, text)
    }

    /// Whether `before` is `text`, optionally after a space, allowing for what apps change while typing: automatic
    /// capitals, smart quotes, and a no-break space at the end of a line in web editors.
    static func matches(_ before: String, _ text: String) -> Bool {
        func plain(_ text: String) -> String {
            let replacements: [Character: Character] = ["\u{A0}": " ", "‘": "'", "’": "'", "“": "\"", "”": "\""]
            return String(text.map { replacements[$0] ?? $0 }).lowercased()
        }
        let before = plain(before)
        let text = plain(text)
        return before.hasSuffix(text) && before.dropLast(text.count).allSatisfy(\.isWhitespace)
    }
}

private extension [TypingHistory.Word] {
    /// The words as they are on screen, each followed by a space.
    var screenText: String { map { $0.text + " " }.joined() }
}
