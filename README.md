# LayoutFlip

Menu-bar app that fixes text typed with the wrong keyboard layout (e.g. `akuo` -> `שלום`) by re-typing the same physical keys on another layout.

- Works with whatever keyboard layouts are enabled in System Settings › Keyboard › Input Sources; no layouts are hard-coded.
- The source layout is detected from the characters in the text. With two layouts the text is converted to the other one; with more, a menu at the mouse pointer shows the result for each layout.
- After converting, the active input source switches to the target layout.

## Build / install

```sh
./build.sh            # builds build/LayoutFlip.app
./build.sh --install  # also copies it to /Applications, registers the Services entry and installs the Claude Code mod
```

## Use

1. Open `/Applications/LayoutFlip.app` (keyboard icon in the menu bar) and grant Accessibility access when asked.
2. Either:
   - press the shortcut (default ⌃⌥⌘Space): converts the selection, or with nothing selected, the text before the caret on its line (all of it if typed in one layout, otherwise its trailing run typed in one layout), or
   - select text and right-click -> Services -> Convert Keyboard Layout (shown only when text is selected).
3. Settings… -> click the shortcut field and press a new combination. If it is already used by a macOS shortcut or by a menu item of a running app, a warning lists where; you can cancel or use it anyway.

The shortcut copies the selection, pastes the converted text and restores the clipboard. With nothing selected, it selects the text via Accessibility, or in apps that don't expose it (e.g. Firefox) with ⇧⌘← (⇧⌘→ in a right-to-left paragraph), then pastes the line with only its trailing run converted. The Services entry replaces the selection directly without touching the clipboard. If the Services entry is missing, enable it in System Settings › Keyboard › Keyboard Shortcuts › Services › Text.

**Flip automatically** (Settings…, off by default): on Space, the text just typed is converted if it is misspelled in the current layout's language and correctly spelled on exactly one other layout. The input source switches too.

- A single word needs at least 4 letters, or 3 if the sentence already has words typed on the other layout. Several words are converted together if those that are correct only when converted have at least 3 letters in total.
- Words that are correct on both layouts (`to` / `אם`) follow the words around them: they are converted after a converted word or at the start of a sentence, but not after a word that stays as typed.
- URLs and email addresses are converted too (`www.cnn.com` / `׳׳׳ץבממץבםצ`); without `www.`, only if what was typed can't be a word. Words before one that are correct on both layouts are converted only if they follow a converted word, since a sentence in any language can contain a URL.
- A capital letter the current layout has no letter for (Shift+T types nothing on the Hebrew layout) means the word was typed on the wrong one, even if it is a name. A slip of Shift doesn't count: the same letter typed again without it, or a word that is correct apart from the mark Shift added (`שׁלום`). Names without a capital are converted only together with other words, and only if they can't be words as typed (`ןםמ`).
- In the middle of a sentence, a word of up to 4 letters that macOS has a spelling correction for is taken as a typo, not as Hebrew or Arabic. Those are written without most vowels, so many typos happen to be words.
- At most the last 10 words are considered, back to the last click, Return, arrow key, ⌥⌫, ⌘ or ⌃ shortcut, or app switch. What is typed after one of these counts as a new word.
- The shortcut undoes the flip if pressed before typing or clicking anything else. That word is then left alone until LayoutFlip restarts.
- Off in terminals and code editors unless enabled for the app with "Flip Automatically in ..." in the menu.
- Words ended with Return or Tab are not checked. A flip is skipped when typing continues before it, within about 30 ms, or up to 150 ms in apps that are slow to show the text.
- It needs a macOS spelling dictionary for each layout's language. The keys of the last few words are kept in memory only and never logged.

In a terminal the shortcut types U+E000, which converts the text before the cursor in:

- zsh: source `layout-flip.zsh` from `~/.zshrc` (see the header of `shell/layout-flip.zsh`).
- Claude Code: the mod in `claude-code/`. When `claude` is on the `PATH`, `./build.sh --install` copies it to `~/Library/Application Support/LayoutFlip/claude-code` and adds that folder to `CLAUDE_CODE_PLUGIN_DIRS` in `~/.claude/settings.json`. It runs from outside the app because Claude Code writes into the plugin folders it loads, which would break the app's signature.

Accessibility access is needed for sending ⌘C/⌘V and for checking app menus for shortcut conflicts. Built with `--cert IDENTITY` or `--bundle-id`, the permission carries over to new builds; signed ad hoc (the default), remove and re-add it under System Settings › Privacy & Security › Accessibility after each rebuild.

Command-line check of the layout maps:

```sh
build/LayoutFlip.app/Contents/MacOS/LayoutFlip --list
build/LayoutFlip.app/Contents/MacOS/LayoutFlip --convert "akuo"
build/LayoutFlip.app/Contents/MacOS/LayoutFlip --detect akuo hello   # what "Flip automatically" would do
```

Logs: `log stream --predicate 'subsystem == "com.morrishoresh.LayoutFlip"'`
