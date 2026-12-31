import SwiftUI
import AppKit

/// Línea de comandos fija en la parte inferior de la ventana.
struct ConsoleBar: View {
    @ObservedObject var model: ConsoleModel
    let host: ConsoleHost

    static let accent = Color(red: 0.2, green: 0.95, blue: 1)
    private static let background = Color(red: 0.03, green: 0.05, blue: 0.07)
    private static let font = Font.system(size: 12, design: .monospaced)

    var body: some View {
        HStack(spacing: 8) {
            Text("❯")
                .font(.system(size: 13, weight: .bold, design: .monospaced))
                .foregroundColor(model.isFocused ? Self.accent : .secondary)
                .shadow(color: model.isFocused ? Self.accent.opacity(0.8) : .clear, radius: 4)
            ConsoleField(model: model, host: host)
                .frame(maxWidth: .infinity)
            Text(model.summary)
                .font(.system(size: 11, design: .monospaced))
                .foregroundColor(model.hasContent ? Self.accent.opacity(0.9) : .secondary)
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(Self.background)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(model.isFocused ? Self.accent.opacity(0.7) : Color.white.opacity(0.1))
                .frame(height: 1)
        }
        // Flota sobre la cuadrícula para que abrir la consola no la desplace.
        .overlay(alignment: .top) {
            if model.isFocused {
                // Altura cero anclada abajo: el panel crece hacia arriba desde el borde de la barra.
                panel
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(height: 0, alignment: .bottom)
            }
        }
    }

    private var panel: some View {
        VStack(alignment: .leading, spacing: 6) {
            if !model.suggestions.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(model.suggestions.enumerated()), id: \.element.id) { index, suggestion in
                            let isHighlighted = model.highlighted == index
                            Text(suggestion.label)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundColor(isHighlighted ? .black : Self.accent)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(isHighlighted ? Self.accent : Self.accent.opacity(0.1))
                                .cornerRadius(3)
                                .contentShape(Rectangle())
                                .onTapGesture { model.accept(at: index) }
                        }
                    }
                }
            }
            Text(model.status.text)
                .font(Self.font)
                .foregroundColor(statusColor)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Self.background.opacity(0.97))
        .overlay(alignment: .top) { Rectangle().fill(Self.accent.opacity(0.25)).frame(height: 1) }
    }

    private var statusColor: Color {
        switch model.status.level {
        case .hint: return .secondary
        case .ready: return Self.accent
        case .warning: return .orange
        case .error: return Color(red: 1, green: 0.35, blue: 0.45)
        }
    }
}

/// `NSTextField` y no `TextField`: hacen falta Tab, flechas y Esc, y que no robe el foco al abrir la ventana.
private struct ConsoleField: NSViewRepresentable {
    let model: ConsoleModel
    let host: ConsoleHost
    /// Pasarlo como valor hace que SwiftUI actualice el campo cuando el texto cambia por código.
    let text: String

    init(model: ConsoleModel, host: ConsoleHost) {
        self.model = model
        self.host = host
        self.text = model.text
    }

    func makeCoordinator() -> Coordinator { Coordinator(model: model, host: host) }

    func makeNSView(context: Context) -> CommandTextField {
        let field = CommandTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.usesSingleLineMode = true
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.isAutomaticTextCompletionEnabled = false
        field.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        field.textColor = NSColor(red: 0.8, green: 1, blue: 0.97, alpha: 1)
        field.placeholderAttributedString = NSAttributedString(
            string: "Pulsa : para filtrar y ejecutar comandos",
            attributes: [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), .foregroundColor: NSColor.tertiaryLabelColor])
        field.setAccessibilityLabel("Consola de comandos")
        field.setContentHuggingPriority(.defaultLow, for: .horizontal)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        field.onFocus = { [weak model] in model?.didFocus() }
        field.stringValue = text
        model.field = field
        return field
    }

    func updateNSView(_ field: CommandTextField, context: Context) {
        context.coordinator.host = host
        model.field = field
        if field.stringValue != text {
            field.stringValue = text
            field.currentEditor()?.selectedRange = NSRange(location: (text as NSString).length, length: 0)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        private let model: ConsoleModel
        var host: ConsoleHost

        init(model: ConsoleModel, host: ConsoleHost) {
            self.model = model
            self.host = host
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            model.userTyped(field.stringValue)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            model.didBlur()
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            // Durante la composición (acentos, IME) las teclas son del método de entrada.
            guard !textView.hasMarkedText() else { return false }
            switch selector {
            case #selector(NSResponder.insertNewline(_:)): model.submit(host: host)
            case #selector(NSResponder.cancelOperation(_:)): model.cancel()
            case #selector(NSResponder.insertTab(_:)): model.complete()
            case #selector(NSResponder.insertBacktab(_:)): model.complete(backwards: true)
            case #selector(NSResponder.moveUp(_:)): model.recallHistory(older: true)
            case #selector(NSResponder.moveDown(_:)): model.recallHistory(older: false)
            default: return false
            }
            return true
        }
    }
}

final class CommandTextField: NSTextField {
    var onFocus: (() -> Void)?

    /// Solo recibe el foco con el atajo o con un clic. Al abrir la ventana AppKit enfoca el primer
    /// campo que encuentra, y las flechas y letras de la cuadrícula acabarían aquí.
    override var acceptsFirstResponder: Bool { allowsFocus }
    private var allowsFocus = false

    func takeFocus() {
        allowsFocus = true
        window?.makeFirstResponder(self)
        allowsFocus = false
    }

    override func mouseDown(with event: NSEvent) {
        if currentEditor() == nil { takeFocus() }
        super.mouseDown(with: event)
    }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        if let editor = currentEditor() as? NSTextView {
            // Las comillas tipográficas y los guiones largos romperían la sintaxis.
            editor.isAutomaticQuoteSubstitutionEnabled = false
            editor.isAutomaticDashSubstitutionEnabled = false
            editor.isAutomaticTextReplacementEnabled = false
            editor.isAutomaticSpellingCorrectionEnabled = false
            editor.insertionPointColor = NSColor(ConsoleBar.accent)
        }
        onFocus?()
        return true
    }
}
