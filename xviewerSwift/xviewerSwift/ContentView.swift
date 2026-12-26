//
//  ContentView.swift
//  xviewerSwift
//
//  Created by D13 on 17/06/26.
//

import SwiftUI
import AppKit
import UniformTypeIdentifiers
import QuickLookThumbnailing
import CryptoKit
import ImageIO
import AVKit
import Darwin

// MARK: - Environment Key for Per-Pane ThumbnailLoader
private struct ThumbnailLoaderKey: EnvironmentKey {
    static let defaultValue: ThumbnailLoader = ThumbnailLoader.shared
}

extension EnvironmentValues {
    var thumbnailLoader: ThumbnailLoader {
        get { self[ThumbnailLoaderKey.self] }
        set { self[ThumbnailLoaderKey.self] = newValue }
    }
}

enum SortOrder: String, CaseIterable {
    case name
    case date
    case size
}

enum PaneViewMode: String {
    case grid
    case list

    static let defaultsKey = "paneViewMode"
    static var saved: PaneViewMode {
        UserDefaults.standard.string(forKey: defaultsKey).flatMap(PaneViewMode.init) ?? .grid
    }
}

struct FileItem: Identifiable, Hashable {
    var id: URL { url }
    let url: URL
    let name: String
    let isDirectory: Bool
    let creationDate: Date
    /// Fecha de modificación real: es lo que invalida la miniatura cuando el archivo cambia en disco.
    let modificationDate: Date
    let fileSize: Int64
    let isLocal: Bool
    var tagColor: FinderColor? = nil

    var isImage: Bool {
        let ext = url.pathExtension.lowercased()
        return ["jpg", "jpeg", "png", "gif", "heic", "webp"].contains(ext)
    }

    /// Formatos que AVFoundation reproduce de forma nativa.
    static let videoExtensions: Set<String> = ["mp4", "m4v", "mov"]

    static func isVideoURL(_ url: URL) -> Bool {
        videoExtensions.contains(url.pathExtension.lowercased())
    }

    var isVideo: Bool { Self.isVideoURL(url) }

    /// Se muestra con miniatura y se abre en el visor a pantalla completa.
    var isMedia: Bool { isImage || isVideo }
}

extension String {
    func sha256Hash() -> String {
        let inputData = Data(self.utf8)
        let hashed = SHA256.hash(data: inputData)
        return hashed.compactMap { String(format: "%02x", $0) }.joined()
    }
}

class ThumbnailDiskCache {
    static let shared = ThumbnailDiskCache()
    /// Cambiar este valor invalida las miniaturas guardadas (v2 = 240 px para pantallas retina).
    static let defaultContext = "thumbnail-v2"
    private let cacheDirectory: URL
    
    private init() {
        let paths = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
        let cachesDir = paths[0].appendingPathComponent("com.d13.xviewerSwift")
        self.cacheDirectory = cachesDir.appendingPathComponent("Thumbnails")
        try? FileManager.default.createDirectory(at: self.cacheDirectory, withIntermediateDirectories: true)
        Task.detached(priority: .background) { [weak self] in self?.prune() }
    }
    
    // Cambio 2B: Agregar context para discriminar fullscreen vs thumbnail cache
    private func cacheKey(for url: URL, modificationDate: Date, fileSize: Int64, context: String = ThumbnailDiskCache.defaultContext) -> String {
        let path = url.standardizedFileURL.path
        let modDate = modificationDate.timeIntervalSince1970
        let compositeString = "\(path)_\(modDate)_\(fileSize)_\(context)"
        return compositeString.sha256Hash()
    }

    func get(for url: URL, modificationDate: Date, fileSize: Int64, context: String = ThumbnailDiskCache.defaultContext) -> NSImage? {
        let key = cacheKey(for: url, modificationDate: modificationDate, fileSize: fileSize, context: context)
        let fileURL = cacheDirectory.appendingPathComponent(key)
        if FileManager.default.fileExists(atPath: fileURL.path) {
            return NSImage(contentsOf: fileURL)
        }
        return nil
    }

    func set(_ image: NSImage, for url: URL, modificationDate: Date, fileSize: Int64, context: String = ThumbnailDiskCache.defaultContext) {
        let key = cacheKey(for: url, modificationDate: modificationDate, fileSize: fileSize, context: context)
        let fileURL = cacheDirectory.appendingPathComponent(key)
        
        guard let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return }
        // Escritura atómica: archivo temporal único + rename, para no dejar JPEGs truncados.
        let tmpURL = cacheDirectory.appendingPathComponent("\(key).\(UUID().uuidString).tmp")
        guard let destination = CGImageDestinationCreateWithURL(tmpURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else { return }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: 0.8
        ]
        CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            try? FileManager.default.removeItem(at: tmpURL)
            return
        }
        if (try? FileManager.default.replaceItemAt(fileURL, withItemAt: tmpURL)) == nil {
            try? FileManager.default.removeItem(at: tmpURL)
        }
    }

    /// Poda el caché por fecha de acceso hasta quedar bajo `maxBytes`. También limpia .tmp huérfanos.
    func prune(maxBytes: Int64 = 1_000_000_000) {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [.fileSizeKey, .contentAccessDateKey, .contentModificationDateKey]
        guard let files = try? fm.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: keys) else { return }
        var entries: [(url: URL, size: Int64, date: Date)] = []
        var total: Int64 = 0
        for f in files {
            if f.pathExtension == "tmp" { try? fm.removeItem(at: f); continue }
            let v = try? f.resourceValues(forKeys: Set(keys))
            let size = Int64(v?.fileSize ?? 0)
            let date = v?.contentAccessDate ?? v?.contentModificationDate ?? .distantPast
            entries.append((f, size, date))
            total += size
        }
        guard total > maxBytes else { return }
        for e in entries.sorted(by: { $0.date < $1.date }) {
            try? fm.removeItem(at: e.url)
            total -= e.size
            if total <= maxBytes * 8 / 10 { break }
        }
    }
    
    func clear() {
        if let files = try? FileManager.default.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil) {
            for file in files {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }
}

final class CachedThumbnail {
    let image: NSImage
    let modificationDate: Date
    let fileSize: Int64

    init(image: NSImage, modificationDate: Date, fileSize: Int64) {
        self.image = image
        self.modificationDate = modificationDate
        self.fileSize = fileSize
    }
}

class ThumbnailCache {
    static let shared = ThumbnailCache()
    /// Lado máximo en píxeles de las miniaturas locales (celda de 110 pt → ~220 px en retina).
    static let localPixelSize = 240
    private let cache = NSCache<NSURL, CachedThumbnail>()

    private init() {
        cache.countLimit = 0
        cache.totalCostLimit = 2 * 1024 * 1024 * 1024  // 2 GB — ~20,000 thumbnails
    }

    func get(for url: URL, modificationDate: Date? = nil, fileSize: Int64? = nil) -> NSImage? {
        guard let cached = cache.object(forKey: url as NSURL) else { return nil }
        if let modDate = modificationDate, let size = fileSize {
            if cached.modificationDate != modDate || cached.fileSize != size {
                cache.removeObject(forKey: url as NSURL)
                return nil
            }
        }
        return cached.image
    }

    func set(_ image: NSImage, for url: URL, modificationDate: Date = .distantPast, fileSize: Int64 = 0) {
        let cost = image.representations.first.map { $0.pixelsWide * $0.pixelsHigh * 4 } ?? 102_400
        let cached = CachedThumbnail(image: image, modificationDate: modificationDate, fileSize: fileSize)
        cache.setObject(cached, forKey: url as NSURL, cost: cost)
    }

    /// Invalida la entrada de un archivo que acaba de cambiar en disco (la key es sólo la URL).
    func remove(for url: URL) {
        cache.removeObject(forKey: url as NSURL)
    }

    func clear() {
        cache.removeAllObjects()
    }
}

extension ThumbnailCache {
    /// Genera o recupera el thumbnail de un item sin debounce de scroll.
    /// Apto para llamarse desde BrowserSession (preload) o desde FileItemView.
    @discardableResult
    static func load(item: FileItem, using loader: ThumbnailLoader) async -> NSImage? {
        let url = item.url

        if let cached = ThumbnailCache.shared.get(for: url, modificationDate: item.modificationDate, fileSize: item.fileSize) { return cached }

        let diskImg = await Task.detached(priority: .userInitiated) { () -> NSImage? in
            guard !Task.isCancelled else { return nil }
            return ThumbnailDiskCache.shared.get(for: url, modificationDate: item.modificationDate, fileSize: item.fileSize)
        }.value

        if let img = diskImg {
            ThumbnailCache.shared.set(img, for: url, modificationDate: item.modificationDate, fileSize: item.fileSize)
            return img
        }

        guard !Task.isCancelled else { return nil }

        do {
            try await loader.wait()
            defer { loader.signal() }
            guard !Task.isCancelled else { return nil }

            if let cached = ThumbnailCache.shared.get(for: url, modificationDate: item.modificationDate, fileSize: item.fileSize) { return cached }

            if item.isVideo {
                // CGImageSource no lee video: QuickLook extrae un fotograma
                let pixelSize: CGFloat = item.isLocal ? CGFloat(ThumbnailCache.localPixelSize) : 80
                let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: pixelSize, height: pixelSize), scale: 2.0, representationTypes: .thumbnail)
                guard let representation = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) else { return nil }
                let img = representation.nsImage
                ThumbnailCache.shared.set(img, for: url, modificationDate: item.modificationDate, fileSize: item.fileSize)
                Task.detached(priority: .background) {
                    ThumbnailDiskCache.shared.set(img, for: url, modificationDate: item.modificationDate, fileSize: item.fileSize)
                }
                return img
            }

            if item.isLocal {
                let loadTask = Task.detached(priority: .userInitiated) { () -> NSImage? in
                    guard !Task.isCancelled else { return nil }
                    let options: [CFString: Any] = [
                        kCGImageSourceCreateThumbnailFromImageAlways: true,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        kCGImageSourceThumbnailMaxPixelSize: ThumbnailCache.localPixelSize,
                        kCGImageSourceShouldCache: true
                    ]
                    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                    guard !Task.isCancelled else { return nil }
                    guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return nil }
                    return NSImage(cgImage: cg, size: .zero)
                }
                let img = await withTaskCancellationHandler { await loadTask.value } onCancel: { loadTask.cancel() }
                guard !Task.isCancelled, let img else { return nil }
                ThumbnailCache.shared.set(img, for: url, modificationDate: item.modificationDate, fileSize: item.fileSize)
                Task.detached(priority: .background) {
                    ThumbnailDiskCache.shared.set(img, for: url, modificationDate: item.modificationDate, fileSize: item.fileSize)
                }
                return img
            } else {
                // Estrategia 1: intentar thumbnail embebido (range read, ~30KB) antes de QL
                let embeddedTask = Task.detached(priority: .userInitiated) { () -> NSImage? in
                    guard !Task.isCancelled else { return nil }
                    let options: [CFString: Any] = [
                        // Solo el thumbnail EXIF embebido: sin "...Always" y con "...IfAbsent: false"
                        // CoreGraphics devuelve nil si no hay thumb embebido → evita descargar el archivo completo
                        kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
                        kCGImageSourceCreateThumbnailWithTransform: true,
                        // Estrategia 4: downscaling adaptativo (80px en remoto vs 160px local) — ahorra 75% bytes
                        kCGImageSourceThumbnailMaxPixelSize: item.isLocal ? ThumbnailCache.localPixelSize : 80,
                        kCGImageSourceShouldCache: false  // remoto: no inflar memoria; ya cacheamos a disco
                    ]
                    guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
                    guard !Task.isCancelled else { return nil }
                    guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) else { return nil }
                    return NSImage(cgImage: cg, size: .zero)
                }
                let embedded = await withTaskCancellationHandler { await embeddedTask.value } onCancel: { embeddedTask.cancel() }

                if let img = embedded {
                    ThumbnailCache.shared.set(img, for: url, modificationDate: item.modificationDate, fileSize: item.fileSize)
                    Task.detached(priority: .background) {
                        ThumbnailDiskCache.shared.set(img, for: url, modificationDate: item.modificationDate, fileSize: item.fileSize)
                    }
                    return img
                }

                guard !Task.isCancelled else { return nil }

                // Fallback: sin thumb embebido → QuickLook (con downscaling en remoto)
                // Estrategia 4: solicitar 80x80 en remoto (80% menos bytes que 160x160)
                let pixelSize: CGFloat = item.isLocal ? CGFloat(ThumbnailCache.localPixelSize) : 80
                let size = CGSize(width: pixelSize, height: pixelSize)
                let request = QLThumbnailGenerator.Request(fileAt: url, size: size, scale: 2.0, representationTypes: .thumbnail)
                guard let representation = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) else { return nil }
                let img = representation.nsImage
                ThumbnailCache.shared.set(img, for: url, modificationDate: item.modificationDate, fileSize: item.fileSize)
                Task.detached(priority: .background) {
                    ThumbnailDiskCache.shared.set(img, for: url, modificationDate: item.modificationDate, fileSize: item.fileSize)
                }
                return img
            }
        } catch { return nil }
    }
}

// MARK: - GIF Animation Support
struct GIFFrame {
    let cgImage: CGImage
    let duration: Double
}

class GIFAnimator {
    static func isGIF(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "gif"
    }

    // Cambio 4: GIF Lazy Evaluation — limitar a primeros 30 frames
    static func extractFrames(from url: URL, maxFrames: Int = 30, isCancelled: () -> Bool = { false }) -> [GIFFrame]? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }

        let frameCount = CGImageSourceGetCount(source)
        let limitedCount = min(frameCount, maxFrames)  // Limitar a maxFrames
        var frames: [GIFFrame] = []

        for i in 0..<limitedCount {
            guard !isCancelled() else { return nil }
            guard let cgImage = CGImageSourceCreateImageAtIndex(source, i, nil) else { continue }

            var duration: Double = 0.1 // Default 100ms
            if let properties = CGImageSourceCopyPropertiesAtIndex(source, i, nil) as? [String: Any],
               let gifDict = properties[kCGImagePropertyGIFDictionary as String] as? [String: Any],
               let delayTime = gifDict[kCGImagePropertyGIFDelayTime as String] as? NSNumber {
                duration = max(0.01, delayTime.doubleValue) // Min 10ms, GIF times are in seconds
            }

            frames.append(GIFFrame(cgImage: cgImage, duration: duration))
        }

        return frames.isEmpty ? nil : frames
    }
}

/// Caché en memoria thread-safe para iconos del sistema por extensión de archivo.
final class FileIconCache {
    static let shared = FileIconCache()
    private var cache: [String: NSImage] = [:]
    private let lock = NSLock()

    func icon(forExtension ext: String) -> NSImage {
        let normalized = ext.lowercased()
        lock.lock()
        if let cached = cache[normalized] {
            lock.unlock()
            return cached
        }
        lock.unlock()

        let icon = NSWorkspace.shared.icon(forFileType: normalized)
        lock.lock()
        cache[normalized] = icon
        lock.unlock()
        return icon
    }
}

/// Identidad del contenido de un archivo (no de su ruta).
struct FileVersion: Equatable {
    let modificationDate: Date
    let fileSize: Int64
}

struct FileItemView: View {
    let item: FileItem
    var side: CGFloat = 80
    @State private var thumbnail: NSImage?
    /// Versión del archivo que corresponde a `thumbnail`.
    @State private var loadedVersion: FileVersion?
    @Environment(\.isScrolling) private var isScrolling
    @Environment(\.thumbnailLoader) private var thumbnailLoader

    private struct TaskID: Equatable {
        let url: URL
        let isScrolling: Bool
        /// Identifica la *versión* del archivo: si cambia en disco, hay que regenerar la miniatura.
        let modificationDate: Date
        let fileSize: Int64

        var fileVersion: FileVersion {
            FileVersion(modificationDate: modificationDate, fileSize: fileSize)
        }
    }

    private var taskID: TaskID {
        TaskID(url: item.url, isScrolling: isScrolling,
               modificationDate: item.modificationDate, fileSize: item.fileSize)
    }

