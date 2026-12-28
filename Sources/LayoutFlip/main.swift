import AppKit

// Command-line mode:
//   LayoutFlip --list                 enabled layouts
//   LayoutFlip --convert "akuo"       conversion to every other layout
//   LayoutFlip --flip-line "ls -שךך"  shell line with its trailing wrong-layout run converted (used by the zsh widget);
//                                     printed without a newline, and the active input source switches to the target
//   LayoutFlip --detect TEXT...       for each text, what "Flip automatically" would do at the end of its last word
let arguments = Array(CommandLine.arguments.dropFirst())
if let command = arguments.first, ["--list", "--detect", "--convert", "--flip-line"].contains(command) {
    let layouts = KeyboardLayout.enabled()
    if command == "--list" {
        layouts.forEach { print("\($0.name)\t\($0.id)") }
        exit(0)
    }
    if command == "--detect" {
        MainActor.assumeIsolated {
            for text in arguments.dropFirst() {
                let source = LayoutConverter.sourceLayout(of: text, among: layouts)
                let words = text.split(separator: " ").map { word in
                    word.unicodeScalars.compactMap { source?.strokes[String($0)] }
                }
                let conversion = source.flatMap {
                    WrongLayoutDetector.conversion(of: words.last ?? [], typedOn: $0, among: layouts)
                }
                guard let conversion else {
                    print("\(text)\t-")
                    continue
                }
                let count = 1 + WrongLayoutDetector.earlierWordCount(
                    in: words.dropLast(), from: conversion.source, to: conversion.target
                )
                let converted = words.enumerated().map { index, strokes in
                    let layout = index < words.count - count ? conversion.source : conversion.target
                    return WrongLayoutDetector.text(of: strokes, on: layout) ?? ""
                }
                print("\(text)\t\(conversion.target.name): \(converted.joined(separator: " "))")
            }
        }
        exit(0)
    }
    guard arguments.count == 2 else {
        print("usage: LayoutFlip \(command) TEXT")
        exit(2)
    }
    if command == "--flip-line" {
        guard let conversion = LayoutConverter.convertTrailingRun(of: arguments[1], among: layouts) else { exit(1) }
        FileHandle.standardOutput.write(Data(conversion.text.utf8))
        conversion.target.select()
        exit(0)
    }
    guard let source = LayoutConverter.sourceLayout(of: arguments[1], among: layouts) else {
        print("No layout found for the text")
        exit(1)
    }
    print("source: \(source.name)")
    LayoutConverter.conversions(of: arguments[1], among: layouts).forEach { print("\($0.target.name): \($0.text)") }
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
