//
//  AudioWaveform.swift
//  xviewerSwift
//
//  Forma de onda de los archivos de audio: miniatura y visor a pantalla completa.
//

import SwiftUI
import AVFoundation

enum AudioWaveform {
    /// Pico (0...1) de cada uno de los `count` tramos del archivo. Lee por bloques para no
    /// cargar el audio completo en memoria.
    static func peaks(of url: URL, count: Int) -> [Float]? {
        let isAccessed = url.startAccessingSecurityScopedResource()
        defer { if isAccessed { url.stopAccessingSecurityScopedResource() } }

        guard count > 0, let file = try? AVAudioFile(forReading: url), file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 65_536) else { return nil }

        var peaks = [Float](repeating: 0, count: count)
        var position: AVAudioFramePosition = 0
        while position < file.length {
            guard !Task.isCancelled else { return nil }
            guard (try? file.read(into: buffer)) != nil, buffer.frameLength > 0,
                  let channels = buffer.floatChannelData else { break }
            for frame in 0..<Int(buffer.frameLength) {
                let bucket = min(Int((position + AVAudioFramePosition(frame)) * AVAudioFramePosition(count) / file.length), count - 1)
                for channel in 0..<Int(buffer.format.channelCount) {
                    peaks[bucket] = max(peaks[bucket], min(abs(channels[channel][frame]), 1))
                }
            }
            position += AVAudioFramePosition(buffer.frameLength)
        }
        return peaks
    }

    /// Miniatura cuadrada con fondo opaco (la caché de disco guarda JPEG).
    static func thumbnail(of url: URL, pixelSize: Int) -> NSImage? {
        let bars = max(pixelSize / 4, 1)
        guard let peaks = peaks(of: url, count: bars),
              let context = CGContext(data: nil, width: pixelSize, height: pixelSize, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        let side = CGFloat(pixelSize)
        context.setFillColor(CGColor(gray: 0.13, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: side, height: side))
        context.setFillColor(CGColor(red: 0.35, green: 0.82, blue: 0.6, alpha: 1))
        let step = side / CGFloat(bars)
        for (index, peak) in peaks.enumerated() {
            let height = max(CGFloat(peak) * side * 0.8, 1)
            context.fill(CGRect(x: CGFloat(index) * step, y: (side - height) / 2, width: step * 0.7, height: height))
        }
        return context.makeImage().map { NSImage(cgImage: $0, size: .zero) }
    }
}

/// Forma de onda con cabezal y tramo marcado. Clic o arrastre para mover el cabezal.
struct AudioWaveformView: View {
    let url: URL
    @ObservedObject var review: VideoReview

    @State private var peaks: [Float] = []
    @State private var failed = false
    @State private var current: Double = 0
    @State private var duration: Double = 0

    private let ticker = Timer.publish(every: 1 / 30, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(spacing: 14) {
            Text(url.lastPathComponent)
                .font(.system(size: 14, weight: .medium))
                .lineLimit(1)
            waveform
                .frame(height: 260)
                .background(Color(white: 0.1), in: RoundedRectangle(cornerRadius: 10))
                // Evita que un clic en la onda llegue al fondo y cierre el visor
                .onTapGesture {}
            Text("\(timecode(current))  /  \(timecode(duration))")
                .font(.system(size: 22, weight: .medium, design: .monospaced))
        }
        .foregroundColor(.white)
        .padding(.horizontal, 40)
        .task(id: url) {
            peaks = []
            failed = false
            let source = url
            let task = Task.detached(priority: .userInitiated) { AudioWaveform.peaks(of: source, count: 1600) }
            let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
            guard !Task.isCancelled else { return }
            peaks = result ?? []
            failed = result == nil
        }
        .onReceive(ticker) { _ in
            let total = review.player.currentItem?.duration.seconds ?? 0
            duration = total.isFinite ? total : 0
            let now = review.player.currentTime().seconds
            current = now.isFinite ? max(now, 0) : 0
        }
    }

    private var waveform: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .leading) {
                Canvas { context, size in
                    guard !peaks.isEmpty else { return }
                    var path = Path()
                    let step = size.width / CGFloat(peaks.count)
                    for (index, peak) in peaks.enumerated() {
                        let height = max(CGFloat(peak) * size.height * 0.92, 1)
                        path.addRect(CGRect(x: CGFloat(index) * step, y: (size.height - height) / 2,
                                            width: max(step * 0.75, 0.5), height: height))
                    }
                    context.fill(path, with: .color(Color(red: 0.35, green: 0.82, blue: 0.6)))
                }
                if peaks.isEmpty {
                    Group {
                        if failed {
                            Text("No se pudo leer el audio")
                        } else {
                            ProgressView()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                if duration > 0 {
                    if let range = review.markedRange {
                        Rectangle().fill(Color.orange.opacity(0.28))
                            .frame(width: max(range.duration.seconds / duration * width, 2))
                            .offset(x: range.start.seconds / duration * width)
                    }
                    Rectangle().fill(Color.red)
                        .frame(width: 2)
                        .offset(x: min(current / duration, 1) * width)
                }
            }
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard duration > 0, width > 0 else { return }
                        current = min(max(value.location.x / width, 0), 1) * duration
                        review.player.seek(to: CMTime(seconds: current, preferredTimescale: 600_000),
                                           toleranceBefore: .zero, toleranceAfter: .zero)
                    }
            )
        }
    }

    /// Código de tiempo como en DaVinci (HH:MM:SS:FF).
    private func timecode(_ seconds: Double) -> String {
        let fps = Int(review.framesPerSecond.rounded())
        let frames = Int((seconds * Double(fps) + 0.01).rounded(.down))
        let total = frames / fps
        return String(format: "%02d:%02d:%02d:%02d", total / 3600, total / 60 % 60, total % 60, frames % fps)
    }
}