    var body: some View {
        Group {
            if !item.isMedia {
                Image(nsImage: FileIconCache.shared.icon(forExtension: item.url.pathExtension))
                    .resizable()
                    .scaledToFit()
                    .frame(width: side, height: side)
                    .cornerRadius(side / 10)
            } else if let thumbnail = thumbnail {
                Image(nsImage: thumbnail)
                    .resizable()
                    .scaledToFit()
                    .frame(width: side, height: side)
                    .clipped()
                    .cornerRadius(side / 10)
                    .overlay {
                        if item.isVideo {
                            Image(systemName: "play.circle.fill")
                                .font(.system(size: side * 0.33))
                                .foregroundColor(.white)
                                .shadow(radius: 3)
                        }
                    }
            } else {
                Group {
                    if !item.isLocal {
                        // Estrategia 3: icono de tipo de archivo al instante (sin red) mientras carga el thumb real
                        Image(nsImage: FileIconCache.shared.icon(forExtension: item.url.pathExtension))
                            .resizable()
                            .scaledToFit()
                            .frame(width: side, height: side)
                            .opacity(0.5)
                    } else {
                        Color.gray.opacity(0.3)
                            .frame(width: side, height: side)
                    }
                }
                .cornerRadius(side / 10)
            }
        }
        .task(id: taskID) {
            guard item.isMedia else { return }
            // El archivo cambió en disco (p. ej. un recorte): descarta la miniatura vieja.
            if let loaded = loadedVersion, loaded != taskID.fileVersion {
                thumbnail = nil
            }
            guard !isScrolling, thumbnail == nil else { return }
            await loadThumbnail()
            loadedVersion = taskID.fileVersion
        }
    }
    
    private func loadThumbnail() async {
        // Check rápido: ¿está en cache ya? (de preload) → mostrar al instante
        if let cached = ThumbnailCache.shared.get(for: item.url, modificationDate: item.modificationDate, fileSize: item.fileSize) {
            self.thumbnail = cached
            return
        }

        // No está en cache: hacer debounce antes de generar
        let debounceNs: UInt64 = item.isLocal ? 150_000_000 : 300_000_000
        do { try await Task.sleep(nanoseconds: debounceNs) } catch { return }
        guard !Task.isCancelled else { return }

        if let img = await ThumbnailCache.load(item: item, using: thumbnailLoader) {
            self.thumbnail = img
        } else if !item.isLocal && !Task.isCancelled {
            // Fallback remoto: icono genérico del sistema (solo si no fue cancelado)
            let icon = FileIconCache.shared.icon(forExtension: item.url.pathExtension)
            ThumbnailCache.shared.set(icon, for: item.url, modificationDate: item.modificationDate, fileSize: item.fileSize)
            Task.detached(priority: .background) {
                ThumbnailDiskCache.shared.set(icon, for: item.url, modificationDate: item.modificationDate, fileSize: item.fileSize)
            }
            self.thumbnail = icon
        }
    }
}

class ImmersiveWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

struct ScreenInsets {
    let top: CGFloat
    let bottom: CGFloat
    let leading: CGFloat
    let trailing: CGFloat

    static func current(for window: NSWindow? = nil) -> ScreenInsets {
        let screen = window?.screen ?? NSApp.keyWindow?.screen ?? NSScreen.main
        guard let screen = screen else {
            return ScreenInsets(top: 36, bottom: 20, leading: 20, trailing: 20)
        }
        let topDiff = screen.frame.maxY - screen.visibleFrame.maxY
        let top = max(screen.safeAreaInsets.top, topDiff, 0)
        let bottomDiff = screen.visibleFrame.minY - screen.frame.minY
        let bottom = max(screen.safeAreaInsets.bottom, bottomDiff, 0)
        let leftDiff = screen.visibleFrame.minX - screen.frame.minX
        let leading = max(screen.safeAreaInsets.left, leftDiff, 0)
        let rightDiff = screen.frame.maxX - screen.visibleFrame.maxX
        let trailing = max(screen.safeAreaInsets.right, rightDiff, 0)
        return ScreenInsets(
            top: top + 12,
            bottom: bottom + 12,
            leading: leading + 16,
            trailing: trailing + 16
        )
    }
}

class ImmersiveWindowController: NSObject, NSWindowDelegate {
    static let shared = ImmersiveWindowController()
    private(set) var window: ImmersiveWindow?
    private var onDismiss: (() -> Void)? = nil
    
