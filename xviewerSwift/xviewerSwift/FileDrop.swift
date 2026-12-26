import AppKit
import UniformTypeIdentifiers

/// Selección que se está arrastrando dentro de la app.
///
/// `.onDrag` solo puede exportar un archivo, así que un arrastre múltiple interno necesita
/// recordar el resto de la selección y el panel de donde salió.
@MainActor
final class InternalDrag {
    static let shared = InternalDrag()

    private var origin: URL?
    private var urls: [URL] = []
    private(set) weak var session: BrowserSession?
    private var clickMonitor: Any?

    func begin(origin: URL, session: BrowserSession) {
        self.origin = origin
        self.urls = Array(session.selectedItemURLs)
        self.session = session

        // Un clic en otra app (p. ej. Finder) inicia un arrastre distinto: este ya no vale.
        if clickMonitor == nil {
            clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: .leftMouseDown) { _ in
                MainActor.assumeIsolated { InternalDrag.shared.clear() }
            }
        }
    }

    func clear() {
        origin = nil
        urls = []
        session = nil
    }

    /// Traduce lo que se soltó a los archivos reales. `session` es nil si vienen de otra app.
    func resolve(dropped: [URL]) -> (urls: [URL], session: BrowserSession?) {
        defer { clear() }
        if let origin, let session, dropped.count == 1,
           dropped[0].standardizedFileURL.path == origin.standardizedFileURL.path {
            return (urls, session)
        }
        return (dropped, nil)
    }
}

enum FileDrop {
    /// Lee las URLs de archivo de los providers y las entrega en el hilo principal.
    static func loadURLs(from providers: [NSItemProvider], completion: @escaping @MainActor ([URL]) -> Void) {
        let group = DispatchGroup()
        let lock = NSLock()
        var loaded: [Int: URL] = [:]
        for (index, provider) in providers.enumerated() {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url, url.isFileURL {
                    lock.lock()
                    loaded[index] = url
                    lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            let urls = loaded.sorted { $0.key < $1.key }.map(\.value)
            MainActor.assumeIsolated { completion(urls) }
        }
    }

    /// Descarta las carpetas soltadas sobre sí mismas o su interior y, al mover, lo que ya está
    /// en el destino. Al copiar, soltar en la misma carpeta duplica.
    static func droppable(_ urls: [URL], to destination: URL, isCopy: Bool) -> [URL] {
        let dest = destination.standardizedFileURL.path
        return urls.filter { url in
            let source = url.standardizedFileURL
            return (isCopy || source.deletingLastPathComponent().path != dest)
                && source.path != dest
                && !dest.hasPrefix(source.path + "/")
        }
    }
}
