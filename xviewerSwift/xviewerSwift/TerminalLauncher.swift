import AppKit

enum TerminalLauncher {
    private static let bundleID = "com.apple.Terminal"
    private static let fallbackURL = URL(fileURLWithPath: "/System/Applications/Utilities/Terminal.app")

    /// Abre una ventana de Terminal situada en `folder`.
    /// La carpeta se pasa como documento, no como comando: su nombre nunca se interpreta en la shell.
    static func open(at folder: URL) {
        let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) ?? fallbackURL
        NSWorkspace.shared.open([folder], withApplicationAt: appURL, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            guard let error else { return }
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = "No se pudo abrir Terminal"
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .warning
                alert.runModal()
            }
        }
    }
}