    func show<Content: View>(onDismiss: (() -> Void)? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.onDismiss = onDismiss
        if let existingWindow = window {
            if let hostingView = existingWindow.contentView as? NSHostingView<Content> {
                hostingView.rootView = content()
            } else {
                existingWindow.contentView = NSHostingView(rootView: content())
            }
            existingWindow.makeKeyAndOrderFront(nil)
            existingWindow.makeFirstResponder(existingWindow.contentView)
            return
        }
        
        let targetScreen = NSApp.keyWindow?.screen ?? NSScreen.main
        let screenRect = targetScreen?.frame ?? NSRect(x: 0, y: 0, width: 800, height: 600)
        
        let newWindow = ImmersiveWindow(
            contentRect: screenRect,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        // .normal so Cmd+Tab lets other apps draw over the image instead of it covering everything
        newWindow.level = .normal
        newWindow.backgroundColor = .black
        newWindow.isOpaque = true
        newWindow.hasShadow = false
        newWindow.isReleasedWhenClosed = false
        newWindow.collectionBehavior = [.fullScreenPrimary, .managed]
        newWindow.delegate = self
        
        newWindow.contentView = NSHostingView(rootView: content())
        
        self.window = newWindow
        newWindow.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    
    func ensureKeyWindow() {
        if let window = window {
            window.makeKeyAndOrderFront(nil)
            window.makeFirstResponder(window.contentView)
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    func hide() {
        guard let win = window else {
            let callback = onDismiss
            onDismiss = nil
            callback?()
            return
        }
        self.window = nil
        win.delegate = nil
        win.contentView = nil
        win.close()
        let callback = onDismiss
        onDismiss = nil
        callback?()
    }

    func windowWillClose(_ notification: Notification) {
        self.window?.contentView = nil
        self.window = nil
        let callback = onDismiss
        onDismiss = nil
        callback?()
    }
}

class ZoomState: ObservableObject {
    @Published var currentZoom: CGFloat = 0.0
    @Published var totalZoom: CGFloat = 1.0
    @Published var currentOffset: CGSize = .zero
    @Published var totalOffset: CGSize = .zero
    @Published var rotationAngle: Double = 0.0
    
    private let scrollMonitor = EventMonitor()
    private let keyMonitor = EventMonitor()
    /// Se desactiva mientras el editor de recorte está abierto (sus monitors son globales a la app).
    var monitorsEnabled = true
    
    func startMonitors() {
        scrollMonitor.install(.scrollWheel) { [weak self] event in
            guard let self = self, self.monitorsEnabled else { return event }
            if self.totalZoom > 1.0 {
                DispatchQueue.main.async {
                    self.totalOffset.width += event.scrollingDeltaX
                    self.totalOffset.height += event.scrollingDeltaY
                }
                return nil // Consume scroll event
            }
            return event
        }
        
        keyMonitor.install(.keyDown) { [weak self] event in
            guard let self = self, self.monitorsEnabled else { return event }
            let isCommandOnly = event.modifierFlags.contains(.command) && !event.modifierFlags.contains(.shift) && !event.modifierFlags.contains(.option) && !event.modifierFlags.contains(.control)
            if isCommandOnly {
                if event.keyCode == 123 { // Left arrow
                    DispatchQueue.main.async { self.rotationAngle -= 90.0 }
                    return nil
                } else if event.keyCode == 124 { // Right arrow
                    DispatchQueue.main.async { self.rotationAngle += 90.0 }
                    return nil
                }
            }
            return event
        }
    }
    
    /// Hay que llamarlo al cerrar el visor: con zoom, el monitor consume el scroll de toda la app.
    func stopMonitors() {
        scrollMonitor.remove()
        keyMonitor.remove()
    }
    
    func reset() {
        totalZoom = 1.0
        currentZoom = 0.0
        totalOffset = .zero
        currentOffset = .zero
        withAnimation(nil) {
            rotationAngle = 0.0
        }
    }
}

struct FullScreenImageView: View {
    let url: URL
    let onClose: () -> Void
    let navigateImage: (Int) -> Void
    /// Se llama tras sobrescribir el archivo con un recorte: (archivo editado, backup del original).
    var onImageEdited: ((URL, URL) -> Void)? = nil
    var onCopyToOtherPane: ((URL, @escaping (String) -> Void) -> Void)? = nil
    var session: BrowserSession? = nil

    @State private var nsImage: NSImage?
    @State private var gifFrames: [GIFFrame]?
    @State private var currentFrameIndex: Int = 0
    @State private var gifTicker = GIFTicker()
    @State private var loader = LatestLoader()
    @State private var isInverted = false
    @State private var isBlackAndWhite = false
    @State private var isFlippedHorizontal = false
    @StateObject private var zoomState = ZoomState()
    @State private var showUI: Bool = true
    @State private var notificationMessage: String? = nil
    @State private var notificationColor: Color? = nil
    @State private var backgroundColorIndex: Int = 0
    @State private var isCropping: Bool = false
    @State private var navigationKeyMonitor = EventMonitor()
    @State private var showMetadataOverlay: Bool = false
    @StateObject private var videoReview = VideoReview()
    private var videoPlayer: AVPlayer { videoReview.player }
    @State private var videoAdjustments = VideoAdjustments()
    @State private var videoSpeed: Float = 1
    @State private var isVideoMuted = false
    @State private var showVideoControls = false

    private var isVideo: Bool { FileItem.isVideoURL(url) }

    private let backgroundColors: [Color] = [
        Color.black,           // 100% black
        Color(white: 0.25),    // 75% black
        Color(white: 0.5),     // 50% gray
        Color(white: 0.75),    // 25% black
        Color.white,           // 100% white
    ]
    
    var body: some View {
        // ZStack y no Group: así onAppear/onDisappear no se repiten al entrar o salir del recorte.
        ZStack {
            if isCropping, let image = nsImage {
                CropEditorView(url: url,
                               previewImage: image,
                               flipH: isFlippedHorizontal,
                               onCancel: { exitCropMode() },
                               onCommit: { backup in finishCrop(backup: backup) })
            } else {
                viewerBody
            }
        }
        .zIndex(1)
        .onAppear {
            loadImage(from: url)
            zoomState.startMonitors()
            installNavigationKeyMonitor()
        }
        .onChange(of: url) { oldURL, newURL in
            isCropping = false
            zoomState.monitorsEnabled = true
            gifTicker.stop()
            nsImage = nil
            gifFrames = nil
            currentFrameIndex = 0
            zoomState.reset()
            loadImage(from: newURL)
            ImmersiveWindowController.shared.ensureKeyWindow()
        }
        .onDisappear {
            zoomState.stopMonitors()
            navigationKeyMonitor.remove()
            loader.cancel()
            gifTicker.stop()
        }
    }

    private var screenInsets: ScreenInsets {
        ScreenInsets.current(for: ImmersiveWindowController.shared.window)
    }

    private var currentVideoAdjustments: VideoAdjustments {
        var result = videoAdjustments
        result.isInverted = isInverted
        result.isBlackAndWhite = isBlackAndWhite
        result.isFlippedHorizontal = isFlippedHorizontal
        result.quarterTurns = (Int((zoomState.rotationAngle / 90).rounded()) % 4 + 4) % 4
        return result
    }

    /// El panel edita los ajustes; la inversión es la misma que alterna ⌘I.
    private var videoAdjustmentsBinding: Binding<VideoAdjustments> {
        Binding(
            get: { currentVideoAdjustments },
            set: { newValue in
                videoAdjustments = newValue
                isInverted = newValue.isInverted
                isBlackAndWhite = newValue.isBlackAndWhite
                isFlippedHorizontal = newValue.isFlippedHorizontal
                if newValue.quarterTurns != currentVideoAdjustments.quarterTurns {
                    zoomState.rotationAngle = Double(newValue.quarterTurns) * 90
                }
            }
        )
    }

    private func toggleMute() {
        isVideoMuted.toggle()
        videoPlayer.isMuted = isVideoMuted
        showNotification(isVideoMuted ? "🔇 Sin sonido" : "🔊 Con sonido")
    }

    private func skipVideo(by seconds: Double) {
        guard let item = videoPlayer.currentItem else { return }
        var target = max(videoPlayer.currentTime().seconds + seconds, 0)
        if item.duration.seconds.isFinite {
            target = min(target, item.duration.seconds)
        }
        videoPlayer.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                         toleranceBefore: .zero, toleranceAfter: .zero)
    }

    // MARK: Revisión de video

    /// J/K/L, marcas y extracción. Devuelve `false` si la tecla no es suya.
    private func handleVideoReviewKey(_ event: NSEvent, isShift: Bool) -> Bool {
        let keys: Set<UInt16> = [38, 40, 37, 34, 31, 7, 3, 14]
        guard keys.contains(event.keyCode) else { return false }
        // Mantener la tecla no debe acelerar ni crear archivos en cadena
        guard !event.isARepeat else { return true }
        switch event.keyCode {
        case 38: showNotification(videoReview.shuttleBackward()) // J
        case 40: videoPlayer.pause() // K
        case 37: showNotification(videoReview.shuttleForward(baseSpeed: videoSpeed)) // L
        case 34: // I
            videoReview.markIn()
            showNotification("Entrada marcada")
        case 31: // O
            videoReview.markOut()
            showNotification("Salida marcada")
        case 7: // X
            videoReview.clearMarks()
            showNotification("Marcas borradas")
        case 3: saveVideoFrame() // F
        default: exportVideoRange(reencode: isShift) // E, ⇧E
        }
        return true
    }

    private func saveVideoFrame() {
        let source = session?.fullScreenImageURL ?? url
        videoPlayer.pause()
        Task {
            do {
                let file = try await videoReview.saveCurrentFrame(of: source)
                session?.didCreateFile(file)
                showNotification("✅ Fotograma guardado: \(file.lastPathComponent)")
            } catch {
                print("Error saving frame: \(error)")
                showNotification("❌ No se pudo guardar el fotograma")
            }
        }
    }

    private func copyVideoFrame() {
        Task {
            do {
                let frame = try await videoReview.currentFrame()
                NSPasteboard.general.clearContents()
                NSPasteboard.general.writeObjects([NSImage(cgImage: frame.image, size: .zero)])
                showNotification("Fotograma copiado", color: .green)
            } catch {
                showNotification("No se pudo copiar el fotograma", color: .red)
            }
        }
    }

    private func exportVideoRange(reencode: Bool) {
        guard !videoReview.isExporting else {
            showNotification("Ya hay una exportación en curso")
            return
        }
        guard videoReview.markedRange != nil else {
            showNotification("Marca primero el tramo: I entrada, O salida")
            return
        }
        let source = session?.fullScreenImageURL ?? url
        showNotification("Exportando tramo…")
        Task {
            // El visor puede cerrarse antes de terminar: avisa también en la cuadrícula.
            @MainActor func report(_ message: String) {
                showNotification(message)
                session?.showNotification(message)
            }
            do {
                let file = try await videoReview.exportRange(of: source, reencode: reencode)
                session?.didCreateFile(file)
                report("✅ Tramo exportado: \(file.lastPathComponent)")
            } catch {
                print("Error exporting range: \(error)")
                report(reencode ? "❌ No se pudo exportar el tramo" : "❌ No se pudo exportar sin recomprimir. Prueba ⇧E")
            }
        }
    }

    private func cycleVideoSpeed() {
        videoSpeed = videoSpeed == 1 ? 0.75 : (videoSpeed == 0.75 ? 0.5 : 1)
        showNotification("Velocidad \(videoSpeed == 1 ? "1" : String(videoSpeed))×")
    }

    @ViewBuilder
    private var imageContent: some View {
        if isVideo {
            VideoPlayerView(url: url, review: videoReview,
                            adjustments: currentVideoAdjustments, speed: videoSpeed)
        } else if let frames = gifFrames, !frames.isEmpty {
            let nsImage = NSImage(cgImage: frames[currentFrameIndex].cgImage, size: .zero)
            let currentFrame = Image(nsImage: nsImage)
            if isInverted && isBlackAndWhite {
                currentFrame
                    .resizable()
                    .scaledToFit()
                    .colorInvert()
                    .grayscale(1.0)
            } else if isInverted {
                currentFrame
                    .resizable()
                    .scaledToFit()
                    .colorInvert()
            } else if isBlackAndWhite {
                currentFrame
                    .resizable()
                    .scaledToFit()
                    .grayscale(1.0)
            } else {
                currentFrame
                    .resizable()
                    .scaledToFit()
            }
        } else if let image = nsImage {
            let currentImage = Image(nsImage: image)
            if isInverted && isBlackAndWhite {
                currentImage
                    .resizable()
                    .scaledToFit()
                    .colorInvert()
                    .grayscale(1.0)
            } else if isInverted {
                currentImage
                    .resizable()
                    .scaledToFit()
                    .colorInvert()
            } else if isBlackAndWhite {
                currentImage
                    .resizable()
                    .scaledToFit()
                    .grayscale(1.0)
            } else {
                currentImage
                    .resizable()
                    .scaledToFit()
            }
        } else {
            ProgressView()
                .controlSize(.large)
        }
    }

    private var viewerBody: some View {
        ZStack {
            backgroundColors[backgroundColorIndex]
                .ignoresSafeArea()
                .onTapGesture { onClose() }
            
            imageContent
                .scaleEffect(x: isFlippedHorizontal && !isVideo ? -1 : 1, y: 1)
                .rotationEffect(.degrees(isVideo ? 0 : zoomState.rotationAngle), anchor: .center)
                .animation(.easeInOut(duration: 0.2), value: zoomState.rotationAngle)
                .padding(.top, screenInsets.top)
                .padding(.bottom, screenInsets.bottom)
                .padding(.leading, screenInsets.leading)
                .padding(.trailing, screenInsets.trailing)
                .scaleEffect(max(0.1, zoomState.totalZoom + zoomState.currentZoom))
                .offset(x: zoomState.totalOffset.width + zoomState.currentOffset.width, y: zoomState.totalOffset.height + zoomState.currentOffset.height)
                .simultaneousGesture(
                    MagnificationGesture()
                        .onChanged { value in
                            zoomState.currentZoom = value - 1
                        }
                        .onEnded { value in
                            zoomState.totalZoom += zoomState.currentZoom
                            zoomState.currentZoom = 0
                            if zoomState.totalZoom <= 1.0 {
                                withAnimation(.spring()) {
                                    zoomState.totalZoom = 1.0
                                    zoomState.totalOffset = .zero
                                }
                            // Cambio 3: Reducir zoom máximo a 3x (downsampling causa pixelación visible a 5x)
                            } else if zoomState.totalZoom > 3.0 {
                                withAnimation(.spring()) {
                                    zoomState.totalZoom = 3.0
                                }
                            }
                        }
                )
                .simultaneousGesture(
                    DragGesture()
                        .onChanged { value in
                            if zoomState.totalZoom > 1.0 {
                                zoomState.currentOffset = value.translation
                            }
                        }
                        .onEnded { value in
                            if zoomState.totalZoom > 1.0 {
                                zoomState.totalOffset.width += zoomState.currentOffset.width
                                zoomState.totalOffset.height += zoomState.currentOffset.height
                                zoomState.currentOffset = .zero
                            }
                        }
                )
                .gesture(TapGesture().onEnded { onClose() }, including: isVideo ? .subviews : .all)
            
            if showUI {
                VStack {
                    HStack(alignment: .top) {
                        if showMetadataOverlay {
                            ClownsharkSamplerHUDView(url: url, onClose: {
                                withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
                                    showMetadataOverlay = false
                                }
                            })
                            .padding(.leading, 12)
                            .padding(.top, 12)
                            .transition(.asymmetric(
                                insertion: .opacity.combined(with: .scale(scale: 0.95, anchor: .topLeading)),
                                removal: .opacity
                            ))
                        }
                        
                        Spacer()
                        Button(action: { 
                            if zoomState.rotationAngle != 0.0 {
                                withAnimation(nil) { zoomState.rotationAngle = 0.0 }
                            } else {
                                onClose() 
                            }
                        }) {
                            Image(systemName: "xmark.circle.fill")
                                .font(.largeTitle)
                                .foregroundColor(.white)
                                .padding()
                        }
                        .buttonStyle(PlainButtonStyle())
                        .keyboardShortcut(.escape, modifiers: [])
                    }
                    Spacer()
                    HStack {
                        Spacer()
                        if !isVideo, let image = nsImage {
                            Text("\(Int(image.size.width)) × \(Int(image.size.height))")
                                .font(.system(size: 14, weight: .medium, design: .monospaced))
                                .foregroundColor(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.black.opacity(0.6))
                                .cornerRadius(8)
                                .padding()
                        }
                    }
                }
                .padding(.top, screenInsets.top)
                .padding(.bottom, screenInsets.bottom)
                .padding(.leading, screenInsets.leading)
                .padding(.trailing, screenInsets.trailing)
            } else {
                // Invisible button to capture Escape when UI is hidden
                Button(action: { onClose() }) { Text("") }
                    .keyboardShortcut(.escape, modifiers: [])
                    .opacity(0)
            }
            
            if showUI && isVideo {
                VStack(alignment: .trailing, spacing: 6) {
                    Spacer()
                    if showVideoControls {
                        VideoControlsPanel(adjustments: videoAdjustmentsBinding,
                                           speed: $videoSpeed,
                                           isMuted: isVideoMuted,
                                           toggleMute: { toggleMute() })
                    }
                    VideoTransportBar(player: videoPlayer,
                                      isMuted: isVideoMuted,
                                      speed: videoSpeed,
                                      toggleMute: { toggleMute() },
                                      cycleSpeed: { cycleVideoSpeed() },
                                      toggleAdjustments: { showVideoControls.toggle() },
                                      review: videoReview,
                                      saveFrame: { saveVideoFrame() },
                                      exportRange: { exportVideoRange(reencode: false) })
                }
                .frame(maxWidth: 560)
                .padding(.bottom, max(screenInsets.bottom - 12, 4))
            }

            Button(action: { showUI.toggle() }) { Text("") }
                .keyboardShortcut(KeyEquivalent("\t"), modifiers: [])
                .opacity(0)
            
            Button(action: { navigateImage(-1) }) { Text("") }
                .keyboardShortcut(.leftArrow, modifiers: [])
                .opacity(0)
            
            Button(action: { navigateImage(1) }) { Text("") }
                .keyboardShortcut(.rightArrow, modifiers: [])
                .opacity(0)
                
            Button(action: { navigateImage(-1) }) { Text("") }
                .keyboardShortcut(.upArrow, modifiers: [])
                .opacity(0)
            
            Button(action: { navigateImage(1) }) { Text("") }
                .keyboardShortcut(.downArrow, modifiers: [])
                .opacity(0)
                
            Button(action: { withAnimation(nil) { zoomState.rotationAngle = 0.0 } }) { Text("") }
                .keyboardShortcut(.delete, modifiers: [])
                .opacity(0)
                
            Button(action: { isInverted.toggle() }) { Text("") }
                .keyboardShortcut("i", modifiers: [.command])
                .opacity(0)

            Button(action: { toggleMetadataOverlay() }) { Text("") }
                .keyboardShortcut("i", modifiers: [.option])
                .opacity(0)
                
            Button(action: { isFlippedHorizontal.toggle() }) { Text("") }
                .keyboardShortcut("h", modifiers: [.command])
                .opacity(0)
                
            Button(action: { isBlackAndWhite.toggle() }) { Text("") }
                .keyboardShortcut("b", modifiers: [.command])
                .opacity(0)
                
            Button(action: { copyToFavorites() }) { Text("") }
                .keyboardShortcut("m", modifiers: [.command])
                .opacity(0)

            Button(action: { cycleBackgroundColor() }) { Text("") }
                .keyboardShortcut("1", modifiers: [.command])
                .opacity(0)

            Button(action: { enterCropMode() }) { Text("") }
                .keyboardShortcut("c", modifiers: [])
                .opacity(0)

            if let message = notificationMessage {
                VStack {
                    Spacer()
                    HStack {
                        Spacer()
                        Text(message)
                            .font(.system(size: 14, weight: .medium))
                            .foregroundColor(notificationColor ?? .white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(Color.black.opacity(0.75))
                            .cornerRadius(8)
                            .padding()
                            .transition(.opacity)
                    }
                }
                .padding(.bottom, screenInsets.bottom + (isVideo ? 28 : 0))
                .padding(.trailing, screenInsets.trailing)
            }
        }
        .contextMenu {
            if let session = session {
                Button {
                    onClose()
                    session.moveItem(url)
                } label: {
                    Label("Move To...", systemImage: "folder")
                }
                Divider()
                if isVideo {
                    Button { saveVideoFrame() } label: {
                        Label("Guardar fotograma (F)", systemImage: "camera")
                    }
                    Button { copyVideoFrame() } label: {
                        Label("Copiar fotograma (⌘C)", systemImage: "doc.on.doc")
                    }
                    Divider()
                    Button { videoReview.markIn() } label: { Text("Marcar entrada (I)") }
                    Button { videoReview.markOut() } label: { Text("Marcar salida (O)") }
                    if videoReview.hasMarks {
                        Button { videoReview.clearMarks() } label: { Text("Borrar marcas (X)") }
                        Button { exportVideoRange(reencode: false) } label: {
                            Label("Exportar tramo sin recomprimir (E)", systemImage: "scissors")
                        }
                        Button { exportVideoRange(reencode: true) } label: { Text("Exportar tramo recomprimido (⇧E)") }
                    }
                    Divider()
                }
                if !isVideo {
                Button { session.openWithKrita(url) } label: {
                    Label("Open with Krita", systemImage: "paintpalette")
                }
                Button { session.openWithLightroom(url) } label: {
                    Label("Open with Lightroom", systemImage: "camera.aperture")
                }
                Button { session.openWithPhotoshop(url) } label: {
                    Label("Open with Photoshop", systemImage: "wand.and.stars")
                }
                Divider()
                }
                Button { session.findInFinder(url) } label: {
                    Label("Find in Finder", systemImage: "magnifyingglass")
                }
                Button {
                    onClose()
                    session.promptSingleRename(for: url)
                } label: {
                    Label("Rename...", systemImage: "pencil.line")
                }
                Divider()
                Button {
                    onClose()
                    session.propertiesURL = url
                    session.isShowingProperties = true
                } label: {
                    Label("Properties", systemImage: "info.circle")
                }
            }
        }
    }

    // MARK: - Modo recorte

    private func enterCropMode() {
        guard !isVideo else { return }
        guard gifFrames == nil else {
            showNotification("⚠️ Animated GIFs cannot be cropped")
            NSSound.beep()
            return
        }
        guard nsImage != nil else { return }
        zoomState.reset()
        zoomState.monitorsEnabled = false
        isCropping = true
    }

    private func exitCropMode() {
        isCropping = false
        zoomState.monitorsEnabled = true
        ImmersiveWindowController.shared.ensureKeyWindow()
    }

    private func finishCrop(backup: URL) {
        exitCropMode()
        isFlippedHorizontal = false
        ThumbnailCache.shared.remove(for: url)
        nsImage = nil
        loadImage(from: url)
        onImageEdited?(url, backup)
        showNotification("✅ Image cropped")
        ImmersiveWindowController.shared.ensureKeyWindow()
    }

    private func installNavigationKeyMonitor() {
        guard !navigationKeyMonitor.isInstalled else { return }
        navigationKeyMonitor.install(.keyDown) { event in
            // Si está en modo recorte, dejar que CropEditorView maneje sus propios atajos
            guard !self.isCropping else { return event }

            let flags = event.modifierFlags
            let isCommand = flags.contains(.command)
            let isOption = flags.contains(.option)
            let isControl = flags.contains(.control)

            // Video: ⇧←/⇧→ saltan 2 s; , y . avanzan fotograma a fotograma
            if !isCommand && !isOption && !isControl
                && FileItem.isVideoURL(self.session?.fullScreenImageURL ?? self.url) {
                let isShift = flags.contains(.shift)
                if self.handleVideoReviewKey(event, isShift: isShift) { return nil }
                switch event.keyCode {
                case 123 where isShift, 124 where isShift:
                    self.skipVideo(by: event.keyCode == 123 ? -2 : 2)
                    return nil
                case 43, 47: // , y .
                    self.videoPlayer.pause()
                    self.videoPlayer.currentItem?.step(byCount: event.keyCode == 43 ? -1 : 1)
                    return nil
                default:
                    break
                }
            }

            // Navegación con flechas, Escape o 'c' sin modificadores de comando/opción/control
            if !isCommand && !isOption && !isControl {
                switch event.keyCode {
                case 123, 126: // Flecha izquierda (123) o Flecha arriba (126)
                    self.navigateImage(-1)
                    return nil
                case 124, 125: // Flecha derecha (124) o Flecha abajo (125)
                    self.navigateImage(1)
                    return nil
                case 53: // Escape
                    self.onClose()
                    return nil
                case 46, 0, 1: // M: sonido, A: ajustes, S: velocidad (solo video)
                    guard FileItem.isVideoURL(self.session?.fullScreenImageURL ?? self.url) else { break }
                    if event.keyCode == 46 {
                        self.toggleMute()
                    } else if event.keyCode == 0 {
                        self.showUI = true
                        self.showVideoControls.toggle()
                    } else {
                        self.cycleVideoSpeed()
                    }
                    return nil
                case 8: // Tecla 'c'
                    self.enterCropMode()
                    return nil
                case 49: // Barra espaciadora: pausa/reproduce en video, cierra en imagen
                    if FileItem.isVideoURL(self.session?.fullScreenImageURL ?? self.url) {
                        if self.videoPlayer.timeControlStatus == .paused {
                            self.videoPlayer.play()
                        } else {
                            self.videoPlayer.pause()
                        }
                        return nil
                    }
                    self.onClose()
                    return nil
                case 99: // F3 - Copiar prompt pp13 de ComfyUI
                    self.copyPP13Prompt()
                    return nil
                case 122: // F1 - Copiar al otro panel en Split View
                    if let onCopyToOtherPane = self.onCopyToOtherPane {
                        let targetURL = self.session?.fullScreenImageURL ?? self.url
                        onCopyToOtherPane(targetURL) { message in
                            self.showNotification(message)
                        }
                        return nil
                    }
                default:
                    break
                }
            } else if isCommand && !isOption && !isControl {
                if event.keyCode == 13 { // ⌘W
                    self.onClose()
                    return nil
                }
                if event.keyCode == 31 { // ⌘O - abrir en Photoshop
                    let targetURL = self.session?.fullScreenImageURL ?? self.url
                    if !FileItem.isVideoURL(targetURL) {
                        self.session?.openWithPhotoshop(targetURL)
                    }
                    return nil
                }
                if event.keyCode == 8 { // ⌘C - copiar imagen al portapapeles
                    if FileItem.isVideoURL(self.session?.fullScreenImageURL ?? self.url) {
                        self.copyVideoFrame()
                    } else {
                        self.copyImageToClipboard()
                    }
                    return nil
                }
            } else if isOption && !isCommand && !isControl {
                // Atajo Option + I: alternar metadatos de ClownsharKSampler
                if event.keyCode == 34 || event.charactersIgnoringModifiers?.lowercased() == "i" {
                    self.toggleMetadataOverlay()
                    return nil
                }
            }

            return event
        }
    }

    private func toggleMetadataOverlay() {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) {
            showMetadataOverlay.toggle()
            if showMetadataOverlay {
                showUI = true
            }
        }
    }

    private func loadImage(from url: URL) {
        loader.cancel()
        // El video lo carga VideoPlayerView
        guard !FileItem.isVideoURL(url) else { return }
        // Downsampling adaptativo a resolución de pantalla (optimiza RAM y latencia sin perder calidad)
        let screenSize = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1920, height: 1080)
        let scale = NSScreen.main?.backingScaleFactor ?? 2.0

        loader.load({ isCancelled in
            let isAccessed = url.startAccessingSecurityScopedResource()
            defer { if isAccessed { url.stopAccessingSecurityScopedResource() } }

            if GIFAnimator.isGIF(url), let frames = GIFAnimator.extractFrames(from: url, isCancelled: isCancelled) {
                return .gif(frames)
            }
            guard !isCancelled() else { return nil }
            // Fallback final: si todo falla, cargar imagen completa (raro)
            return (Self.downsample(imageAt: url, to: screenSize, scale: scale) ?? NSImage(contentsOf: url)).map { .image($0) }
        }, deliver: { content in
            switch content {
            case .image(let image):
                nsImage = image
            case .gif(let frames):
                gifFrames = frames
                currentFrameIndex = 0
                gifTicker.start(frames) { currentFrameIndex = $0 }
            }
        })
    }
    
    private func copyToFavorites() {
        guard let favoritesURL = AppSettings.shared.favoritesURL else {
            showNotification("⚠️ Primero configura la ruta de Favoritos en la configuración")
            NSSound.beep()
            return
        }
        
        let destAccessed = favoritesURL.startAccessingSecurityScopedResource()
        defer { if destAccessed { favoritesURL.stopAccessingSecurityScopedResource() } }
        
        let sourceAccessed = url.startAccessingSecurityScopedResource()
        defer { if sourceAccessed { url.stopAccessingSecurityScopedResource() } }
        
        let fm = FileManager.default
        let originalName = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        
        var finalURL = favoritesURL.appendingPathComponent(url.lastPathComponent)
        var counter = 1
        var suffix = ""
        while fm.fileExists(atPath: finalURL.path) {
            suffix = "_\(counter)"
            let newName = ext.isEmpty ? "\(originalName)\(suffix)" : "\(originalName)\(suffix).\(ext)"
            finalURL = favoritesURL.appendingPathComponent(newName)
            counter += 1
        }
        
        // Check for associated RAW file
        var rawSourceURL: URL? = nil
        let possibleRawExtensions = ["cr2", "CR2", "raf", "RAF", "raw", "RAW", "nef", "NEF", "arw", "ARW"]
        for rawExt in possibleRawExtensions {
            let tempRawURL = url.deletingPathExtension().appendingPathExtension(rawExt)
            if fm.fileExists(atPath: tempRawURL.path) {
                rawSourceURL = tempRawURL
                break
            }
        }
        
        var finalRawURL: URL? = nil
        if let rawSrc = rawSourceURL {
            let rawExt = rawSrc.pathExtension
            let newRawName = "\(originalName)\(suffix).\(rawExt)"
            finalRawURL = favoritesURL.appendingPathComponent(newRawName)
        }
        
        do {
            try fm.copyItem(at: url, to: finalURL)
            if let rawSrc = rawSourceURL, let rawDest = finalRawURL {
                try fm.copyItem(at: rawSrc, to: rawDest)
                showNotification("✅ Copiado a Favoritos (+ RAW)")
            } else {
                showNotification("✅ Copiado a Favoritos")
            }
        } catch {
            print("Error copying to favorites: \(error)")
            showNotification("❌ Error al copiar")
            NSSound.beep()
        }
    }
    
    private func copyImageToClipboard() {
        let targetURL = session?.fullScreenImageURL ?? url
        DispatchQueue.global(qos: .userInitiated).async {
            let image = NSImage(contentsOf: targetURL)
            DispatchQueue.main.async {
                if let image {
                    let pasteboard = NSPasteboard.general
                    pasteboard.clearContents()
                    pasteboard.writeObjects([image])
                    self.showNotification("Imagen copiada", color: .green)
                } else {
                    self.showNotification("No se pudo copiar la imagen", color: .red)
                }
            }
        }
    }

    private func copyPP13Prompt() {
        let targetURL = session?.fullScreenImageURL ?? url
        DispatchQueue.global(qos: .userInitiated).async {
            let prompt = ComfyUIMetadataParser.extractGenerationMetadata(from: targetURL)?
                .pp13Prompt?.trimmingCharacters(in: .whitespacesAndNewlines)
            DispatchQueue.main.async {
                if let prompt, !prompt.isEmpty {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(prompt, forType: .string)
                    self.showNotification("Imagen copiada", color: .green)
                } else {
                    self.showNotification("No tiene texto", color: .red)
                }
            }
        }
    }

    private func showNotification(_ message: String, color: Color? = nil) {
        withAnimation {
            notificationMessage = message
            notificationColor = color
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            withAnimation {
                if notificationMessage == message {
                    notificationMessage = nil
                }
            }
        }
    }

    private func cycleBackgroundColor() {
        backgroundColorIndex = (backgroundColorIndex + 1) % backgroundColors.count
        let colorNames = ["Black", "75% Black", "Gray", "25% Black", "White"]
        showNotification("🎨 \(colorNames[backgroundColorIndex])")
    }

    // Cambio 2A: Downsampling adaptativo para prevenir OOM (93% reducción de RAM)
    private static func downsample(imageAt url: URL, to pointSize: CGSize, scale: CGFloat) -> NSImage? {
        let options: [CFString: Any] = [
            kCGImageSourceThumbnailMaxPixelSize: max(pointSize.width, pointSize.height) * scale,
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true
        ]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }
        return NSImage(cgImage: cgImage, size: NSZeroSize)
    }
}



