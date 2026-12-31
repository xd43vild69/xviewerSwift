//
//  VideoPlayerView.swift
//  xviewerSwift
//
//  Reproductor de video para el visor a pantalla completa.
//

import SwiftUI
import AVKit
import CoreImage

/// Ajustes de imagen de un video. Los filtros de SwiftUI no afectan a AVPlayerView,
/// así que se aplican a cada fotograma con Core Image.
struct VideoAdjustments: Equatable {
    var saturation: Double = 1
    var contrast: Double = 1
    var brightness: Double = 0
    var isInverted = false
    var isBlackAndWhite = false
    var isFlippedHorizontal = false
    /// Giros de 90° en sentido horario (0...3).
    var quarterTurns = 0

    var isNeutral: Bool { self == VideoAdjustments() }

    func apply(to source: CIImage) -> CIImage {
        var image = source
        let effectiveSaturation = isBlackAndWhite ? 0 : saturation
        if effectiveSaturation != 1 || contrast != 1 || brightness != 0 {
            image = image.applyingFilter("CIColorControls", parameters: [
                kCIInputSaturationKey: effectiveSaturation,
                kCIInputContrastKey: contrast,
                kCIInputBrightnessKey: brightness
            ])
        }
        if isInverted {
            image = image.applyingFilter("CIColorInvert")
        }
        if isFlippedHorizontal {
            let extent = source.extent
            image = image.transformed(by: CGAffineTransform(a: -1, b: 0, c: 0, d: 1, tx: extent.minX + extent.maxX, ty: 0))
        }
        image = image.cropped(to: source.extent)
        if quarterTurns != 0 {
            let orientations: [CGImagePropertyOrientation] = [.up, .right, .down, .left]
            image = image.oriented(orientations[quarterTurns])
            image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        }
        return image
    }

    /// Copia de la composición con el lienzo ajustado al giro (90° y 270° intercambian ancho y alto).
    func composition(from base: AVVideoComposition) -> AVVideoComposition? {
        guard let copy = base.mutableCopy() as? AVMutableVideoComposition else { return nil }
        if quarterTurns % 2 != 0 {
            copy.renderSize = CGSize(width: base.renderSize.height, height: base.renderSize.width)
        }
        return copy
    }
}

/// Valor compartido con el hilo de render de AVFoundation.
final class VideoAdjustmentsBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = VideoAdjustments()

    var value: VideoAdjustments {
        get { lock.lock(); defer { lock.unlock() }; return stored }
        set { lock.lock(); defer { lock.unlock() }; stored = newValue }
    }
}

/// Reproductor nativo (AVPlayerView). Empieza a reproducir solo y se repite al terminar.
struct VideoPlayerView: NSViewRepresentable {
    let url: URL
    let review: VideoReview
    let adjustments: VideoAdjustments
    let speed: Float

    private var player: AVPlayer { review.player }

    @MainActor
    final class Coordinator {
        var url: URL?
        var accessedURL: URL?
        var endObserver: NSObjectProtocol?
        var compositionTask: Task<Void, Never>?
        var composition: AVVideoComposition?
        let box = VideoAdjustmentsBox()

        func release() {
            compositionTask?.cancel()
            compositionTask = nil
            composition = nil
            if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
            endObserver = nil
            accessedURL?.stopAccessingSecurityScopedResource()
            accessedURL = nil
        }

        /// Sin ajustes no hay composición: el video se reproduce tal cual.
        func refreshFilters(on item: AVPlayerItem) {
            guard !box.value.isNeutral else {
                item.videoComposition = nil
                return
            }
            if let composition {
                // Reasignar una copia redibuja el fotograma aunque esté en pausa
                item.videoComposition = box.value.composition(from: composition)
                return
            }
            guard compositionTask == nil else { return }
            compositionTask = Task { [weak self, box] in
                let built = try? await AVVideoComposition.videoComposition(with: item.asset) { request in
                    request.finish(with: box.value.apply(to: request.sourceImage), context: nil)
                }
                guard let self, !Task.isCancelled else { return }
                self.compositionTask = nil
                self.composition = built
                if built != nil { self.refreshFilters(on: item) }
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.videoGravity = .resizeAspect
        view.player = player
        context.coordinator.box.value = adjustments
        applySpeed()
        load(url, coordinator: context.coordinator)
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        let coordinator = context.coordinator
        let adjustmentsChanged = coordinator.box.value != adjustments
        coordinator.box.value = adjustments
        applySpeed()
        if coordinator.url != url {
            load(url, coordinator: coordinator)
        } else if adjustmentsChanged, let item = player.currentItem {
            coordinator.refreshFilters(on: item)
        }
    }

    static func dismantleNSView(_ view: AVPlayerView, coordinator: Coordinator) {
        view.player?.pause()
        view.player?.replaceCurrentItem(with: nil)
        view.player = nil
        coordinator.release()
    }

    /// `defaultRate` hace que el botón de play y la repetición respeten la velocidad.
    private func applySpeed() {
        guard player.defaultRate != speed else { return }
        player.defaultRate = speed
        if player.rate != 0 { player.rate = speed }
    }

    private func load(_ url: URL, coordinator: Coordinator) {
        coordinator.release()
        coordinator.url = url
        if url.startAccessingSecurityScopedResource() {
            coordinator.accessedURL = url
        }

        let item = AVPlayerItem(url: url)
        coordinator.endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak review] _ in
            MainActor.assumeIsolated { review?.didReachEnd() }
        }
        player.replaceCurrentItem(with: item)
        review.didLoad(item)
        coordinator.refreshFilters(on: item)
        player.play()
    }
}

