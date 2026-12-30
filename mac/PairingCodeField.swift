import AppKit
import SwiftUI

// One keyboard focus for all six cells. Never put the code in a log or defaults.
struct CodeEntry {
    var text = ""
    var cursor = 0
    var selectAll = false

    mutating func move(_ position: Int) {
        selectAll = false
        cursor = min(max(0, position), text.count)
    }

    mutating func insert(_ input: String) {
        let raw = input.filter { !$0.isWhitespace && $0 != "-" }
        guard !raw.isEmpty, raw.count <= 6, raw.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else { return }
        let chars = Array(raw.uppercased())
        guard chars.allSatisfy({ "ABCDEFGHJKLMNPQRSTUVWXYZ23456789".contains($0) }) else { return }
        if chars.count == 6 || selectAll { text = ""; move(0) }
        guard cursor + chars.count <= 6 else { return }
        var cells = Array(text)
        for ch in chars {
            if cursor < cells.count { cells[cursor] = ch } else { cells.append(ch) }
            cursor += 1
        }
        text = String(cells)
    }

    mutating func delete(backward: Bool) {
        if selectAll { text = ""; move(0); return }
        if backward {
            guard cursor > 0 else { return }
            cursor -= 1
        }
        guard cursor < text.count else { return }
        text.remove(at: text.index(text.startIndex, offsetBy: cursor))
    }
}

struct PairingCodeField: NSViewRepresentable {
    @Binding var value: String
    let enabled: Bool

    func makeNSView(context: Context) -> CodeBoxes { CodeBoxes() }
    func updateNSView(_ view: CodeBoxes, context: Context) {
        view.changed = { value = $0 }
        view.enabled = enabled
        if view.code.text != value { view.code = CodeEntry(text: value, cursor: value.count) }
        view.setAccessibilityValue(value)
        view.needsDisplay = true
    }
}

final class CodeBoxes: NSView {
    var changed: (String) -> Void = { _ in }
    var code = CodeEntry()
    var enabled = true {
        didSet {
            if enabled && !oldValue { window?.makeFirstResponder(self) }
        }
    }
    override var acceptsFirstResponder: Bool { enabled }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        setAccessibilityElement(true)
        setAccessibilityRole(.textField)
        setAccessibilityLabel("6 位配对码")
        if window != nil { DispatchQueue.main.async { [weak self] in self?.window?.makeFirstResponder(self) } }
    }
    override func becomeFirstResponder() -> Bool { needsDisplay = true; return enabled }
    override func resignFirstResponder() -> Bool { needsDisplay = true; return true }
    override func mouseDown(with event: NSEvent) {
        guard enabled else { return }
        window?.makeFirstResponder(self)
        let x = convert(event.locationInWindow, from: nil).x
        code.move(min(5, Int(x / ((bounds.width + 8) / 6))))
        if event.clickCount > 1 { code.selectAll = true }
        needsDisplay = true
    }

    private func publish() {
        changed(code.text)
        setAccessibilityValue(code.text)
        needsDisplay = true
    }
    @objc func paste(_ sender: Any?) {
        guard enabled, let s = NSPasteboard.general.string(forType: .string) else { return }
        code.insert(s)
        publish()
    }
    override func selectAll(_ sender: Any?) { code.selectAll = true; needsDisplay = true }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if enabled, window?.firstResponder === self, event.modifierFlags.contains(.command) {
            switch event.charactersIgnoringModifiers?.lowercased() {
            case "v": paste(nil); return true
            case "a": selectAll(nil); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
    override func keyDown(with event: NSEvent) {
        guard enabled else { return }
        switch event.keyCode {
        case 51: code.delete(backward: true)
        case 117: code.delete(backward: false)
        case 123: code.move(code.cursor - 1)
        case 124: code.move(code.cursor + 1)
        case 115: code.move(0)
        case 119: code.move(code.text.count)
        case 36, 76, 53, 48: super.keyDown(with: event); return
        default:
            guard !event.modifierFlags.contains(.command), let input = event.charactersIgnoringModifiers else {
                super.keyDown(with: event)
                return
            }
            code.insert(input)
        }
        publish()
    }

    override func draw(_ dirtyRect: NSRect) {
        let chars = Array(code.text)
        let step = (bounds.width + 8) / 6
        let focused = enabled && window?.firstResponder === self
        let font = NSFont.monospacedSystemFont(ofSize: 26, weight: .medium)
        for i in 0..<6 {
            let active = focused && (code.selectAll || code.cursor == i)
            let rect = NSRect(x: step * CGFloat(i) + 1, y: 2, width: step - 10, height: bounds.height - 4)
            let shape = NSBezierPath(roundedRect: rect, xRadius: 9, yRadius: 9)
            (active ? NSColor.controlAccentColor.withAlphaComponent(0.06) : NSColor.textBackgroundColor).setFill()
            shape.fill()
            (active ? NSColor.controlAccentColor : NSColor.labelColor.withAlphaComponent(0.22)).setStroke()
            shape.lineWidth = active ? 2 : 1
            shape.stroke()
            if i < chars.count {
                let value = NSAttributedString(string: String(chars[i]), attributes: [
                    .font: font, .foregroundColor: NSColor.labelColor])
                let size = value.size()
                value.draw(at: NSPoint(x: rect.midX - size.width/2, y: rect.midY - size.height/2))
            }
        }
    }
}