// MARK: - Compare Mode

struct CompareImagePanel: View {
    let url: URL
    let isInverted: Bool
    let isBlackAndWhite: Bool
    let isFlippedHorizontal: Bool

    @State private var nsImage: NSImage?
    @State private var gifFrames: [GIFFrame]?
    @State private var currentFrameIndex: Int = 0
    @State private var gifTicker = GIFTicker()
    @State private var loader = LatestLoader()

    var body: some View {
        ZStack {
            Color.black
            imageContent
            VStack {
                Spacer()
                Text(url.lastPathComponent)
                    .font(.system(size: 12))
                    .foregroundColor(.white.opacity(0.7))
                    .padding(.bottom, 8)
            }
        }
        .onAppear { loadImage(from: url) }
        .onDisappear {
            loader.cancel()
            gifTicker.stop()
        }
    }

    @ViewBuilder
    private var imageContent: some View {
        if let frames = gifFrames, !frames.isEmpty {
            let frame = Image(nsImage: NSImage(cgImage: frames[currentFrameIndex].cgImage, size: .zero))
            applyEffects(to: frame)
        } else if let image = nsImage {
            applyEffects(to: Image(nsImage: image))
        } else {
            ProgressView().controlSize(.large)
        }
    }

    @ViewBuilder
    private func applyEffects(to image: Image) -> some View {
        let base = image.resizable().scaledToFit()
            .scaleEffect(x: isFlippedHorizontal ? -1 : 1, y: 1)
        if isInverted && isBlackAndWhite {
            base.colorInvert().grayscale(1.0)
        } else if isInverted {
            base.colorInvert()
        } else if isBlackAndWhite {
            base.grayscale(1.0)
        } else {
            base
        }
    }

    private func loadImage(from url: URL) {
        loader.load({ isCancelled in
            if GIFAnimator.isGIF(url), let frames = GIFAnimator.extractFrames(from: url, isCancelled: isCancelled) {
                return .gif(frames)
            }
            guard !isCancelled() else { return nil }
            return NSImage(contentsOf: url).map { .image($0) }
        }, deliver: { content in
            switch content {
            case .image(let image):
                nsImage = image
            case .gif(let frames):
                gifFrames = frames
                currentFrameIndex = 0
                gifTicker.start(frames) { currentFrameIndex = $0 }
            }
        })
    }
}

struct CompareView: View {
    let urlA: URL
    let urlB: URL
    let onClose: () -> Void

    @State private var isInverted = false
    @State private var isBlackAndWhite = false
    @State private var isFlippedHorizontal = false

    var body: some View {
        let insets = ScreenInsets.current(for: ImmersiveWindowController.shared.window)
        ZStack {
            Color.black.ignoresSafeArea()
            HStack(spacing: 0) {
                CompareImagePanel(url: urlA,
                                  isInverted: isInverted,
                                  isBlackAndWhite: isBlackAndWhite,
                                  isFlippedHorizontal: isFlippedHorizontal)
                Rectangle().fill(Color.gray.opacity(0.5)).frame(width: 2)
                CompareImagePanel(url: urlB,
                                  isInverted: isInverted,
                                  isBlackAndWhite: isBlackAndWhite,
                                  isFlippedHorizontal: isFlippedHorizontal)
            }
            .padding(.top, insets.top)
            .padding(.bottom, insets.bottom)
            .padding(.leading, insets.leading)
            .padding(.trailing, insets.trailing)

            VStack {
                HStack {
                    Spacer()
                    Button(action: onClose) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.largeTitle).foregroundColor(.white).padding()
                    }
                    .buttonStyle(PlainButtonStyle())
                    .keyboardShortcut(.escape, modifiers: [])
                }
                Spacer()
            }
            .padding(.top, insets.top)
            .padding(.bottom, insets.bottom)
            .padding(.leading, insets.leading)
            .padding(.trailing, insets.trailing)
            Button { isInverted.toggle() } label: { Text("") }
                .keyboardShortcut("i", modifiers: [.command]).opacity(0)
            Button { isBlackAndWhite.toggle() } label: { Text("") }
                .keyboardShortcut("b", modifiers: [.command]).opacity(0)
            Button { isFlippedHorizontal.toggle() } label: { Text("") }
                .keyboardShortcut("h", modifiers: [.command]).opacity(0)
        }
    }
}

struct RubberBandSelectionGesture: ViewModifier {
    @Binding var selectedItemURLs: Set<URL>
    @Binding var activeItemURL: URL?
    let folderContents: [FileItem]
    let columns: Int
    let viewportWidth: CGFloat
    let isList: Bool

    @State private var dragStart: CGPoint?
    @State private var dragCurrent: CGPoint?
    @State private var dragInitialSelection: Set<URL> = []

    func body(content: Content) -> some View {
        content
            .overlay {
                rubberBandOverlay
                    .allowsHitTesting(false)
            }
            .gesture(
                DragGesture(minimumDistance: 5)
                    .onChanged { value in
                        if dragStart == nil {
                            dragStart = value.startLocation
                            dragInitialSelection = NSEvent.modifierFlags.contains(.command) || NSEvent.modifierFlags.contains(.shift)
                                ? selectedItemURLs
                                : []
                        }
                        dragCurrent = value.location
                        applySelectionFromDrag()
                    }
                    .onEnded { _ in
                        dragStart = nil
                        dragCurrent = nil
                        dragInitialSelection = []
                    }
            )
    }

    @ViewBuilder
    private var rubberBandOverlay: some View {
        if let start = dragStart, let current = dragCurrent {
            let rect = dragRect(from: start, to: current)
            Rectangle()
                .fill(Color.blue.opacity(0.2))
                .border(Color.blue, width: 1)
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)
        }
    }

    private func dragRect(from start: CGPoint, to current: CGPoint) -> CGRect {
        CGRect(
            x: min(start.x, current.x),
            y: min(start.y, current.y),
            width: abs(current.x - start.x),
            height: abs(current.y - start.y)
        )
    }

    private func applySelectionFromDrag() {
        guard let start = dragStart, let current = dragCurrent else { return }
        let rect = dragRect(from: start, to: current)
        let newSelection = selection(for: rect)

        guard newSelection != selectedItemURLs else { return }
        selectedItemURLs = newSelection
        if let first = newSelection.first {
            activeItemURL = first
        }
    }

    private func selection(for rect: CGRect) -> Set<URL> {
        var result = dragInitialSelection
        let itemCount = folderContents.count
        guard itemCount > 0, columns > 0 else { return result }

        let cellW = GridLayout.cellWidth(viewportWidth: viewportWidth, columns: columns)
        let cellHeight = GridLayout.cellHeight(isList: isList)
        let rowStride = cellHeight + GridLayout.rowSpacing(isList: isList)
        let colStride = cellW + GridLayout.spacing
        let scrollMinY = GridScrollOffset.contentMinY

        let minRow = max(0, Int(floor((rect.minY - scrollMinY - GridLayout.padding - cellHeight) / rowStride)))
        let maxRow = min((itemCount - 1) / columns, Int(floor((rect.maxY - scrollMinY - GridLayout.padding) / rowStride)))
        guard minRow <= maxRow else { return result }

        let minCol = max(0, Int(floor((rect.minX - GridLayout.padding - cellW) / colStride)))
        let maxCol = min(columns - 1, Int(floor((rect.maxX - GridLayout.padding) / colStride)))
        guard minCol <= maxCol else { return result }

        for row in minRow...maxRow {
            for col in minCol...maxCol {
                let index = row * columns + col
                guard index < itemCount else { continue }
                let frame = GridLayout.frame(
                    forIndex: index,
                    columns: columns,
                    viewportWidth: viewportWidth,
                    scrollMinY: scrollMinY,
                    isList: isList
                )
                if rect.intersects(frame) {
                    result.insert(folderContents[index].url)
                }
            }
        }
        return result
    }
}

extension View {
    func rubberBandSelection(
        selectedItemURLs: Binding<Set<URL>>,
        activeItemURL: Binding<URL?>,
        folderContents: [FileItem],
        columns: Int,
        viewportWidth: CGFloat,
        isList: Bool
    ) -> some View {
        modifier(RubberBandSelectionGesture(
            selectedItemURLs: selectedItemURLs,
            activeItemURL: activeItemURL,
            folderContents: folderContents,
            columns: columns,
            viewportWidth: viewportWidth,
            isList: isList
        ))
    }
}

struct GridItemCell: View {
    let item: FileItem
    let isSelected: Bool
    @Binding var selectedItemURLs: Set<URL>
    @Binding var activeItemURL: URL?
    @Binding var fullScreenImageURL: URL?
    @Binding var currentSortOrder: SortOrder
    let loadFolderAction: (URL) -> Void
    let moveItemAction: (URL) -> Void
    let createNewFolderAction: () -> Void
    let newFolderWithSelectionAction: () -> Void
    let openWithKritaAction: (URL) -> Void
    let openWithLightroomAction: (URL) -> Void
    let openWithPhotoshopAction: (URL) -> Void
    let findInFinderAction: (URL) -> Void
    let renameItemAction: (URL) -> Void
    let showPropertiesAction: (URL) -> Void
    let isBookmarked: Bool
    let toggleBookmarkAction: () -> Void
    let isSingleSelection: Bool
    let performDropAction: ([NSItemProvider], URL) -> Void
    let onDragStart: (URL) -> Void
    let updateSelectionAnchorAction: (URL) -> Void
    let isActive: Bool
    let canCompare: Bool
    let compareAction: () -> Void
    var setTagColorAction: ((URL, FinderColor?) -> Void)? = nil
    var onActivatePane: (() -> Void)? = nil
    var onItemClick: ((FileItem) -> Void)? = nil
    var isListRow: Bool = false
    /// Ancho de la fila en modo lista: decide qué columnas caben.
    var rowWidth: CGFloat = 0

    @State private var isTargeted: Bool = false

    @ViewBuilder
    private func icon(side: CGFloat) -> some View {
        if item.isDirectory {
            Image(systemName: "folder.fill")
                .resizable()
                .scaledToFit()
                .frame(width: side * 0.625, height: side * 0.625)
                .foregroundColor(item.tagColor?.color ?? .gray)
                .frame(width: isListRow ? side : nil)
        } else {
            FileItemView(item: item, side: side)
        }
    }

    private var nameText: some View {
        Text(item.url.lastPathComponent)
            .lineLimit(1)
            .truncationMode(.middle)
    }

    @ViewBuilder
    private var cellContent: some View {
        if isListRow {
            HStack(spacing: 8) {
                icon(side: 26)
                nameText
                    .font(.system(size: 12))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Group {
                    if rowWidth > 560 {
                        Text(item.isDirectory ? "Carpeta" : item.url.pathExtension.uppercased())
                            .frame(width: 60, alignment: .leading)
                    }
                    if rowWidth > 320 {
                        Text(item.isDirectory ? "—" : ByteCountFormatter.string(fromByteCount: item.fileSize, countStyle: .file))
                            .frame(width: 70, alignment: .trailing)
                    }
                    // La misma fecha por la que ordena "Order by date"
                    if rowWidth > 440 {
                        Text(item.creationDate.formatted(date: .numeric, time: .shortened))
                            .frame(width: 120, alignment: .trailing)
                    }
                }
                .font(.system(size: 11).monospacedDigit())
                .foregroundColor(.secondary)
                .lineLimit(1)
            }
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack {
                icon(side: 80)
                nameText.font(.caption)
            }
            .padding(8)
        }
    }