/// Panel flotante con velocidad, sonido y ajustes de imagen.
struct VideoControlsPanel: View {
    @Binding var adjustments: VideoAdjustments
    @Binding var speed: Float
    let isMuted: Bool
    let toggleMute: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Picker("Velocidad", selection: $speed) {
                Text("0.5×").tag(Float(0.5))
                Text("0.75×").tag(Float(0.75))
                Text("1×").tag(Float(1))
            }
            .pickerStyle(.segmented)

            slider("Saturación", value: $adjustments.saturation, range: 0...2)
            slider("Contraste", value: $adjustments.contrast, range: 0.5...1.5)
            slider("Brillo", value: $adjustments.brightness, range: -0.5...0.5)

            Toggle("Colores invertidos (⌘I)", isOn: $adjustments.isInverted)

            HStack {
                Button(action: toggleMute) {
                    Label(isMuted ? "Activar sonido (M)" : "Silenciar (M)",
                          systemImage: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                }
                Spacer()
                Button("Restablecer") {
                    adjustments = VideoAdjustments()
                    speed = 1
                }
            }
        }
        .font(.system(size: 12))
        .padding(12)
        .frame(width: 300)
        .background(.ultraThinMaterial)
        .cornerRadius(10)
    }

    private func slider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack {
            Text(title).frame(width: 70, alignment: .leading)
            Slider(value: value, in: range)
        }
    }
}

/// Barra mínima de reproducción: solo iconos y una línea de progreso.
struct VideoTransportBar: View {
    let isAudio: Bool
    let player: AVPlayer
    let isMuted: Bool
    let speed: Float
    let toggleMute: () -> Void
    let cycleSpeed: () -> Void
    let toggleAdjustments: () -> Void
    @ObservedObject var review: VideoReview
    let saveFrame: () -> Void
    let exportRange: () -> Void

    @State private var isPlaying = false
    @State private var current: Double = 0
    @State private var duration: Double = 0
    @State private var isScrubbing = false
    @State private var isHovering = false

    private let ticker = Timer.publish(every: 0.1, on: .main, in: .common).autoconnect()

    var body: some View {
        HStack(spacing: 8) {
            icon(isPlaying ? "pause.fill" : "play.fill", help: "Reproducir / pausar (Espacio)") {
                review.togglePlayback()
            }
            time(current)
            scrubber
            time(duration)
            if !isAudio {
                icon("camera", help: "Guardar fotograma (F)", action: saveFrame)
            }
            if review.isExporting {
                ProgressView().controlSize(.mini).frame(width: 22, height: 20)
            } else {
                icon("scissors", help: "Exportar tramo marcado (E). Marca entrada con I y salida con O", action: exportRange)
                    .opacity(review.hasMarks ? 1 : 0.4)
            }
            icon(isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", help: "Sonido (M)", action: toggleMute)
            Button(action: cycleSpeed) {
                Text(speed == 1 ? "1×" : "\(String(speed))×")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .frame(width: 34, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Velocidad (S)")
            if !isAudio {
                icon("slider.horizontal.3", help: "Ajustes de imagen (A)", action: toggleAdjustments)
            }
        }
        .foregroundColor(.white)
        .padding(.horizontal, 10)
        .frame(height: 24)
        .background(Color.black.opacity(0.45), in: Capsule())
        .contentShape(Capsule())
        // Evita que un clic en la barra llegue al fondo y cierre el visor
        .onTapGesture {}
        .opacity(isHovering || isScrubbing ? 1 : 0.55)
        .onHover { isHovering = $0 }
        .onReceive(ticker) { _ in refresh() }
    }

    private var scrubber: some View {
        GeometryReader { geometry in
            let progress = duration > 0 ? min(max(current / duration, 0), 1) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.3))
                Capsule().fill(Color.white).frame(width: geometry.size.width * progress)
                if let range = review.markedRange, duration > 0 {
                    let start = range.start.seconds / duration * geometry.size.width
                    let width = range.duration.seconds / duration * geometry.size.width
                    Rectangle().fill(Color.orange.opacity(0.75))
                        .frame(width: max(width, 2), height: 7)
                        .offset(x: start)
                        .allowsHitTesting(false)
                }
            }
            .frame(height: 3)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard duration > 0, geometry.size.width > 0 else { return }
                        isScrubbing = true
                        current = min(max(value.location.x / geometry.size.width, 0), 1) * duration
                        player.seek(to: CMTime(seconds: current, preferredTimescale: 600),
                                    toleranceBefore: .zero, toleranceAfter: .zero)
                    }
                    .onEnded { _ in isScrubbing = false }
            )
        }
    }

    private func refresh() {
        isPlaying = player.timeControlStatus != .paused
        let total = player.currentItem?.duration.seconds ?? 0
        duration = total.isFinite ? total : 0
        if !isScrubbing {
            let now = player.currentTime().seconds
            current = now.isFinite ? now : 0
        }
    }

    private func time(_ seconds: Double) -> some View {
        let total = Int(seconds)
        return Text(String(format: "%d:%02d", total / 60, total % 60))
            .font(.system(size: 10, design: .monospaced))
    }

    private func icon(_ name: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 11))
                .frame(width: 22, height: 20)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}
