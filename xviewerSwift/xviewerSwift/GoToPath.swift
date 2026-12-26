import AppKit

/// Destino de "Ir a la ruta" (⌘⇧G).
struct PathDestination: Equatable {
    let folder: URL
    /// Archivo a seleccionar, si la ruta apuntaba a uno.
    let file: URL?
    /// Primer componente que no existe; `nil` si la ruta se encontró completa.
    let missing: String?

    /// Interpreta una ruta escrita o pegada. Si no existe completa, llega hasta la última parte que sí.
    /// Acepta `~`, comillas, `file://`, espacios escapados de Terminal y rutas relativas a `base`.
    static func resolve(_ input: String, relativeTo base: URL?) -> PathDestination? {
        guard let text = clean(input) else { return nil }

        let literal = locate(absolutePath(text, base: base))
        guard literal.missing != nil, text.contains("\\") else { return literal }
        // La barra invertida es válida en un nombre: solo es escape si la ruta literal no existe.
        let unescaped = text.replacingOccurrences(of: #"\\(.)"#, with: "$1", options: .regularExpression)
        return locate(absolutePath(unescaped, base: base))
    }

    /// Texto del portapapeles si parece una ruta (o un archivo copiado en Finder).
    static func suggestion(from pasteboard: NSPasteboard) -> String? {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        if let url = (pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL])?.first {
            return url.path
        }
        guard let string = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !string.contains("\n"), let text = clean(string),
              text.hasPrefix("/") || text == "~" || text.hasPrefix("~/"),
              !text.hasPrefix("//"), !text.hasPrefix("/*") else { return nil }
        return string
    }

    private static func clean(_ input: String) -> String? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        for (open, close) in [("\"", "\""), ("'", "'"), ("“", "”"), ("‘", "’")]
        where text.count >= 2 && text.hasPrefix(open) && text.hasSuffix(close) {
            text = String(text.dropFirst().dropLast())
            break
        }
        if text.lowercased().hasPrefix("file://") {
            guard let url = URL(string: text), url.isFileURL else { return nil }
            text = url.path
        } else if text.contains("://") {
            return nil
        }
        return text.isEmpty ? nil : text
    }

    private static func absolutePath(_ text: String, base: URL?) -> URL {
        let expanded = (text as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded).standardizedFileURL }
        let root = base ?? FileManager.default.homeDirectoryForCurrentUser
        return root.appendingPathComponent(expanded).standardizedFileURL
    }

    private static func locate(_ url: URL) -> PathDestination {
        let fm = FileManager.default
        var current = url
        var missing: String?
        while !fm.fileExists(atPath: current.path), current.path != "/" {
            missing = current.lastPathComponent
            current = current.deletingLastPathComponent()
        }
        current = withRealCase(current)

        var isDirectory: ObjCBool = false
        fm.fileExists(atPath: current.path, isDirectory: &isDirectory)
        if isDirectory.boolValue {
            return PathDestination(folder: URL(fileURLWithPath: current.path, isDirectory: true), file: nil, missing: missing)
        }
        return PathDestination(folder: current.deletingLastPathComponent(), file: current, missing: missing)
    }

    /// Corrige mayúsculas (/users → /Users) sin resolver enlaces simbólicos.
    private static func withRealCase(_ url: URL) -> URL {
        guard let real = (try? url.resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath,
              real != url.path, real.lowercased() == url.path.lowercased() else { return url }
        return URL(fileURLWithPath: real)
    }
}

enum GoToPathPrompt {
    /// Pide la ruta. Devuelve `nil` si se cancela o se deja vacía.
    @MainActor
    static func run() -> String? {
        let alert = NSAlert()
        alert.messageText = "Ir a la ruta"
        alert.informativeText = "Si no existe completa, se abre hasta la última carpeta que se encuentre."
        alert.addButton(withTitle: "Ir")
        alert.addButton(withTitle: "Cancelar")

        let textField = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        textField.placeholderString = "~/Pictures/…"
        textField.stringValue = PathDestination.suggestion(from: .general) ?? ""
        textField.usesSingleLineMode = true
        textField.cell?.isScrollable = true
        alert.accessoryView = textField
        alert.layout()
        alert.window.initialFirstResponder = textField

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        let text = textField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}