    var body: some View {
        cellContent
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(isSelected ? Color.blue.opacity(0.2) : Color.clear)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(isSelected ? Color.blue : Color.clear, lineWidth: 2)
        )
        .help(item.url.lastPathComponent)
        .contentShape(Rectangle())
        .onTapGesture {
            onActivatePane?()
            if let onItemClick = onItemClick {
                onItemClick(item)
            } else {
                if NSEvent.modifierFlags.contains(.command) || NSEvent.modifierFlags.contains(.shift) {
                    if selectedItemURLs.contains(item.url) {
                        selectedItemURLs.remove(item.url)
                    } else {
                        selectedItemURLs.insert(item.url)
                    }
                } else {
                    selectedItemURLs = [item.url]
                }
                activeItemURL = item.url
                updateSelectionAnchorAction(item.url)
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: GridLayout.cellHeight(isList: isListRow))
        .contextMenu {
            Button { currentSortOrder = .name } label: {
                Label("Order by name", systemImage: currentSortOrder == .name ? "checkmark" : "")
            }
            Button { currentSortOrder = .date } label: {
                Label("Order by date", systemImage: currentSortOrder == .date ? "checkmark" : "")
            }
            Button { currentSortOrder = .size } label: {
                Label("Order by size", systemImage: currentSortOrder == .size ? "checkmark" : "")
            }
            Divider()
            Button { moveItemAction(item.url) } label: {
                Label("Move To...", systemImage: "folder")
            }
            Button { createNewFolderAction() } label: {
                Label("New Folder", systemImage: "folder.badge.plus")
            }
            if !selectedItemURLs.isEmpty {
                Button { newFolderWithSelectionAction() } label: {
                    Label("New Folder with Selection (\(selectedItemURLs.count) items)", systemImage: "folder.badge.plus")
                }
            }
            if item.isDirectory {
                Divider()
                Menu {
                    Button {
                        setTagColorAction?(item.url, nil)
                    } label: {
                        HStack {
                            Text("Sin color")
                            if item.tagColor == nil {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                    Divider()
                    ForEach(FinderColor.allCases) { fColor in
                        Button {
                            setTagColorAction?(item.url, fColor)
                        } label: {
                            HStack {
                                Label(fColor.localizedName, systemImage: item.tagColor == fColor ? "checkmark.circle.fill" : "circle.fill")
                            }
                        }
                    }
                } label: {
                    Label("Color de etiqueta...", systemImage: "tag")
                }
                Button { toggleBookmarkAction() } label: {
                    Label(isBookmarked ? "Remove from Bookmarks" : "Add to Bookmarks", systemImage: isBookmarked ? "bookmark.slash" : "bookmark")
                }
            }
            if !item.isDirectory {
                Divider()
                Button { openWithKritaAction(item.url) } label: {
                    Label("Open with Krita", systemImage: "paintpalette")
                }
                Button { openWithLightroomAction(item.url) } label: {
                    Label("Open with Lightroom", systemImage: "camera.aperture")
                }
                Button { openWithPhotoshopAction(item.url) } label: {
                    Label("Open with Photoshop", systemImage: "wand.and.stars")
                }
            }
            if canCompare {
                Divider()
                Button { compareAction() } label: {
                    Label("Compare", systemImage: "square.split.2x1")
                }
            }
            Divider()
            Button { findInFinderAction(item.url) } label: {
                Label("Find in Finder", systemImage: "magnifyingglass")
            }
            Button { TerminalLauncher.open(at: item.isDirectory ? item.url : item.url.deletingLastPathComponent()) } label: {
                Label("Abrir Terminal aquí", systemImage: "terminal")
            }
            Button { renameItemAction(item.url) } label: {
                Label(selectedItemURLs.count > 1 && selectedItemURLs.contains(item.url) ? "Rename \(selectedItemURLs.count) Items..." : "Rename...", systemImage: "pencil.line")
            }
            if !item.isDirectory {
                Divider()
                Button { showPropertiesAction(item.url) } label: {
                    Label("Properties", systemImage: "info.circle")
                }
                .disabled(!isSingleSelection)
            }
        }
        .onDrag {
            onActivatePane?()
            if !selectedItemURLs.contains(item.url) {
                selectedItemURLs = [item.url]
                activeItemURL = item.url
            }
            onDragStart(item.url)
            return NSItemProvider(object: item.url as NSURL)
        }
        .onDrop(of: [.fileURL], isTargeted: $isTargeted) { providers in
            // Sobre un archivo equivale a soltar en la carpeta que se está viendo.
            performDropAction(providers, item.isDirectory ? item.url : item.url.deletingLastPathComponent())
            return true
        }
    }
}




enum GridLayout {
    static let padding: CGFloat = 16
    static let spacing: CGFloat = 16
    static func cellHeight(isList: Bool) -> CGFloat { isList ? 30 : 110 }
    static func rowSpacing(isList: Bool) -> CGFloat { isList ? 2 : spacing }
    static let columnWidthDivisor: CGFloat = 116

    static func columnCount(for viewportWidth: CGFloat) -> Int {
        max(1, Int(viewportWidth / columnWidthDivisor))
    }

    static func cellWidth(viewportWidth: CGFloat, columns: Int) -> CGFloat {
        (viewportWidth - padding * 2 - spacing * CGFloat(columns - 1)) / CGFloat(columns)
    }

    static func frame(forIndex index: Int, columns: Int, viewportWidth: CGFloat, scrollMinY: CGFloat, isList: Bool) -> CGRect {
        let cellHeight = cellHeight(isList: isList)
        let cellW = cellWidth(viewportWidth: viewportWidth, columns: columns)
        let row = index / columns
        let col = index % columns
        let x = padding + CGFloat(col) * (cellW + spacing)
        let y = scrollMinY + padding + CGFloat(row) * (cellHeight + rowSpacing(isList: isList))
        return CGRect(x: x, y: y, width: cellW, height: cellHeight)
    }
}

enum GridScrollOffset {
    static var contentMinY: CGFloat = 0
}

private struct IsScrollingKey: EnvironmentKey {
    static let defaultValue: Bool = false
}

extension EnvironmentValues {
    var isScrolling: Bool {
        get { self[IsScrollingKey.self] }
        set { self[IsScrollingKey.self] = newValue }
    }
}

class ContextMenuHandler: NSObject {
    var session: BrowserSession?
    var sidebarManager: SidebarManager?
    var crossPaneAction: (() -> Void)?

    @objc func sortByName() {
        DispatchQueue.main.async {
            self.session?.currentSortOrder = .name
        }
    }
    @objc func sortByDate() {
        DispatchQueue.main.async {
            self.session?.currentSortOrder = .date
        }
    }
    @objc func sortBySize() {
        DispatchQueue.main.async {
            self.session?.currentSortOrder = .size
        }
    }
    @objc func createNewFolder() {
        DispatchQueue.main.async {
            self.session?.createNewFolder()
        }
    }
    @objc func newFolderWithSelection() {
        DispatchQueue.main.async {
            self.session?.createNewFolderWithSelection()
        }
    }
    @objc func renameSelected() {
        DispatchQueue.main.async {
            self.session?.renameSelected()
        }
    }
    @objc func deleteSelected() {
        DispatchQueue.main.async {
            self.session?.deleteSelectedItem()
        }
    }
    @objc func selectAll() {
        DispatchQueue.main.async {
            self.session?.selectAllItems()
        }
    }
    @objc func selectAllWithFolders() {
        DispatchQueue.main.async {
            self.session?.selectAllItemsAndFolders()
        }
    }
    @objc func openWithKrita() {
        DispatchQueue.main.async {
            guard let url = self.session?.activeItemURL else { return }
            self.session?.openWithKrita(url)
        }
    }
    @objc func openWithLightroom() {
        DispatchQueue.main.async {
            guard let url = self.session?.activeItemURL else { return }
            self.session?.openWithLightroom(url)
        }
    }
    @objc func openWithPhotoshop() {
        DispatchQueue.main.async {
            guard let url = self.session?.activeItemURL else { return }
            self.session?.openWithPhotoshop(url)
        }
    }
    @objc func findInFinder() {
        DispatchQueue.main.async {
            guard let url = self.session?.activeItemURL else { return }
            self.session?.findInFinder(url)
        }
    }
    @objc func openTerminal() {
        DispatchQueue.main.async {
            guard let session = self.session else { return }
            let activeFolder = session.folderContents.first { $0.url == session.activeItemURL && $0.isDirectory }?.url
            guard let folder = activeFolder ?? session.currentFolderURL else { return }
            TerminalLauncher.open(at: folder)
        }
    }
    @objc func compare() {
        DispatchQueue.main.async {
            guard let session = self.session else { return }
            let urls = Array(session.selectedItemURLs)
                .filter { url in session.folderContents.first(where: { $0.url == url })?.isDirectory == false }
            if urls.count == 2 {
                session.compareImageURLs = urls
            }
        }
    }
    @objc func compareCrossPane() {
        DispatchQueue.main.async { self.crossPaneAction?() }
    }
    @objc func undoLastAction() {
        DispatchQueue.main.async {
            self.session?.undoLastAction()
        }
    }
}


enum ActivePane {
    case left
    case right
}

struct WorkspaceView: View {
    @ObservedObject var tab: WorkspaceTab
    @ObservedObject var sidebarManager: SidebarManager
    @ObservedObject private var session: BrowserSession
    @ObservedObject private var sessionRight: BrowserSession

    init(tab: WorkspaceTab, sidebarManager: SidebarManager) {
        self.tab = tab
        self.sidebarManager = sidebarManager
        self.session = tab.session
        self.sessionRight = tab.sessionRight
    }

    @State private var isShowingFolderPicker = false
    @State private var isShowingSettings = false
    private var sidebarSelection: URL? {
        get { tab.sidebarSelection }
        nonmutating set { tab.sidebarSelection = newValue }
    }
    private var sidebarSelectionBinding: Binding<URL?> {
        Binding(get: { tab.sidebarSelection }, set: { tab.sidebarSelection = $0 })
    }
    private var sidebarSelectionRight: URL? {
        get { tab.sidebarSelectionRight }
        nonmutating set { tab.sidebarSelectionRight = newValue }
    }
    private var sidebarSelectionRightBinding: Binding<URL?> {
        Binding(get: { tab.sidebarSelectionRight }, set: { tab.sidebarSelectionRight = $0 })
    }
    private var isSplitViewEnabled: Bool {
        get { tab.isSplitViewEnabled }
        nonmutating set { tab.isSplitViewEnabled = newValue }
    }
    private var activePane: ActivePane {
        get { tab.activePane }
        nonmutating set { tab.activePane = newValue }
    }
    @State private var crossPaneCompareURLs: [URL]? = nil
    @State private var sidebarWidth: CGFloat = 160
    @State private var startingWidth: CGFloat = 160
    @State private var isResizingSidebar = false
    @State private var isCursorPushed = false
    @State private var isSwappingPanes = false

    enum FocusField: Hashable {
        case filterInputLeft
        case filterInputRight
    }
    @FocusState private var focusedField: FocusField?

    private var crossPaneSelectedImages: [URL]? {
        guard isSplitViewEnabled else { return nil }
        let leftImgs = session.selectedItemURLs.filter { url in
            if let found = session.folderContents.first(where: { $0.url == url }) {
                return !found.isDirectory && found.isImage
            }
            return false
        }
        let rightImgs = sessionRight.selectedItemURLs.filter { url in
            if let found = sessionRight.folderContents.first(where: { $0.url == url }) {
                return !found.isDirectory && found.isImage
            }
            return false
        }
        guard leftImgs.count == 1, rightImgs.count == 1 else { return nil }
        return [leftImgs.first!, rightImgs.first!]
    }

    private var activeSidebarSelectionBinding: Binding<URL?> {
        Binding<URL?>(
            get: {
                if isSplitViewEnabled && activePane == .right {
                    return sidebarSelectionRight
                } else {
                    return sidebarSelection
                }
            },
            set: { newValue in
                if isSplitViewEnabled && activePane == .right {
                    sidebarSelectionRight = newValue
                } else {
                    sidebarSelection = newValue
                }
            }
        )
    }

    private var leftPanel: some View {
        SidebarNavigationView(
            manager: sidebarManager,
            selectedFolderURL: activeSidebarSelectionBinding,
            performDropAction: { providers, destinationURL in
                handleDrop(providers, to: destinationURL, in: activeSession())
            }
        )
            .fileImporter(
                isPresented: $isShowingFolderPicker,
                allowedContentTypes: [.folder],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    if let rawURL = urls.first {
                        let secureURL = sidebarManager.makeSecureURL(rawURL)
                        if isSplitViewEnabled && activePane == .right {
                            sidebarSelectionRight = secureURL
                            sessionRight.saveBookmark(for: secureURL)
                        } else {
                            sidebarSelection = secureURL
                            session.saveBookmark(for: secureURL)
                        }
                    }
                case .failure(let error):
                    print("Error selecting folder: \(error.localizedDescription)")
                }
            }
    }
    
    

    
    
    private func copyURLToOtherPane(_ imageURL: URL, from sourceSession: BrowserSession, to destSession: BrowserSession, notify: @escaping (String) -> Void) {
        guard isSplitViewEnabled else {
            notify("⚠️ Split View no está activo")
            return
        }
        guard let sourceFolder = sourceSession.currentFolderURL,
              let destFolder = destSession.currentFolderURL else {
            notify("⚠️ Selecciona una carpeta en el otro panel")
            return
        }
        if sourceFolder == destFolder {
            notify("⚠️ Origen y destino son la misma carpeta")
            return
        }
        let manager = self.sidebarManager
        sourceSession.moveFiles(urls: [imageURL], to: destFolder, isCopy: true) {
            destSession.reloadCurrentFolder(sidebarManager: manager)
            notify("✅ Copiado a \(destFolder.lastPathComponent)")
        }
    }

    private func moveSelectionToOtherPane(direction: ActivePane, isCopy: Bool = false) {
        guard isSplitViewEnabled else { return }

        let originPane = activePane
        if (originPane == .left && direction != .right) || (originPane == .right && direction != .left) {
            return
        }

        let sourceSession = (originPane == .left) ? session : sessionRight
        let destSession = (originPane == .left) ? sessionRight : session

        guard let sourceFolder = sourceSession.currentFolderURL,
              let destFolder = destSession.currentFolderURL else { return }

        if sourceFolder == destFolder {
            sourceSession.showNotification("Cannot \(isCopy ? "copy" : "move"): Source and destination are the same folder")
            return
        }

        let urlsToMove = Array(sourceSession.selectedItemURLs)
        if urlsToMove.isEmpty { return }

        // El foco debe permanecer en el panel de origen
        activePane = originPane

        let currentTab = self.tab
        let manager = self.sidebarManager
        sourceSession.moveFiles(urls: urlsToMove, to: destFolder, isCopy: isCopy) {
            // Recargar destino ahora que los archivos ya fueron movidos
            destSession.reloadCurrentFolder(sidebarManager: manager)
            // Reafirmar el foco en el panel de origen
            currentTab.activePane = originPane
            if let activeURL = sourceSession.activeItemURL {
                sourceSession.updateMetadata(for: activeURL)
            }
        }
    }

    /// Mueve (o copia, con ⌥ al soltar) a `destination` exactamente lo que se soltó: la selección arrastrada dentro de la
    /// app, o los archivos que vienen de Finder u otra app.
    private func handleDrop(_ providers: [NSItemProvider], to destination: URL, in targetSession: BrowserSession) {
        // Leer ⌥ ahora: al terminar la carga asíncrona el usuario ya pudo soltar la tecla.
        let isCopy = NSEvent.modifierFlags.contains(.option)
        FileDrop.loadURLs(from: providers) { dropped in
            let resolved = InternalDrag.shared.resolve(dropped: dropped)
            let urls = FileDrop.droppable(resolved.urls, to: destination, isCopy: isCopy)
            guard !urls.isEmpty else { return }

            // La sesión de origen registra el undo, así que también conserva el foco.
            let source = resolved.session ?? targetSession
            activePane = (source === sessionRight) ? .right : .left

            source.moveFiles(urls: urls, to: destination, isCopy: isCopy) {
                var touched = Set(urls.map { $0.deletingLastPathComponent().standardizedFileURL.path })
                touched.insert(destination.standardizedFileURL.path)
                for pane in isSplitViewEnabled ? [session, sessionRight] : [session] {
                    if let folder = pane.currentFolderURL, touched.contains(folder.standardizedFileURL.path) {
                        pane.reloadCurrentFolder(sidebarManager: sidebarManager)
                    }
                }
            }
        }
    }

    private func reloadActivePane() {
        let active = activeSession()
        active.reloadCurrentFolder(sidebarManager: sidebarManager)
        if isSplitViewEnabled && session.currentFolderURL == sessionRight.currentFolderURL {
            let other = (active === session) ? sessionRight : session
            other.reloadCurrentFolder(sidebarManager: sidebarManager)
        }
    }

    @State private var eventMonitor = EventMonitor()

    private func setupKeyboardMonitor() {
        if !eventMonitor.isInstalled {
            eventMonitor.install(.keyDown) { event in
                let shiftPressed = event.modifierFlags.contains(.shift)
                let commandPressed = event.modifierFlags.contains(.command)
                let controlPressed = event.modifierFlags.contains(.control)
                let optionPressed = event.modifierFlags.contains(.option)
                
                // Delegar Ctrl+Tab y Ctrl+Shift+Tab al monitor de nivel ventana (ContentView)
                if controlPressed && !commandPressed && !optionPressed && event.keyCode == 48 {
                    return event
                }

                // If a filter text field is focused, do not intercept keyboard events at all,
                // except for F3 (keycode 99) and Tab (keycode 48) which resign focus.
                if focusedField == .filterInputLeft || focusedField == .filterInputRight {
                    if event.keyCode == 48 && !controlPressed {
                        focusedField = nil
                        NSApp.keyWindow?.makeFirstResponder(NSApp.keyWindow?.contentView)
                        return nil // consume event
                    }
                    if event.keyCode != 99 {
                        return event
                    }
                }

                // Allow normal typing/navigation in text input fields (e.g. rename textfields, filter textfields)
                if let responder = NSApp.keyWindow?.firstResponder {
                    let responderClassName = String(describing: type(of: responder))
                    if responderClassName.contains("Text") {
                        if event.keyCode != 99 {
                            return event
                        }
                    }
                }

                // Do not intercept grid navigation or file operations if an immersive view, sheet, or settings is active
                if self.isShowingSettings || self.session.isShowingProperties || self.sessionRight.isShowingProperties ||
                   self.session.fullScreenImageURL != nil || self.sessionRight.fullScreenImageURL != nil || 
                   self.session.compareImageURLs != nil || self.sessionRight.compareImageURLs != nil {
                    return event
                }
                
                if commandPressed, let chars = event.charactersIgnoringModifiers?.lowercased() {
                    if chars == "v" {
                        // ⌘⌥V (convención Finder) o ⌘⇧V mueven; ⌘V copia
                        let movePressed = shiftPressed || event.modifierFlags.contains(.option)
                        let target = activeSession()
                        let other = (target === session) ? sessionRight : session
                        target.pasteFromClipboard(move: movePressed) {
                            if isSplitViewEnabled { other.reloadCurrentFolder(sidebarManager: sidebarManager) }
                        }
                        return nil
                    } else if chars == "c" {
                        activeSession().copySelectedItemToClipboard()
                        return nil
                    } else if chars == "/" {
                        showContextMenu()
                        return nil
                    } else if chars == "z" {
                        activeSession().undoLastAction()
                        return nil
                    } else if chars == "r" && !shiftPressed && !optionPressed && !controlPressed {
                        reloadActivePane()
                        return nil
                    } else if chars == "g" && shiftPressed && !optionPressed && !controlPressed {
                        promptGoToPath()
                        return nil
                    } else if !shiftPressed && !optionPressed && !controlPressed {
                        // Mismos atajos que el Finder
                        switch chars {
                        case "f":
                            presentFilter()
                            return nil
                        case "d":
                            // Mantener la tecla no debe crear copias en cadena
                            if !event.isARepeat { activeSession().duplicateSelected() }
                            return nil
                        case "i":
                            activeSession().showPropertiesOfSelection()
                            return nil
                        default:
                            break
                        }
                    }
                }

                // ⌥←/⌥→ mueve la selección al otro panel; agregando ⌘ la copia.
                // Se maneja aquí (y no con .keyboardShortcut) porque SwiftUI no
                // intercepta de forma confiable flechas con varios modificadores.
                if optionPressed, event.keyCode == 123 || event.keyCode == 124 {
                    if isSplitViewEnabled {
                        let direction: ActivePane = (event.keyCode == 124) ? .right : .left
                        moveSelectionToOtherPane(direction: direction, isCopy: commandPressed)
                    }
                    return nil
                }

                if commandPressed && !optionPressed {
                    if shiftPressed {
                        if event.keyCode == 126 { // Up arrow
                            activeSession().navigateToFirst()
                            return nil
                        } else if event.keyCode == 125 { // Down arrow
                            activeSession().navigateToLast()
                            return nil
                        }
                    } else {
                        if event.keyCode == 126 { // Up arrow
                            activeSession().navigateUp()
                            return nil
                        } else if !controlPressed && (event.keyCode == 36 || event.keyCode == 76) { // ⌘↩ / ⌘Enter - renombrar
                            activeSession().renameSelected()
                            return nil
                        } else if event.keyCode == 33 { // [ bracket - atrás
                            activeSession().goBack()
                            return nil
                        } else if event.keyCode == 30 { // ] bracket - adelante
                            activeSession().goForward()
                            return nil
                        } else if event.keyCode == 123 { // Left arrow
                            if activeSession().fullScreenImageURL == nil {
                                activeSession().goBack()
                                return nil
                            }
                        } else if event.keyCode == 124 { // Right arrow
                            if activeSession().fullScreenImageURL == nil {
                                activeSession().goForward()
                                return nil
                            }
                        }
                    }
                }
                
                if !commandPressed && !optionPressed && !controlPressed {
                    switch event.keyCode {
                    case 48: // Tab
                        if isSplitViewEnabled {
                            activePane = (activePane == .left) ? .right : .left
                        }
                        return nil // consume event
                    case 122: // F1 key
                        if isSplitViewEnabled {
                            let targetPane: ActivePane = (activePane == .left) ? .right : .left
                            moveSelectionToOtherPane(direction: targetPane, isCopy: true)
                        }
                        return nil // consume event
                    case 120: // F2 key
                        if isSplitViewEnabled {
                            let targetPane: ActivePane = (activePane == .left) ? .right : .left
                            moveSelectionToOtherPane(direction: targetPane, isCopy: false)
                        } else {
                            activeSession().renameSelected()
                        }
                        return nil // consume event
                    case 99: // F3 key
                        let activeSess = activeSession()
                        if !activeSess.filterText.isEmpty {
                            activeSess.filterText = ""
                            activeSess.isFilterBarPresented = false
                        } else {
                            activeSess.isFilterBarPresented.toggle()
                        }
                        return nil // consume event
                    case 123: // Left arrow
                        activeSession().handleLeftArrow(shift: shiftPressed)
                        return nil // consume event
                    case 124: // Right arrow
                        activeSession().handleRightArrow(shift: shiftPressed)
                        return nil
                    case 125: // Down arrow
                        activeSession().handleDownArrow(shift: shiftPressed)
                        return nil
                    case 126: // Up arrow
                        activeSession().handleUpArrow(shift: shiftPressed)
                        return nil
                    default:
                        if let chars = event.charactersIgnoringModifiers, chars.count == 1 {
                            let allowedCharacterSet = CharacterSet.alphanumerics
                                .union(.punctuationCharacters).union(.symbols).union(CharacterSet(charactersIn: " "))
                            if chars.rangeOfCharacter(from: allowedCharacterSet) != nil,
                               activeSession().typeSelect(chars) {
                                return nil
                            }
                        }
                        break
                    }
                }
                
                return event
            }
        }
    }

    /// ⌘⇧G: va a una ruta escrita o pegada, en el panel activo.
    private func promptGoToPath() {
        guard let text = GoToPathPrompt.run() else { return }
        let target = activeSession()
        let base = target.currentFolderURL
        Task {
            // Fuera del hilo principal: un disco de red caído puede tardar en responder.
            let destination = await Task.detached { PathDestination.resolve(text, relativeTo: base) }.value
            guard let destination else {
                target.showNotification("⚠️ No es una ruta de archivo válida")
                return
            }
            if target === sessionRight { sidebarSelectionRight = nil } else { sidebarSelection = nil }
            target.go(to: destination)
        }
    }

    /// ⌘F: abre el filtro del panel activo, o le devuelve el foco si ya está abierto.
    private func presentFilter() {
        let target = activeSession()
        if target.isFilterBarPresented {
            let isLeft = target === session
            focusedField = isLeft ? .filterInputLeft : .filterInputRight
            focusSearchField(for: isLeft ? .left : .right)
        } else {
            target.isFilterBarPresented = true
        }
    }

    private func activeSession() -> BrowserSession {
        if isSplitViewEnabled && activePane == .right {
            return sessionRight
        }
        return session
    }

    private func focusSearchField(for pane: ActivePane) {
        guard let window = NSApp.keyWindow else { return }
        
        let targetPlaceholder = (pane == .left) 
            ? (isSplitViewEnabled ? "Filter Left..." : "Filter...") 
            : "Filter Right..."
            
        func findTextField(in view: NSView) -> NSTextField? {
            if let tf = view as? NSTextField, tf.isEditable {
                if tf.placeholderString == targetPlaceholder {
                    return tf
                }
            }
            for subview in view.subviews {
                if let found = findTextField(in: subview) {
                    return found
                }
            }
            return nil
        }
        
        // Wait, give SwiftUI 0.1 seconds to render the TextField view in the toolbar
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            if let frameView = window.contentView?.superview,
               let tf = findTextField(in: frameView) {
                window.makeFirstResponder(tf)
                // Also, move the cursor to the end of the text if it has text
                if let editor = tf.currentEditor() {
                    let end = tf.stringValue.count
                    editor.selectedRange = NSRange(location: end, length: 0)
                }
            }
        }
    }

    private func clearApplicationMemory() {
        ThumbnailCache.shared.clear()
        ThumbnailDiskCache.shared.clear()
        ThumbnailLoader.shared.reset()
        session.thumbnailLoader.reset()
        sessionRight.thumbnailLoader.reset()
        session.clearMemory()
        if isSplitViewEnabled {
            sessionRight.clearMemory()
        }
        activeSession().showNotification("🧹 Cleaned: Thumbnails • History • Undo • Cache")
    }

    private func showContextMenu() {
        let session = activeSession()
        let handler = ContextMenuHandler()
        handler.session = session
        handler.sidebarManager = sidebarManager
        handler.crossPaneAction = {
            if let urls = self.crossPaneSelectedImages {
                self.crossPaneCompareURLs = urls
            }
        }

        let menu = NSMenu()

        // Sort options
        let sortMenu = NSMenu()
        sortMenu.addItem(withTitle: "Name", action: #selector(ContextMenuHandler.sortByName), keyEquivalent: "").target = handler
        sortMenu.addItem(withTitle: "Date", action: #selector(ContextMenuHandler.sortByDate), keyEquivalent: "").target = handler
        sortMenu.addItem(withTitle: "Size", action: #selector(ContextMenuHandler.sortBySize), keyEquivalent: "").target = handler

        let sortItem = NSMenuItem(title: "Sort By", action: nil, keyEquivalent: "")
        sortItem.submenu = sortMenu
        menu.addItem(sortItem)

        menu.addItem(NSMenuItem.separator())

        // Undo option (only if available)
        if session.canUndo, let lastAction = session.undoHistory.last {
            let undoItem = NSMenuItem(
                title: "Undo: \(lastAction.actionDescription)",
                action: #selector(ContextMenuHandler.undoLastAction),
                keyEquivalent: ""
            )
            undoItem.target = handler
            menu.addItem(undoItem)
            menu.addItem(NSMenuItem.separator())
        }

        // Basic options
        menu.addItem(withTitle: "New Folder", action: #selector(ContextMenuHandler.createNewFolder), keyEquivalent: "").target = handler

        if !session.selectedItemURLs.isEmpty {
            menu.addItem(withTitle: "New Folder with Selection (\(session.selectedItemURLs.count) items)", action: #selector(ContextMenuHandler.newFolderWithSelection), keyEquivalent: "").target = handler
        }

        // Check if there's an active item
        if let activeItem = session.activeItemURL,
           let item = session.folderContents.first(where: { $0.url == activeItem }) {

            menu.addItem(NSMenuItem.separator())

            // Folder-specific options
            if item.isDirectory {
                menu.addItem(withTitle: "Add to Bookmarks", action: nil, keyEquivalent: "")
            }

            // Image-specific options
            if !item.isDirectory {
                menu.addItem(NSMenuItem.separator())
                menu.addItem(withTitle: "Open with Krita", action: #selector(ContextMenuHandler.openWithKrita), keyEquivalent: "").target = handler
                menu.addItem(withTitle: "Open with Lightroom", action: #selector(ContextMenuHandler.openWithLightroom), keyEquivalent: "").target = handler
                menu.addItem(withTitle: "Open with Photoshop", action: #selector(ContextMenuHandler.openWithPhotoshop), keyEquivalent: "").target = handler
            }
        }

        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "Find in Finder", action: #selector(ContextMenuHandler.findInFinder), keyEquivalent: "").target = handler
        menu.addItem(withTitle: "Abrir Terminal aquí", action: #selector(ContextMenuHandler.openTerminal), keyEquivalent: "").target = handler
        menu.addItem(withTitle: "Rename", action: #selector(ContextMenuHandler.renameSelected), keyEquivalent: "").target = handler
        menu.addItem(withTitle: "Delete", action: #selector(ContextMenuHandler.deleteSelected), keyEquivalent: "").target = handler

        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "Select All Items", action: #selector(ContextMenuHandler.selectAll), keyEquivalent: "").target = handler
        menu.addItem(withTitle: "Select All (Items & Folders)", action: #selector(ContextMenuHandler.selectAllWithFolders), keyEquivalent: "").target = handler

        if session.selectedItemURLs.count == 2 &&
           session.selectedItemURLs.allSatisfy({ url in
               session.folderContents.first(where: { $0.url == url })?.isDirectory == false
           }) {
            menu.addItem(NSMenuItem.separator())
            let compareItem = NSMenuItem(title: "Compare", action: #selector(ContextMenuHandler.compare), keyEquivalent: "")
            compareItem.target = handler
            menu.addItem(compareItem)
        }

        if crossPaneSelectedImages != nil {
            menu.addItem(NSMenuItem.separator())
            let crossItem = NSMenuItem(title: "Compare (Left vs Right)", action: #selector(ContextMenuHandler.compareCrossPane), keyEquivalent: "")
            crossItem.target = handler
            menu.addItem(crossItem)
        }

        let screenPoint = NSEvent.mouseLocation

        let event = NSEvent.mouseEvent(
            with: .rightMouseDown,
            location: screenPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: NSApp.keyWindow?.windowNumber ?? 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 0
        ) ?? NSEvent()

        if let view = NSApp.keyWindow?.contentView {
            NSMenu.popUpContextMenu(menu, with: event, for: view)
        }
    }

    private func updateWindowTitle() {
        let folderName = activeSession().currentFolderURL?.lastPathComponent ?? "xViewer"
        DispatchQueue.main.async {
            if let window = NSApplication.shared.windows.first {
                window.title = folderName
            }
        }
    }

    private func swapSplitPanes() {
        guard isSplitViewEnabled else { return }
        isSwappingPanes = true
        withAnimation {
            // Guardar rutas actuales de cada panel antes del intercambio
            let leftFolder = session.currentFolderURL ?? sidebarSelection
            let rightFolder = sessionRight.currentFolderURL ?? sidebarSelectionRight

            // Intercambiar estado completo de las sesiones
            session.swapState(with: sessionRight)

            // Actualizar selecciones del sidebar sincronizadas con el nuevo orden
            sidebarSelection = rightFolder
            sidebarSelectionRight = leftFolder

            // Ajustar el panel activo para que siga enfocado en el contenido
            if activePane == .right {
                activePane = .left
            } else {
                activePane = .right
            }

            // Persistir la nueva carpeta de la izquierda como la principal
            if let newPrimary = session.currentFolderURL {
                session.saveBookmark(for: newPrimary)
            }
            tab.objectWillChange.send()
            updateWindowTitle()
        }
        DispatchQueue.main.async {
            self.isSwappingPanes = false
        }
    }

    private var shortcutsGroup: some View {
        Group {
            Button(action: {
                if isSplitViewEnabled {
                    activePane = (activePane == .left) ? .right : .left
                }
            }) { Text("") }
                .keyboardShortcut(.tab, modifiers: [])
                .opacity(0)
                .focusable(false)

            Button(action: { activeSession().handleUpArrow(shift: NSEvent.modifierFlags.contains(.shift)) }) { Text("") }
                .keyboardShortcut(.upArrow, modifiers: [])
                .opacity(0)
                .focusable(false)
                
            Button(action: { activeSession().handleDownArrow(shift: NSEvent.modifierFlags.contains(.shift)) }) { Text("") }
                .keyboardShortcut(.downArrow, modifiers: [])
                .opacity(0)
                .focusable(false)
                
            Button(action: { activeSession().handleLeftArrow(shift: NSEvent.modifierFlags.contains(.shift)) }) { Text("") }
                .keyboardShortcut(.leftArrow, modifiers: [])
                .opacity(0)
                .focusable(false)
                
            Button(action: { activeSession().handleRightArrow(shift: NSEvent.modifierFlags.contains(.shift)) }) { Text("") }
                .keyboardShortcut(.rightArrow, modifiers: [])
                .opacity(0)
                .focusable(false)
                
            Button(action: { activeSession().handleEnter() }) { Text("") }
                .keyboardShortcut(.space, modifiers: [])
                .opacity(0)
                .focusable(false)
                
            Button(action: { activeSession().handleEnter() }) { Text("") }
                .keyboardShortcut(.return, modifiers: [])
                .opacity(0)
                .focusable(false)
                
            Button(action: { activeSession().handleEnter() }) { Text("") }
                .keyboardShortcut(.downArrow, modifiers: [.command])
                .opacity(0)
                .focusable(false)
                

            Button(action: { activeSession().deleteSelectedItem() }) { Text("") }
                .keyboardShortcut(KeyEquivalent("\u{7F}"), modifiers: []) // Backspace
                .opacity(0)
                .focusable(false)
                
            Button(action: { activeSession().deleteSelectedItem() }) { Text("") }
                .keyboardShortcut(KeyEquivalent("\u{7F}"), modifiers: [.command]) // Cmd + Backspace
                .opacity(0)
                .focusable(false)
                
            Button(action: { activeSession().deleteSelectedItem() }) { Text("") }
                .keyboardShortcut(.delete, modifiers: []) // Forward Delete
                .opacity(0)
                .focusable(false)
                
            Button(action: { activeSession().deleteSelectedItem() }) { Text("") }
                .keyboardShortcut(.delete, modifiers: [.command]) // Cmd + Forward Delete
                .opacity(0)
                .focusable(false)
                
            Button(action: { activeSession().selectAllItems() }) { Text("") }
                .keyboardShortcut("a", modifiers: [.command])
                .opacity(0)
                .focusable(false)

            Button(action: { activeSession().selectAllItemsAndFolders() }) { Text("") }
                .keyboardShortcut("a", modifiers: [.command, .control])
                .opacity(0)
                .focusable(false)

            Button(action: { activeSession().createNewFolder() }) { Text("") }
                .keyboardShortcut("n", modifiers: [.command, .shift])
                .opacity(0)
                .focusable(false)

            Button(action: { mountConfiguredServer() }) { Text("") }
                .keyboardShortcut("k", modifiers: [.command])
                .opacity(0)
                .focusable(false)

            Button(action: { reloadActivePane() }) { Text("") }
                .keyboardShortcut("r", modifiers: [.command])
                .opacity(0)
                .focusable(false)
        }
    }

    /// Monta el servidor SMB configurado (⌘K, estilo Finder) y navega a él.
    private func mountConfiguredServer() {
        let server = "smb://100.91.194.32/Disk13"
        let pane = activeSession()
        pane.showNotification("Conectando a \(server)…")

        NetworkMount.mount(server) { result in
            switch result {
            case .success(let url):
                // Agregar a la sección Network del sidebar
                sidebarManager.addNetworkMount(url: url)

                // Activar visualmente (seleccionar la carpeta padre)
                if isSplitViewEnabled && activePane == .right {
                    sidebarSelectionRight = url
                } else {
                    sidebarSelection = url
                }
                pane.showNotification("Montado: \(url.lastPathComponent)")
            case .failure(let error):
                pane.showNotification("Error: \(error.localizedDescription)")
            }
        }
    }

    private var notificationOverlay: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                if let msg = activeSession().notificationMessage {
                    Text(msg)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(Color.black.opacity(0.8))
                        .cornerRadius(8)
                        .shadow(radius: 4)
                        .padding(.bottom, 30)
                        .padding(.trailing, 20)
                        .transition(.opacity.combined(with: .move(edge: .bottom)))
                        .zIndex(1)
                }
            }
        }
    }

    private var statusBar: some View {
        VStack(spacing: 0) {
            Divider()

            if activeSession().fileOperation.isActive {
                HStack(spacing: 8) {
                    ProgressView(value: activeSession().fileOperation.progress)
                        .frame(maxWidth: 150)

                    Text("\(activeSession().fileOperation.processedCount)/\(activeSession().fileOperation.totalCount)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .frame(minWidth: 50)

                    Text(activeSession().fileOperation.currentFile)
                        .font(.caption)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundColor(.secondary)

                    Spacer()
                }
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(Color(NSColor.windowBackgroundColor))
            } else {
                HStack {
                    if let url = activeSession().activeItemURL ?? activeSession().currentFolderURL {
                        Text(url.path)
                            .font(.system(size: 11))
                            .foregroundColor(.white)
                            .lineLimit(1)
                            .truncationMode(.head)
                            .onHover { isHovering in
                                if isHovering {
                                    NSCursor.pointingHand.push()
                                } else {
                                    NSCursor.pop()
                                }
                            }
                            .onTapGesture {
                                let pasteboard = NSPasteboard.general
                                pasteboard.clearContents()
                                pasteboard.setString(url.path, forType: .string)

                                withAnimation {
                                    activeSession().showCopiedFeedback = true
                                }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                                    withAnimation {
                                        activeSession().showCopiedFeedback = false
                                    }
                                }
                            }
                            .opacity(activeSession().showCopiedFeedback ? 0.3 : 1.0)
                    }

                    if activeSession().showCopiedFeedback {
                        Text("(Copied to clipboard)")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.green)
                            .transition(.opacity)
                    }

                    Spacer()

                    Text("\(activeSession().imageItems.count) images" + (activeSession().videoCount > 0 ? " | \(activeSession().videoCount) videos" : "") + (activeSession().otherFilesDisplayCount > 0 ? " | \(activeSession().otherFilesDisplayCount) other files" : ""))
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                        .padding(.trailing, 8)

                    Text(activeSession().metadataString)
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 10)
                .frame(height: 24)
                .background(Color(NSColor.windowBackgroundColor))
            }
        }
    }

    @ViewBuilder
    private func browserContent(width: CGFloat) -> some View {
        HStack(spacing: 0) {
            leftPanel
                .frame(width: sidebarWidth)

            // Divisor resizable con cursor
            VStack(spacing: 0) {
                Divider()
                    .frame(maxHeight: .infinity)
            }
            .frame(width: 6)
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active:
                    if !isResizingSidebar && !isCursorPushed {
                        NSCursor.resizeLeftRight.push()
                        isCursorPushed = true
                    }
                case .ended:
                    if !isResizingSidebar && isCursorPushed {
                        NSCursor.pop()
                        isCursorPushed = false
                    }
                }
            }
            .gesture(
                DragGesture(minimumDistance: 1)
                    .onChanged { value in
                        if !isResizingSidebar {
                            isResizingSidebar = true
                            startingWidth = sidebarWidth
                        }
                        let newWidth = startingWidth + value.translation.width
                        sidebarWidth = max(100, min(400, newWidth))
                    }
                    .onEnded { _ in
                        isResizingSidebar = false
                        if isCursorPushed {
                            NSCursor.pop()
                            isCursorPushed = false
                        }
                    }
            )

            if isSplitViewEnabled {
                HSplitView {
                    PaneBrowserView(
                        sidebarManager: sidebarManager,
                        sidebarSelection: sidebarSelectionBinding,
                        session: session,
                        otherPaneSelectedImageCount: sessionRight.selectedItemURLs.filter { url in
                            if let found = sessionRight.folderContents.first(where: { $0.url == url }) {
                                return !found.isDirectory && found.isImage
                            }
                            return false
                        }.count,
                        crossPaneCompareAction: {
                            if let urls = crossPaneSelectedImages {
                                crossPaneCompareURLs = urls
                            }
                        },
                        onActivatePane: {
                            activePane = .left
                        },
                        onDropFiles: { providers, destination in
                            handleDrop(providers, to: destination, in: session)
                        }
                    )
                    .frame(minWidth: 200, maxWidth: .infinity, maxHeight: .infinity)
                    .simultaneousGesture(TapGesture().onEnded {
                        activePane = .left
                        focusedField = nil
                        NSApp.keyWindow?.makeFirstResponder(NSApp.keyWindow?.contentView)
                    })
                    .overlay(alignment: .top) {
                        if activePane == .left {
                            Rectangle().fill(Color.orange).frame(height: 2)
                        }
                    }
                    PaneBrowserView(
                        sidebarManager: sidebarManager,
                        sidebarSelection: sidebarSelectionRightBinding,
                        session: sessionRight,
                        otherPaneSelectedImageCount: session.selectedItemURLs.filter { url in
                            if let found = session.folderContents.first(where: { $0.url == url }) {
                                return !found.isDirectory && found.isImage
                            }
                            return false
                        }.count,
                        crossPaneCompareAction: {
                            if let urls = crossPaneSelectedImages {
                                crossPaneCompareURLs = urls
                            }
                        },
                        onActivatePane: {
                            activePane = .right
                        },
                        onDropFiles: { providers, destination in
                            handleDrop(providers, to: destination, in: sessionRight)
                        }
                    )
                    .frame(minWidth: 200, maxWidth: .infinity, maxHeight: .infinity)
                    .simultaneousGesture(TapGesture().onEnded {
                        activePane = .right
                        focusedField = nil
                        NSApp.keyWindow?.makeFirstResponder(NSApp.keyWindow?.contentView)
                    })
                    .overlay(alignment: .top) {
                        if activePane == .right {
                            Rectangle().fill(Color.orange).frame(height: 2)
                        }
                    }
                }
            } else {
                PaneBrowserView(
                    sidebarManager: sidebarManager,
                    sidebarSelection: sidebarSelectionBinding,
                    session: session,
                    onActivatePane: {
                        activePane = .left
                    },
                    onDropFiles: { providers, destination in
                        handleDrop(providers, to: destination, in: session)
                    }
                )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .simultaneousGesture(TapGesture().onEnded {
                        activePane = .left
                        focusedField = nil
                        NSApp.keyWindow?.makeFirstResponder(NSApp.keyWindow?.contentView)
                    })
            }
        }
    }

    private var mainLayout: some View {
        AnyView(
            GeometryReader { mainGeometry in
                ZStack {
                    browserContent(width: mainGeometry.size.width)
                    shortcutsGroup
                    notificationOverlay
                }
                .safeAreaInset(edge: .bottom) { statusBar }
                .frame(width: mainGeometry.size.width, height: mainGeometry.size.height)
            }
        )
    }

    private var layoutWithSessionObservers: some View {
        var view = AnyView(mainLayout)
        
        view = AnyView(view
            .onChange(of: sidebarSelection) { _, newURL in
                guard !isSwappingPanes else { return }
                if let url = newURL, url != session.currentFolderURL {
                    session.loadFolder(url: url, sidebarManager: sidebarManager)
                }
            }
            .onChange(of: sidebarSelectionRight) { _, newURL in
                guard !isSwappingPanes else { return }
                if let url = newURL, url != sessionRight.currentFolderURL {
                    sessionRight.loadFolder(url: url, sidebarManager: sidebarManager)
                }
            }
            .onChange(of: session.fullScreenImageURL) { _, newURL in
                if let url = newURL {
                    ImmersiveWindowController.shared.show(onDismiss: {
                        session.fullScreenImageURL = nil
                    }) {
                        FullScreenImageView(url: url, onClose: { session.fullScreenImageURL = nil },
                                            navigateImage: { session.navigateFullScreen(direction: $0) },
                                            onImageEdited: { edited, backup in
                                                session.recordImageEdit(target: edited, backup: backup)
                                            },
                                            onCopyToOtherPane: { imageURL, notify in
                                                copyURLToOtherPane(imageURL, from: session, to: sessionRight, notify: notify)
                                            },
                                            session: session)
                    }
                } else { ImmersiveWindowController.shared.hide() }
            }
            .onChange(of: session.activeItemURL) { _, newURL in
                session.updateMetadata(for: newURL)
            }
        )
        
        view = AnyView(view
            .onChange(of: sessionRight.fullScreenImageURL) { _, newURL in
                if let url = newURL {
                    ImmersiveWindowController.shared.show(onDismiss: {
                        sessionRight.fullScreenImageURL = nil
                    }) {
                        FullScreenImageView(url: url, onClose: { sessionRight.fullScreenImageURL = nil },
                                            navigateImage: { sessionRight.navigateFullScreen(direction: $0) },
                                            onImageEdited: { edited, backup in
                                                sessionRight.recordImageEdit(target: edited, backup: backup)
                                            },
                                            onCopyToOtherPane: { imageURL, notify in
                                                copyURLToOtherPane(imageURL, from: sessionRight, to: session, notify: notify)
                                            },
                                            session: sessionRight)
                    }
                } else if session.fullScreenImageURL == nil { ImmersiveWindowController.shared.hide() }
            }
            .onChange(of: sessionRight.activeItemURL) { _, newURL in
                sessionRight.updateMetadata(for: newURL)
            }
            .onChange(of: session.compareImageURLs) { _, newURLs in
                if let urls = newURLs, urls.count == 2 {
                    ImmersiveWindowController.shared.show(onDismiss: {
                        session.compareImageURLs = nil
                    }) {
                        CompareView(urlA: urls[0], urlB: urls[1], onClose: { session.compareImageURLs = nil })
                    }
                } else if newURLs == nil && session.fullScreenImageURL == nil {
                    ImmersiveWindowController.shared.hide()
                }
            }
            .onChange(of: sessionRight.compareImageURLs) { _, newURLs in
                if let urls = newURLs, urls.count == 2 {
                    ImmersiveWindowController.shared.show(onDismiss: {
                        sessionRight.compareImageURLs = nil
                    }) {
                        CompareView(urlA: urls[0], urlB: urls[1], onClose: { sessionRight.compareImageURLs = nil })
                    }
                } else if newURLs == nil && sessionRight.fullScreenImageURL == nil {
                    ImmersiveWindowController.shared.hide()
                }
            }
        )
        
        view = AnyView(view
            .onChange(of: crossPaneCompareURLs) { _, newURLs in
                if let urls = newURLs, urls.count == 2 {
                    ImmersiveWindowController.shared.show(onDismiss: {
                        crossPaneCompareURLs = nil
                    }) {
                        CompareView(urlA: urls[0], urlB: urls[1], onClose: { crossPaneCompareURLs = nil })
                    }
                } else if newURLs == nil
                    && session.compareImageURLs == nil
                    && sessionRight.compareImageURLs == nil
                    && session.fullScreenImageURL == nil
                    && sessionRight.fullScreenImageURL == nil {
                    ImmersiveWindowController.shared.hide()
                }
            }
            .onChange(of: session.completedUndoCount) { _, _ in
                // El undo pudo tocar la carpeta del otro panel
                if isSplitViewEnabled {
                    sessionRight.reloadCurrentFolder(sidebarManager: sidebarManager)
                }
            }
            .onChange(of: sessionRight.completedUndoCount) { _, _ in
                // El undo pudo tocar la carpeta del otro panel
                if isSplitViewEnabled {
                    session.reloadCurrentFolder(sidebarManager: sidebarManager)
                }
            }
        )
        
        view = AnyView(view
            .onChange(of: session.isFilterBarPresented) { _, isPresented in
                if isPresented {
                    focusedField = .filterInputLeft
                    self.focusSearchField(for: .left)
                } else if focusedField == .filterInputLeft {
                    focusedField = nil
                    NSApp.keyWindow?.makeFirstResponder(NSApp.keyWindow?.contentView)
                }
            }
            .onChange(of: sessionRight.isFilterBarPresented) { _, isPresented in
                if isPresented {
                    focusedField = .filterInputRight
                    self.focusSearchField(for: .right)
                } else if focusedField == .filterInputRight {
                    focusedField = nil
                    NSApp.keyWindow?.makeFirstResponder(NSApp.keyWindow?.contentView)
                }
            }
        )
        
        return view
    }

    var body: some View {
        layoutWithSessionObservers
            .preferredColorScheme(.dark)
            .sheet(isPresented: $session.isShowingProperties) {
                if let url = session.propertiesURL { PropertiesView(url: url) }
            }
            .sheet(isPresented: $sessionRight.isShowingProperties) {
                if let url = sessionRight.propertiesURL { PropertiesView(url: url) }
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    if session.isFilterBarPresented || !session.filterText.isEmpty {
                        HStack(spacing: 4) {
                            Image(systemName: "magnifyingglass")
                                .foregroundColor(.secondary)
                                .font(.system(size: 11))
                            TextField(isSplitViewEnabled ? "Filter Left..." : "Filter...", text: $session.filterText)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12))
                                .frame(width: 120)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(Color(NSColor.controlBackgroundColor))
                                .cornerRadius(4)
                                .focused($focusedField, equals: .filterInputLeft)
                                .onSubmit {
                                    focusedField = nil
                                    NSApp.keyWindow?.makeFirstResponder(NSApp.keyWindow?.contentView)
                                }
                                .onExitCommand {
                                    if session.filterText.isEmpty {
                                        session.isFilterBarPresented = false
                                    }
                                    focusedField = nil
                                    NSApp.keyWindow?.makeFirstResponder(NSApp.keyWindow?.contentView)
                                }
                            if !session.filterText.isEmpty {
                                Button(action: {
                                    session.filterText = ""
                                    session.isFilterBarPresented = false
                                    focusedField = nil
                                    NSApp.keyWindow?.makeFirstResponder(NSApp.keyWindow?.contentView)
                                }) {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundColor(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(Color.blue.opacity(0.1))
                        .cornerRadius(6)
                    }

                    if isSplitViewEnabled && (sessionRight.isFilterBarPresented || !sessionRight.filterText.isEmpty) {
                        HStack(spacing: 4) {
                            Image(systemName: "magnifyingglass")
                                .foregroundColor(.secondary)
                                .font(.system(size: 11))
                            TextField("Filter Right...", text: $sessionRight.filterText)
                                .textFieldStyle(.plain)
                                .font(.system(size: 12))
                                .frame(width: 120)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(Color(NSColor.controlBackgroundColor))
                                .cornerRadius(4)
                                .focused($focusedField, equals: .filterInputRight)
                                .onSubmit {
                                    focusedField = nil
                                    NSApp.keyWindow?.makeFirstResponder(NSApp.keyWindow?.contentView)
                                }
                                .onExitCommand {
                                    if sessionRight.filterText.isEmpty {
                                        sessionRight.isFilterBarPresented = false
                                    }
                                    focusedField = nil
                                    NSApp.keyWindow?.makeFirstResponder(NSApp.keyWindow?.contentView)
                                }
                            if !sessionRight.filterText.isEmpty {
                                Button(action: {
                                    sessionRight.filterText = ""
                                    sessionRight.isFilterBarPresented = false
                                    focusedField = nil
                                    NSApp.keyWindow?.makeFirstResponder(NSApp.keyWindow?.contentView)
                                }) {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundColor(.secondary)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(Color.blue.opacity(0.1))
                        .cornerRadius(6)
                    }

                    Button { clearApplicationMemory() } label: {
                        Label("Clear Memory", systemImage: "arrow.clockwise")
                    }
                    .help("Clear Cache & Free Memory")
                    Button {
                        let newValue = !session.showAllFiles
                        session.showAllFiles = newValue
                        session.reloadCurrentFolder(sidebarManager: sidebarManager)
                        sessionRight.showAllFiles = newValue
                        if isSplitViewEnabled {
                            sessionRight.reloadCurrentFolder(sidebarManager: sidebarManager)
                        }
                    } label: {
                        Label(session.showAllFiles ? "Hide Other Files" : "Show All Files", systemImage: session.showAllFiles ? "eye" : "eye.slash")
                    }
                    .help(session.showAllFiles ? "Show only images" : "Show all file types")
                    Button {
                        withAnimation {
                            isSplitViewEnabled.toggle()
                            if isSplitViewEnabled, let url = session.currentFolderURL {
                                sidebarSelectionRight = url
                                sessionRight.loadFolder(url: url, sidebarManager: sidebarManager)
                            }
                        }
                    } label: {
                        Label("Split View", systemImage: isSplitViewEnabled ? "rectangle.split.2x1.fill" : "rectangle.split.2x1")
                    }
                    .keyboardShortcut("s", modifiers: [.command])
                    Button {
                        let pane = activeSession()
                        pane.viewMode = pane.viewMode == .grid ? .list : .grid
                    } label: {
                        Label("List View", systemImage: activeSession().viewMode == .list ? "square.grid.2x2" : "list.bullet")
                    }
                    .keyboardShortcut("l", modifiers: [.command])
                    .help("Alternar lista / cuadrícula del panel activo (⌘L)")
                    Button {
                        swapSplitPanes()
                    } label: {
                        Label("Swap Panes", systemImage: "arrow.left.arrow.right")
                    }
                    .disabled(!isSplitViewEnabled)
                    .help("Swap Left and Right Panes")
                    Button { isShowingFolderPicker = true } label: {
                        Label("Select Folder", systemImage: "folder.badge.plus")
                    }
                    .keyboardShortcut("o", modifiers: [.command])
                    Button { isShowingSettings = true } label: {
                        Label("Settings", systemImage: "gearshape")
                    }
                    .help("Settings")
                }
            }
            .sheet(isPresented: $isShowingSettings) {
                SettingsView()
            }
            .onAppear {
                setupKeyboardMonitor()
                session.sidebarManager = sidebarManager
                sessionRight.sidebarManager = sidebarManager
                // Solo asignar defaults si el tab no trae ya una selección
                // (p.ej. restaurada desde la sesión anterior o abierta desde Finder).
                if session.currentFolderURL == nil && sidebarSelection == nil {
                    sidebarSelection = session.restoreBookmark() ?? FileManager.default.homeDirectoryForCurrentUser
                }
                if session.currentFolderURL == nil, let url = sidebarSelection {
                    // onChange no dispara con el valor inicial: cargar explícitamente
                    // la carpeta de un tab restaurado la primera vez que se monta.
                    session.loadFolder(url: url, sidebarManager: sidebarManager)
                }
                if isSplitViewEnabled {
                    if sessionRight.currentFolderURL == nil && sidebarSelectionRight == nil {
                        sidebarSelectionRight = session.currentFolderURL ?? FileManager.default.homeDirectoryForCurrentUser
                    }
                    if sessionRight.currentFolderURL == nil, let url = sidebarSelectionRight {
                        sessionRight.loadFolder(url: url, sidebarManager: sidebarManager)
                    }
                }
                updateWindowTitle()
                session.setWatching(true)
                sessionRight.setWatching(isSplitViewEnabled)
            }
            .onChange(of: tab.isSplitViewEnabled) { _, enabled in
                sessionRight.setWatching(enabled)
            }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                session.refreshIfRemote()
                sessionRight.refreshIfRemote()
            }
            .onDisappear {
                session.setWatching(false)
                sessionRight.setWatching(false)
                eventMonitor.remove()
                if session.fullScreenImageURL == nil {
                    ImmersiveWindowController.shared.hide()
                }
            }
            .onChange(of: activeSession().currentFolderURL) { _, _ in updateWindowTitle() }
            .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { notif in
                guard let win = notif.object as? NSWindow,
                      win != ImmersiveWindowController.shared.window else { return }
                if session.fullScreenImageURL != nil || sessionRight.fullScreenImageURL != nil {
                    session.fullScreenImageURL = nil
                    sessionRight.fullScreenImageURL = nil
                    ImmersiveWindowController.shared.hide()
                }
            }
    }

    }

// MARK: - Window Top Border (Accent indicator)

struct WindowTopBorder: NSViewRepresentable {
    var color: NSColor = .systemPurple
    var height: CGFloat = 2.5

    func makeNSView(context: Context) -> TopBorderHostView {
        let view = TopBorderHostView()
        view.accentColor = color
        view.accentHeight = height
        return view
    }

    func updateNSView(_ nsView: TopBorderHostView, context: Context) {
        nsView.accentColor = color
        nsView.accentHeight = height
        nsView.updateBorder()
    }
}

final class TopBorderLineView: NSView {}

final class TopBorderHostView: NSView {
    var accentColor: NSColor = .systemPurple
    var accentHeight: CGFloat = 2.5

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        DispatchQueue.main.async { [weak self] in
            self?.updateBorder()
        }
    }

    func updateBorder() {
        guard let window = self.window,
              let frameView = window.contentView?.superview else { return }

        let existing = frameView.subviews.first(where: { $0 is TopBorderLineView }) as? TopBorderLineView
        let borderView = existing ?? TopBorderLineView()
        borderView.wantsLayer = true
        borderView.layer?.backgroundColor = accentColor.cgColor

        if existing == nil {
            borderView.translatesAutoresizingMaskIntoConstraints = false
            frameView.addSubview(borderView, positioned: .above, relativeTo: nil)
            NSLayoutConstraint.activate([
                borderView.topAnchor.constraint(equalTo: frameView.topAnchor),
                borderView.leadingAnchor.constraint(equalTo: frameView.leadingAnchor),
                borderView.trailingAnchor.constraint(equalTo: frameView.trailingAnchor),
                borderView.heightAnchor.constraint(equalToConstant: accentHeight)
            ])
        } else {
            frameView.addSubview(borderView, positioned: .above, relativeTo: nil)
        }
    }
}

// MARK: - Root container (tabs)

struct ContentView: View {
    /// Límite de tabs. Cada tab mantiene vivas 2 BrowserSession (listas de archivos,
    /// historial de navegación) pero solo el tab activo monta vista y genera thumbnails
    /// (cache compartido global). En un MacBook Pro M4, 10 tabs es un techo holgado
    /// que evita acumular listas de carpetas enormes sin restringir el uso normal.
    static let maxTabs = 10

    @StateObject private var sidebarManager = SidebarManager()
    @State private var tabs: [WorkspaceTab]
    @State private var activeTabID: WorkspaceTab.ID
    @State private var tabKeyMonitor = EventMonitor()

    init() {
        if let restored = TabSessionStore.restore() {
            _tabs = State(initialValue: restored.tabs)
            _activeTabID = State(initialValue: restored.activeTabID)
        } else {
            let firstTab = WorkspaceTab()
            _tabs = State(initialValue: [firstTab])
            _activeTabID = State(initialValue: firstTab.id)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            TabBarView(tabs: $tabs, activeTabID: $activeTabID, maxTabs: Self.maxTabs)
            if let tab = tabs.first(where: { $0.id == activeTabID }) {
                WorkspaceView(tab: tab, sidebarManager: sidebarManager)
                    .id(tab.id)
            }
        }
        .background(WindowTopBorder(color: .systemPurple, height: 2.5))
        .onAppear {
            setupTabKeyMonitor()
        }
        .onDisappear {
            removeTabKeyMonitor()
        }
        .onChange(of: activeTabID) { _, newTabID in
            let targetTab = tabs.first(where: { $0.id == newTabID })
            if targetTab?.session.fullScreenImageURL == nil {
                ImmersiveWindowController.shared.hide()
            }
            saveSession()
        }
        .onChange(of: tabs.map(\.id)) { _, _ in
            saveSession()
        }
        .onOpenURL { url in
            openFromExternal(url)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            saveSession()
        }
    }

    private func setupTabKeyMonitor() {
        guard !tabKeyMonitor.isInstalled else { return }
        tabKeyMonitor.install(.keyDown) { event in
            // Si hay una hoja modal (como Ajustes) visible, no alternar pestañas
            if NSApp.keyWindow?.attachedSheet != nil {
                return event
            }

            let controlPressed = event.modifierFlags.contains(.control)
            let commandPressed = event.modifierFlags.contains(.command)
            let optionPressed = event.modifierFlags.contains(.option)
            let shiftPressed = event.modifierFlags.contains(.shift)

            // Ctrl + Tab: siguiente pestaña cíclicamente.
            // Ctrl + Shift + Tab: pestaña anterior cíclicamente.
            if controlPressed && !commandPressed && !optionPressed && event.keyCode == 48 {
                cycleTab(by: shiftPressed ? -1 : 1)
                return nil
            }
            return event
        }
    }

    private func removeTabKeyMonitor() {
        tabKeyMonitor.remove()
    }

    private func cycleTab(by offset: Int) {
        guard tabs.count > 1, let currentIndex = tabs.firstIndex(where: { $0.id == activeTabID }) else { return }
        let count = tabs.count
        let newIndex = ((currentIndex + offset) % count + count) % count
        activeTabID = tabs[newIndex].id
    }

    private func saveSession() {
        TabSessionStore.save(tabs: tabs, activeTabID: activeTabID)
    }

    /// Imagen abierta desde fuera (Finder, "Open With"): se reutiliza una pestaña existente
    /// si ya tiene la carpeta o está en estado inicial (Home sin selección), o se abre en un tab nuevo.
    private func openFromExternal(_ url: URL) {
        // Si llega una carpeta (p. ej. desde xComfy), se abre en el navegador sin modo imagen completa.
        var isDirectory: ObjCBool = false
        let isFolder = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
        let folderURL = isFolder ? url : url.deletingLastPathComponent()

        let tab: WorkspaceTab
        if let existing = tabs.first(where: { $0.sidebarSelection == folderURL || $0.session.currentFolderURL == folderURL }) {
            tab = existing
        } else if tabs.count == 1,
                  let single = tabs.first,
                  (single.session.currentFolderURL == nil || single.session.currentFolderURL == FileManager.default.homeDirectoryForCurrentUser),
                  single.session.selectedItemURLs.isEmpty {
            tab = single
        } else if tabs.count >= Self.maxTabs {
            if let recycled = tabs.first(where: { $0.id != activeTabID }) ?? tabs.first {
                tab = recycled
            } else {
                return
            }
        } else {
            tab = WorkspaceTab()
            tabs.append(tab)
        }

        tab.sidebarSelection = folderURL
        if isFolder {
            tab.session.activeItemURL = nil
            tab.session.selectedItemURLs = []
            tab.session.fullScreenImageURL = nil
        } else {
            tab.session.activeItemURL = url
            tab.session.selectedItemURLs = [url]
            tab.session.fullScreenImageURL = url
        }

        if tab.session.currentFolderURL != folderURL {
            tab.session.loadFolder(url: folderURL, sidebarManager: sidebarManager)
        }

        activeTabID = tab.id
        saveSession()

        NSApp.activate(ignoringOtherApps: true)
        guard !isFolder else { return }

        DispatchQueue.main.async {
            ImmersiveWindowController.shared.show(onDismiss: {
                tab.session.fullScreenImageURL = nil
            }) {
                FullScreenImageView(
                    url: url,
                    onClose: { tab.session.fullScreenImageURL = nil },
                    navigateImage: { tab.session.navigateFullScreen(direction: $0) },
                    onImageEdited: { edited, backup in
                        tab.session.recordImageEdit(target: edited, backup: backup)
                    },
                    session: tab.session
                )
            }
        }
    }
}

#Preview {
    ContentView()
}
