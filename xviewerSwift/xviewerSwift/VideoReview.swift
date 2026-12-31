import AppKit
import AVFoundation
import Combine
import UniformTypeIdentifiers

/// Revisión de video en el visor: transporte J/K/L, tramo entrada/salida y extracción de material.
@MainActor
final class VideoReview: ObservableObject {
    let player = AVPlayer()

    /// Primer y último fotograma del tramo (ambos incluidos). Se guardan como número y no como
    /// tiempo para que marcar a mitad de un fotograma no sume uno de más.
    @Published private(set) var inFrame: Int?
    @Published private(set) var outFrame: Int?
    @Published private(set) var isExporting = false

    /// El audio no tiene fotogramas: se marca y avanza a 30 por segundo.
    private(set) var framesPerSecond: Double = 30
    var isLooping = true
    private var frameDuration: CMTime { CMTime(seconds: 1 / framesPerSecond, preferredTimescale: Self.timescale) }
    private var frameRateTask: Task<Void, Never>?
    private var rateObserver: AnyCancellable?
    /// Dirección en la que venía reproduciendo: al llegar al final AVPlayer ya puede reportar rate 0.
    private var lastRate: Float = 1
    private static let maxRate: Float = 8
    private static let timescale: CMTimeScale = 600_000
    /// Margen para que el redondeo no caiga en el fotograma vecino.
    private static let edge = 0.0002

    var hasMarks: Bool { inFrame != nil || outFrame != nil }

    init() {
        rateObserver = player.publisher(for: \.rate).sink { [weak self] rate in
            guard rate != 0 else { return }
            MainActor.assumeIsolated { self?.lastRate = rate }
        }
    }

    /// Se llama al cargar otro video: las marcas pertenecen al anterior.
    func didLoad(_ item: AVPlayerItem) {
        inFrame = nil
        outFrame = nil
        lastRate = 1
        framesPerSecond = 30
        frameRateTask?.cancel()
        frameRateTask = Task { [weak self] in
            guard let rate = await Self.frameRate(of: item.asset), !Task.isCancelled else { return }
            self?.framesPerSecond = rate
            self?.applyRange()
        }
    }

    nonisolated static func frameRate(of asset: AVAsset) async -> Double? {
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let fps = try? await track.load(.nominalFrameRate), fps > 0 else { return nil }
        return Double(fps)
    }

    // MARK: - J / K / L

    /// L: adelante; cada pulsación duplica la velocidad.
    func shuttleForward(baseSpeed: Float) -> String {
        let current = player.rate
        var target = current > 0 ? min(current * 2, Self.maxRate) : baseSpeed
        if target > 2, player.currentItem?.canPlayFastForward == false { target = min(current, 2) }
        player.rate = target
        return "▶︎ \(Self.label(target))"
    }

    /// J: atrás; cada pulsación duplica la velocidad.
    func shuttleBackward() -> String {
        guard let item = player.currentItem, item.canPlayReverse else {
            return "⚠️ Este video no permite reproducir hacia atrás"
        }
        var target = player.rate < 0 ? max(player.rate * 2, -Self.maxRate) : -1
        if target < -1, !item.canPlayFastReverse { target = -1 }
        // Al inicio del tramo no hay nada hacia atrás: continúa desde el final.
        if CMTimeCompare(player.currentTime(), CMTimeAdd(rangeStart, frameDuration)) < 0 {
            seek(to: lastFrameOfRange)
        }
        player.rate = target
        return "◀︎ \(Self.label(-target))"
    }

    private static func label(_ rate: Float) -> String {
        rate == rate.rounded() ? "\(Int(rate))×" : "\(rate)×"
    }

    // MARK: - Cabezal

    func togglePlayback() {
        guard player.timeControlStatus == .paused else { return player.pause() }
        // Sin repetición se detiene al final: play vuelve a empezar
        if CMTimeCompare(player.currentTime(), lastFrameOfRange) >= 0 { seek(to: rangeStart) }
        player.play()
    }

    func step(frames: Int) {
        player.pause()
        let frame = max(frameNumber(at: player.currentTime()) + frames, 0)
        seek(to: CMTimeMinimum(startTime(ofFrame: frame, offset: Self.edge), unmarkedLastFrame))
    }

    func goToStart() { seek(to: .zero) }
    func goToEnd() { seek(to: unmarkedLastFrame) }
    func goToIn() { if inFrame != nil { seek(to: rangeStart) } }
    func goToOut() { if outFrame != nil { seek(to: lastFrameOfRange) } }

    // MARK: - Tramo

    func markIn() {
        let frame = frameNumber(at: currentFrameTime)
        inFrame = frame
        if let out = outFrame, out < frame { outFrame = nil }
        applyRange()
    }

    func markOut() {
        let frame = frameNumber(at: currentFrameTime)
        outFrame = frame
        if let start = inFrame, frame < start { inFrame = nil }
        applyRange()
        // Empieza a repetir el tramo desde ya
        if player.rate != 0 { seek(to: rangeStart) }
    }

    func clearIn() {
        inFrame = nil
        applyRange()
    }

    func clearOut() {
        outFrame = nil
        applyRange()
    }

    func clearMarks() {
        inFrame = nil
        outFrame = nil
        applyRange()
    }

    /// Tramo marcado; una marca sola llega hasta el inicio o el final del video.
    var markedRange: CMTimeRange? {
        guard hasMarks, let item = player.currentItem, item.duration.isNumeric else { return nil }
        let end = rangeEnd.map { CMTimeMinimum($0, item.duration) } ?? item.duration
        let range = CMTimeRange(start: rangeStart, end: end)
        return range.duration.seconds > 0 ? range : nil
    }

