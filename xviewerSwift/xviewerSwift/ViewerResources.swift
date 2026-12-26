import AppKit

// Recursos con ciclo de vida manual del visor. Son clases y no valores en @State porque
// `.onDisappear` puede ejecutarse con la vista ya desmontada: ahí asignar un @State no tiene
// efecto, y el recurso seguiría reteniendo a la vista que lo guarda.

/// Monitor local de eventos. `remove()` lo quita y libera lo que capturó su handler.
final class EventMonitor {
    private var token: Any?

    var isInstalled: Bool { token != nil }

    func install(_ mask: NSEvent.EventTypeMask, handler: @escaping (NSEvent) -> NSEvent?) {
        remove()
        token = NSEvent.addLocalMonitorForEvents(matching: mask, handler: handler)
    }

    func remove() {
        if let token { NSEvent.removeMonitor(token) }
        token = nil
    }

    deinit { remove() }
}

/// Avanza los fotogramas de un GIF hasta que se llama a `stop()`. Usar desde el hilo principal.
final class GIFTicker {
    private var timer: Timer?

    func start(_ frames: [GIFFrame], onFrame: @escaping (Int) -> Void) {
        stop()
        guard frames.count > 1 else { return }
        schedule(durations: frames.map(\.duration), index: 0, onFrame: onFrame)
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func schedule(durations: [Double], index: Int, onFrame: @escaping (Int) -> Void) {
        timer = Timer.scheduledTimer(withTimeInterval: durations[index], repeats: false) { [weak self] _ in
            guard let self else { return }
            let next = (index + 1) % durations.count
            self.schedule(durations: durations, index: next, onFrame: onFrame)
            onFrame(next)
        }
    }

    deinit { timer?.invalidate() }
}

/// Contenido decodificado para el visor.
enum ViewerContent {
    case image(NSImage)
    case gif([GIFFrame])
}

/// Carga solo lo último que se pidió: descarta lo pendiente y no entrega resultados viejos.
/// Usar desde el hilo principal.
final class LatestLoader {
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        // Dos: una lectura lenta que ya empezó (disco de red) no debe bloquear a la siguiente.
        queue.maxConcurrentOperationCount = 2
        queue.qualityOfService = .userInteractive
        return queue
    }()
    private var current: Operation?

    /// `work` corre en segundo plano y puede consultar si fue cancelado; `deliver`, en el hilo principal.
    func load(_ work: @escaping (_ isCancelled: () -> Bool) -> ViewerContent?,
              deliver: @escaping (ViewerContent) -> Void) {
        cancel()
        let operation = BlockOperation()
        operation.addExecutionBlock { [weak self, unowned operation] in
            guard !operation.isCancelled else { return }
            let content = work { operation.isCancelled }
            DispatchQueue.main.async { [weak operation] in
                guard let self, let operation, self.current === operation else { return }
                self.current = nil
                if let content { deliver(content) }
            }
        }
        current = operation
        queue.addOperation(operation)
    }

    func cancel() {
        current?.cancel()
        current = nil
    }
}
