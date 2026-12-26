import CoreServices
import Foundation

/// Avisa (en el hilo principal) cuando cambia algún archivo visible directamente dentro de una carpeta.
///
/// Usa FSEvents a nivel de archivo, no un vnode de la carpeta, porque también debe enterarse
/// cuando un archivo se sobrescribe en su lugar o termina de escribirse.
final class FolderWatcher {
    private let rootPath: String
    private let onChange: () -> Void
    private var stream: FSEventStreamRef?

    init?(url: URL, onChange: @escaping () -> Void) {
        // FSEvents reporta rutas reales: /tmp llega como /private/tmp.
        guard let resolved = realpath(url.path, nil) else { return nil }
        rootPath = String(cString: resolved)
        free(resolved)
        self.onChange = onChange

        var context = FSEventStreamContext()
        context.info = Unmanaged.passUnretained(self).toOpaque()
        let callback: FSEventStreamCallback = { _, info, _, eventPaths, eventFlags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FolderWatcher>.fromOpaque(info).takeUnretainedValue()
            let paths = unsafeBitCast(eventPaths, to: NSArray.self) as? [String] ?? []
            for (index, path) in paths.enumerated() where watcher.isRelevant(path, flags: eventFlags[index]) {
                watcher.onChange()
                return
            }
        }
        let flags = kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagUseCFTypes
        guard let stream = FSEventStreamCreate(nil, callback, &context, [rootPath] as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                                               0.3, FSEventStreamCreateFlags(flags)) else { return nil }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, .main)
        FSEventStreamStart(stream)
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    /// FSEvents es recursivo: ignora subcarpetas y archivos ocultos (.DS_Store).
    private func isRelevant(_ path: String, flags: FSEventStreamEventFlags) -> Bool {
        if flags & FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs) != 0 { return true }
        let item = path as NSString
        return item.deletingLastPathComponent == rootPath && !item.lastPathComponent.hasPrefix(".")
    }
}