    private func frameNumber(at time: CMTime) -> Int {
        max(Int((time.seconds * framesPerSecond + 0.01).rounded(.down)), 0)
    }

    private func startTime(ofFrame frame: Int, offset: Double) -> CMTime {
        CMTime(seconds: max(Double(frame) / framesPerSecond + offset, 0), preferredTimescale: Self.timescale)
    }

    private var rangeStart: CMTime {
        guard let inFrame, inFrame > 0 else { return .zero }
        return startTime(ofFrame: inFrame, offset: Self.edge)
    }

    /// Justo antes del fotograma que sigue al último marcado.
    private var rangeEnd: CMTime? {
        outFrame.map { startTime(ofFrame: $0 + 1, offset: -Self.edge) }
    }

    private var lastFrameOfRange: CMTime {
        if let outFrame { return startTime(ofFrame: outFrame, offset: Self.edge) }
        guard let duration = player.currentItem?.duration, duration.isNumeric else { return .zero }
        return CMTimeMaximum(CMTimeSubtract(duration, frameDuration), .zero)
    }

    /// Momento mostrado, sin pasarse del último fotograma.
    private var currentFrameTime: CMTime {
        CMTimeMaximum(CMTimeMinimum(player.currentTime(), unmarkedLastFrame), .zero)
    }

    private var unmarkedLastFrame: CMTime {
        guard let duration = player.currentItem?.duration, duration.isNumeric else { return player.currentTime() }
        return CMTimeSubtract(duration, frameDuration)
    }

    private func applyRange() {
        guard let item = player.currentItem else { return }
        item.forwardPlaybackEndTime = rangeEnd ?? .invalid
        item.reversePlaybackEndTime = inFrame == nil ? .invalid : rangeStart
    }

    /// Repite el tramo (o el video completo) en la dirección en que venía.
    func didReachEnd() {
        guard isLooping else { return }
        let rate = lastRate
        let target = rate < 0 ? lastFrameOfRange : rangeStart
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        player.rate = rate
    }

    private func seek(to time: CMTime) {
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    // MARK: - Extraer material

    /// Fotograma en pantalla a resolución completa, sin los ajustes de imagen del visor.
    func currentFrame() async throws -> (image: CGImage, number: Int) {
        guard let asset = player.currentItem?.asset else { throw CocoaError(.fileReadUnknown) }
        let time = currentFrameTime
        let number = frameNumber(at: time)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        return (try await generator.image(at: time).image, number)
    }

    /// Guarda el fotograma como PNG junto al video.
    func saveCurrentFrame(of url: URL) async throws -> URL {
        let frame = try await currentFrame()
        let name = url.deletingPathExtension().lastPathComponent + String(format: "_f%05d", frame.number)
        let folder = url.deletingLastPathComponent()
        return try await Task.detached {
            try Self.writeAtomically(named: name, ext: "png", in: folder) { temporary in
                guard let destination = CGImageDestinationCreateWithURL(temporary as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                    throw CocoaError(.fileWriteUnknown)
                }
                CGImageDestinationAddImage(destination, frame.image, nil)
                guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
            }
        }.value
    }

    /// Exporta el tramo marcado como archivo nuevo junto al video. El original no se modifica.
    /// - Parameter reencode: corte exacto recomprimiendo; si es `false` se copia sin pérdida.
    func exportRange(of url: URL, reencode: Bool) async throws -> URL {
        guard let range = markedRange else { throw CocoaError(.featureUnsupported) }
        isExporting = true
        defer { isExporting = false }

        let asset = AVURLAsset(url: url)
        let preset = reencode ? AVAssetExportPresetHighestQuality : AVAssetExportPresetPassthrough
        guard let session = AVAssetExportSession(asset: asset, presetName: preset) else {
            throw CocoaError(.featureUnsupported)
        }
        session.timeRange = range

        let ext = url.pathExtension.lowercased()
        let type: AVFileType = ext == "wav" ? .wav : (ext == "mov" ? .mov : (ext == "m4v" ? .m4v : .mp4))
        let folder = url.deletingLastPathComponent()
        // Oculto mientras se escribe: la cuadrícula no debe mostrar un video a medias.
        let temporary = folder.appendingPathComponent(".xviewer-\(UUID().uuidString).\(ext)")
        do {
            try await session.export(to: temporary, as: type)
            return try Self.moveToFreeName(temporary, named: url.deletingPathExtension().lastPathComponent + "_corte", ext: ext, in: folder)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    nonisolated private static func writeAtomically(named name: String, ext: String, in folder: URL,
                                                    write: (URL) throws -> Void) throws -> URL {
        let temporary = folder.appendingPathComponent(".xviewer-\(UUID().uuidString).\(ext)")
        do {
            try write(temporary)
            return try moveToFreeName(temporary, named: name, ext: ext, in: folder)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    /// Nunca sobrescribe: agrega `_1`, `_2`... como el resto de la app.
    nonisolated private static func moveToFreeName(_ temporary: URL, named name: String, ext: String, in folder: URL) throws -> URL {
        var target = folder.appendingPathComponent("\(name).\(ext)")
        var counter = 1
        while FileManager.default.fileExists(atPath: target.path) {
            target = folder.appendingPathComponent("\(name)_\(counter).\(ext)")
            counter += 1
        }
        try FileManager.default.moveItem(at: temporary, to: target)
        return target
    }
}
