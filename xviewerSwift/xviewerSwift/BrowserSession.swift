import SwiftUI
import UniformTypeIdentifiers
import QuickLookThumbnailing
import Darwin

// MARK: - Thumbnail Loader (Per-Pane Semaphore)
class ThumbnailLoader {
    static let shared = ThumbnailLoader()
    private var activeTasks = 0
    private var _maxTasks = 8
    private var pendingContinuations: [(UUID, CheckedContinuation<Void, Error>)] = []
    private let lock = NSLock()

    /// Acceso protegido por lock: se escribe desde el main actor y se lee desde tareas concurrentes.
    var maxTasks: Int {
        get { lock.lock(); defer { lock.unlock() }; return _maxTasks }
        set { lock.lock(); defer { lock.unlock() }; _maxTasks = newValue }
    }

    func wait() async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if activeTasks < _maxTasks {
                    activeTasks += 1
                    lock.unlock()
                    continuation.resume(returning: ())
                } else {
                    pendingContinuations.append((id, continuation))
                    lock.unlock()
                }
            }
        } onCancel: {
            lock.lock()
            if let index = pendingContinuations.firstIndex(where: { $0.0 == id }) {
                let continuation = pendingContinuations.remove(at: index).1
                lock.unlock()
                continuation.resume(throwing: CancellationError())
            } else {
                lock.unlock()
            }
        }
    }

    func signal() {
        lock.lock()
        activeTasks -= 1

        if !pendingContinuations.isEmpty && activeTasks < _maxTasks {
            activeTasks += 1
            let continuation = pendingContinuations.removeFirst().1
            lock.unlock()
            continuation.resume(returning: ())
        } else {
            lock.unlock()
        }
    }

    func reset() {
        lock.lock()
        for (_, continuation) in pendingContinuations {
            continuation.resume(throwing: CancellationError())
        }
        pendingContinuations.removeAll()
        activeTasks = 0
        lock.unlock()
    }
}

// MARK: - File Operation State
@MainActor
class FileOperationState: ObservableObject {
    @Published var isActive = false
    @Published var currentFile = ""
    @Published var progress: Double = 0
    @Published var totalCount = 0
    @Published var processedCount = 0
    @Published var errorMessage: String?

    var cancellationToken = UUID()

    func reset() {
        isActive = false
        currentFile = ""
        progress = 0
        totalCount = 0
        processedCount = 0
        errorMessage = nil
    }
}

// MARK: - Undo/Redo Types
/// Ruta original y ruta final real de un archivo movido (el nombre puede cambiar por colisión).
struct MovedItem {
    let from: URL
    let to: URL
}

enum FileOperationType {
    /// `createdFolders`: carpetas hechas para la operación; al deshacer se quitan si quedaron vacías.
    case move(items: [MovedItem], createdFolders: [URL] = [])
    case copy(destinations: [URL])
    case rename(items: [MovedItem])
    case createFolder(folderURL: URL)
    /// `to` es dónde quedó cada archivo dentro de la Papelera.
    case delete(items: [MovedItem])
    case tag(previous: [URL: FinderColor?])
    case overwrite(target: URL, backup: URL)
}

struct UndoableAction {
    let operation: FileOperationType
    let timestamp: Date

    var actionDescription: String {
        switch operation {
        case .move(let items, _):
            let count = items.count
            return count == 1 ? "Moved '\(items[0].from.lastPathComponent)'" : "Moved \(count) items"
        case .copy(let destinations):
            let count = destinations.count
            return count == 1 ? "Copied '\(destinations[0].lastPathComponent)'" : "Copied \(count) items"
        case .rename(let items):
            let count = items.count
            return count == 1 ? "Renamed '\(items[0].from.lastPathComponent)'" : "Renamed \(count) items"
        case .createFolder(let url): return "Created '\(url.lastPathComponent)'"
        case .delete(let items):
            let count = items.count
            return count == 1 ? "Deleted '\(items[0].from.lastPathComponent)'" : "Deleted \(count) items"
        case .tag(let previous): return "Tagged \(previous.count) item\(previous.count == 1 ? "" : "s")"
        case .overwrite(let target, _): return "Edited '\(target.lastPathComponent)'"
        }
    }
}

@MainActor
class BrowserSession: ObservableObject {
    @Published var currentColumnCount: Int = 1
    /// Cuadrícula o lista; los paneles nuevos arrancan con la última elegida.
    @Published var viewMode: PaneViewMode = .saved {
        didSet { UserDefaults.standard.set(viewMode.rawValue, forKey: PaneViewMode.defaultsKey) }
    }
    @Published var currentFolderURL: URL? {
        didSet { if oldValue != currentFolderURL { updateWatcher() } }
    }
    @Published var folderContents: [FileItem] = []
    @Published var fullScreenImageURL: URL?
    @Published var selectedItemURLs: Set<URL> = []
    @Published var activeItemURL: URL?
    @Published var currentSortOrder: SortOrder = .date {
        didSet {
            self.allFolderContents = self.sortItems(allFolderContents)
            updateFilteredFolderContents()
        }
    }
    @Published var metadataString: String = ""
    @Published var otherFileCount: Int = 0
    /// Activo por defecto: ocultar archivos hace que una carpeta con contenido parezca vacía.
    @Published var showAllFiles: Bool = true

    @Published var filterText: String = "" {
        didSet {
            updateFilteredFolderContents()
        }
    }
    @Published var isFilterBarPresented: Bool = false
    /// Consulta escrita en la consola; se suma al filtro de texto.
    var consoleQuery: FileQuery? {
        didSet { if oldValue != consoleQuery { updateFilteredFolderContents() } }
    }
    /// Estado de la consola de este panel.
    private(set) lazy var console = ConsoleModel(session: self)
    var allFolderContents: [FileItem] = []

    func updateFilteredFolderContents() {
        keepsScrollPosition = false
        let trimmedFilter = filterText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedFilter.isEmpty && consoleQuery == nil {
            self.folderContents = allFolderContents
        } else {
            self.folderContents = allFolderContents.filter { item in
                (trimmedFilter.isEmpty || item.name.localizedCaseInsensitiveContains(trimmedFilter))
                    && (consoleQuery?.matches(item) ?? true)
            }
        }
        
        // Ensure active and selected items are still in the visible set
        let visibleURLs = Set(self.folderContents.map { $0.url })
        self.selectedItemURLs = self.selectedItemURLs.intersection(visibleURLs)
        if let active = self.activeItemURL, !visibleURLs.contains(active) {
            self.activeItemURL = self.folderContents.first?.url
            if let firstVisible = self.folderContents.first?.url {
                self.selectedItemURLs = [firstVisible]
            } else {
                self.selectedItemURLs = []
            }
        }
    }

    /// Referencia compartida para registrar visitas recientes desde cualquier ruta de navegación
    /// (incluyendo Enter key y navegar a carpeta padre, que antes no registraban).
    weak var sidebarManager: SidebarManager?

    /// La carpeta actual ya se listó al menos una vez; distingue recargar de entrar por primera vez.
    private var hasLoadedFolder = false
    /// Archivos a seleccionar cuando termine la recarga en curso (recién pegados, renombrados...).
    private var pendingSelection: [URL] = []
    /// La última actualización no debe mover el scroll: el usuario puede estar viendo otra zona.
    private(set) var keepsScrollPosition = false

    private var watcher: FolderWatcher?
    private var isWatching = false
    private var needsAutoRefresh = false
    private var autoRefreshTask: Task<Void, Never>?

    /// Range selection state: tracks anchor point for Shift+Arrow deselection (Finder-style)
    var selectionAnchorURL: URL?
    private var selectionAnchorIndex: Int? {
        guard let anchor = selectionAnchorURL else { return nil }
        return folderContents.firstIndex(where: { $0.url == anchor })
    }
    /// Selection that existed when the anchor was set (e.g. Ctrl+Click disjunct sets).
    /// Each Shift+Arrow computes `base ∪ range` so contracting the range deselects correctly.
    var selectionBaseURLs: Set<URL> = []

    private var loadTask: Task<Void, Never>?
    private var metadataTask: Task<Void, Never>?
    private var preloadTask: Task<Void, Never>?

    lazy var thumbnailLoader: ThumbnailLoader = ThumbnailLoader()

    @Published var isShowingProperties = false
    @Published var propertiesURL: URL?
    
    @Published var isShowingSingleRenameAlert = false
    @Published var singleRenameBaseName: String = ""
    @Published var itemToRename: URL?

    @Published var isShowingBulkRenameAlert = false
    @Published var bulkRenameBaseName: String = ""
    @Published var showCopiedFeedback: Bool = false
    @Published var notificationMessage: String? = nil
    @Published var folderHistory: [URL: URL] = [:]
    @Published var compareImageURLs: [URL]? = nil
    @Published private(set) var undoHistory: [UndoableAction] = []
    private var viewerMoves: [Date: URL] = [:]
    private var isViewerMoving = false
    @Published private(set) var canUndo: Bool = false
    /// Aumenta cuando un undo ya terminó en disco, para que el otro panel se recargue a tiempo.
    @Published private(set) var completedUndoCount = 0

    // Navigation history stack (back/forward)
    @Published var navigationHistory: [URL] = []
    @Published var navigationIndex: Int = -1

    @Published var fileOperation = FileOperationState()

    // Click tracking para prevenir falsos positivos de doble clic entre diferentes ítems
    var lastClickURL: URL? = nil
    var lastClickTime: TimeInterval = 0

    func resetClickTracking() {
        lastClickURL = nil
        lastClickTime = 0
    }

    func handleItemClick(_ item: FileItem, modifiers: NSEvent.ModifierFlags = NSEvent.modifierFlags, loadFolderAction: (URL) -> Void) {
        let now = ProcessInfo.processInfo.systemUptime
        let isDoubleClick = modifiers.isDisjoint(with: [.shift, .command]) && (lastClickURL == item.url) && ((now - lastClickTime) < NSEvent.doubleClickInterval)

        if isDoubleClick {
            resetClickTracking()
            if item.isDirectory {
                self.activeItemURL = item.url
                self.selectedItemURLs = [item.url]
                loadFolderAction(item.url)
            } else if item.isMedia {
                self.activeItemURL = item.url
                self.selectedItemURLs = [item.url]
                self.fullScreenImageURL = item.url
            }
        } else {
            lastClickURL = item.url
            lastClickTime = now
            if !modifiers.isDisjoint(with: [.shift, .command]) { resetClickTracking() }
            if modifiers.contains(.shift) {
                self.extendSelection(to: item.url)
                return
            }
            if modifiers.contains(.command) {
                if self.selectedItemURLs.contains(item.url) {
                    self.selectedItemURLs.remove(item.url)
                } else {
                    self.selectedItemURLs.insert(item.url)
                }
            } else {
                self.selectedItemURLs = [item.url]
            }
            self.activeItemURL = item.url
            self.updateSelectionAnchor(item.url)
        }
    }

    @Published var isShowingDeleteConfirmation = false
    @Published var deleteConfirmationCount = 0
    private var pendingDeleteURLs: [URL] = []

    var imageItems: [FileItem] {
        folderContents.filter { !$0.isDirectory && $0.isImage }
    }

    /// Imágenes y videos, en el orden de la cuadrícula: lo que recorre el visor a pantalla completa.
    var mediaItems: [FileItem] {
        folderContents.filter { !$0.isDirectory && $0.isMedia }
    }

    var videoCount: Int {
        folderContents.filter { !$0.isDirectory && $0.isVideo }.count
    }

    var audioCount: Int {
        folderContents.filter { !$0.isDirectory && $0.isAudio }.count
    }

    var otherFilesDisplayCount: Int {
        showAllFiles ? folderContents.filter { !$0.isDirectory && !$0.isMedia }.count : otherFileCount
    }

    var canGoBack: Bool {
        navigationIndex > 0
    }

    var canGoForward: Bool {
        navigationIndex >= 0 && navigationIndex < navigationHistory.count - 1
    }

    func swapState(with other: BrowserSession) {
        self.objectWillChange.send()
        other.objectWillChange.send()

        loadTask?.cancel()
        metadataTask?.cancel()
        preloadTask?.cancel()
        other.loadTask?.cancel()
        other.metadataTask?.cancel()
        other.preloadTask?.cancel()

        swap(&self.currentColumnCount, &other.currentColumnCount)
        swap(&self.viewMode, &other.viewMode)
        swap(&self.currentFolderURL, &other.currentFolderURL)
        swap(&self.folderContents, &other.folderContents)
        swap(&self.allFolderContents, &other.allFolderContents)
        swap(&self.fullScreenImageURL, &other.fullScreenImageURL)
        swap(&self.selectedItemURLs, &other.selectedItemURLs)
        swap(&self.activeItemURL, &other.activeItemURL)
        swap(&self.currentSortOrder, &other.currentSortOrder)
        swap(&self.metadataString, &other.metadataString)
        swap(&self.otherFileCount, &other.otherFileCount)
        swap(&self.showAllFiles, &other.showAllFiles)
        swap(&self.filterText, &other.filterText)
        swap(&self.isFilterBarPresented, &other.isFilterBarPresented)
        console.swapText(with: other.console)
        swap(&self.selectionAnchorURL, &other.selectionAnchorURL)
        swap(&self.hasLoadedFolder, &other.hasLoadedFolder)
        swap(&self.pendingSelection, &other.pendingSelection)
        swap(&self.selectionBaseURLs, &other.selectionBaseURLs)
        swap(&self.thumbnailLoader, &other.thumbnailLoader)
        swap(&self.isShowingProperties, &other.isShowingProperties)
        swap(&self.propertiesURL, &other.propertiesURL)
        swap(&self.isShowingSingleRenameAlert, &other.isShowingSingleRenameAlert)
        swap(&self.singleRenameBaseName, &other.singleRenameBaseName)
        swap(&self.itemToRename, &other.itemToRename)
        swap(&self.isShowingBulkRenameAlert, &other.isShowingBulkRenameAlert)
        swap(&self.bulkRenameBaseName, &other.bulkRenameBaseName)
        swap(&self.showCopiedFeedback, &other.showCopiedFeedback)
        swap(&self.notificationMessage, &other.notificationMessage)
        swap(&self.folderHistory, &other.folderHistory)
        swap(&self.compareImageURLs, &other.compareImageURLs)
        swap(&self.undoHistory, &other.undoHistory)
        swap(&self.viewerMoves, &other.viewerMoves)
        swap(&self.canUndo, &other.canUndo)
        swap(&self.navigationHistory, &other.navigationHistory)
        swap(&self.navigationIndex, &other.navigationIndex)
        swap(&self.fileOperation, &other.fileOperation)
        swap(&self.isShowingDeleteConfirmation, &other.isShowingDeleteConfirmation)
        swap(&self.deleteConfirmationCount, &other.deleteConfirmationCount)
        swap(&self.pendingDeleteURLs, &other.pendingDeleteURLs)
        self.resetClickTracking()
        other.resetClickTracking()
    }

    func copySelectedItemToClipboard() {
        guard !self.selectedItemURLs.isEmpty else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.writeObjects(self.selectedItemURLs.map { $0 as NSURL })
    }
    
    func pasteFromClipboard(move: Bool = false, completion: (() -> Void)? = nil) {
        guard let targetFolder = self.currentFolderURL else { return }
        let pasteboard = NSPasteboard.general

        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: nil) as? [URL], !urls.isEmpty {
            let fileURLs = withoutPairedRAWs(urls.filter { $0.isFileURL })
            guard !fileURLs.isEmpty else { return }

            let operationID = UUID()
            fileOperation.cancellationToken = operationID

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }

                DispatchQueue.main.async { [weak self] in
                    self?.fileOperation.isActive = true
                    self?.fileOperation.totalCount = fileURLs.count
                    self?.fileOperation.processedCount = 0
                }

                let destAccessed = targetFolder.startAccessingSecurityScopedResource()
                defer { if destAccessed { targetFolder.stopAccessingSecurityScopedResource() } }

                let fm = FileManager.default
                var successfullyProcessed: [URL] = []
                var pastedURLs: [URL] = []

                do {
                    for sourceURL in fileURLs {
                        if self.fileOperation.cancellationToken != operationID { break }

                        if sourceURL.deletingLastPathComponent().standardizedFileURL == targetFolder.standardizedFileURL {
                            DispatchQueue.main.async { [weak self] in
                                self?.fileOperation.processedCount += 1
                                self?.fileOperation.progress = Double(self?.fileOperation.processedCount ?? 0) / Double(fileURLs.count)
                            }
                            continue
                        }

                        let fileName = sourceURL.lastPathComponent
                        let ext = sourceURL.pathExtension.lowercased()
                        let isJpeg = ext == "jpg" || ext == "jpeg"

                        if isJpeg {
                            do {
                                if move {
                                    let (destJpeg, _) = try self.moveOrCopyImagePair(jpegURL: sourceURL, to: targetFolder, isCopy: false)
                                    pastedURLs.append(destJpeg)
                                    successfullyProcessed.append(sourceURL)
                                } else {
                                    let (destJpeg, destRaw) = try self.moveOrCopyImagePair(jpegURL: sourceURL, to: targetFolder, isCopy: true)
                                    pastedURLs.append(destJpeg)
                                    if let destRaw { pastedURLs.append(destRaw) }
                                    successfullyProcessed.append(sourceURL)
                                }
                            } catch {
                                print("Error \(move ? "moving" : "copying") JPEG pair \(fileName): \(error)")
                            }
                        } else {
                            let sourceAccessed = sourceURL.startAccessingSecurityScopedResource()
                            let originalName = sourceURL.deletingPathExtension().lastPathComponent
                            var finalURL = targetFolder.appendingPathComponent(fileName)

                            var counter = 1
                            while fm.fileExists(atPath: finalURL.path) {
                                let newName = ext.isEmpty ? "\(originalName)_\(counter)" : "\(originalName)_\(counter).\(ext)"
                                finalURL = targetFolder.appendingPathComponent(newName)
                                counter += 1
                            }

                            do {
                                if move {
                                    try fm.moveItem(at: sourceURL, to: finalURL)
                                } else {
                                    try fm.copyItem(at: sourceURL, to: finalURL)
                                }
                                pastedURLs.append(finalURL)
                                successfullyProcessed.append(sourceURL)
                            } catch {
                                print("Error \(move ? "moving" : "copying") file \(fileName): \(error)")
                            }

                            if sourceAccessed {
                                sourceURL.stopAccessingSecurityScopedResource()
                            }
                        }

                        DispatchQueue.main.async { [weak self] in
                            self?.fileOperation.processedCount += 1
                            self?.fileOperation.progress = Double(self?.fileOperation.processedCount ?? 0) / Double(fileURLs.count)
                            self?.fileOperation.currentFile = fileName
                        }
                    }

                    if !successfullyProcessed.isEmpty {
                        if !move {
                            let destinations = pastedURLs
                            DispatchQueue.main.async { [weak self] in
                                self?.recordOperation(.copy(destinations: destinations))
                            }
                        }

                        DispatchQueue.main.async { [weak self] in
                            if move {
                                self?.showNotification("Moved \(successfullyProcessed.count) items")
                            }
                            self?.refresh(selecting: pastedURLs)
                            self?.fileOperation.reset()
                            completion?()
                        }
                    } else {
                        DispatchQueue.main.async { [weak self] in
                            NSSound.beep()
                            self?.fileOperation.reset()
                        }
                    }
                }
            }
        } else if !move, let images = pasteboard.readObjects(forClasses: [NSImage.self], options: nil) as? [NSImage], let firstImage = images.first {
            guard let targetFolder = self.currentFolderURL else { return }

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }

                if let tiff = firstImage.tiffRepresentation, let bitmap = NSBitmapImageRep(data: tiff), let pngData = bitmap.representation(using: .png, properties: [:]) {
                    let formatter = DateFormatter()
                    formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
                    let fileName = "Pasted Image \(formatter.string(from: Date())).png"
                    let destinationURL = targetFolder.appendingPathComponent(fileName)
                    do {
                        try pngData.write(to: destinationURL)
                        DispatchQueue.main.async { [weak self] in
                            self?.refresh(selecting: [destinationURL])
                        }
                    } catch {
                        print("Error saving image: \(error)")
                        DispatchQueue.main.async {
                            NSSound.beep()
                        }
                    }
                } else {
                    DispatchQueue.main.async {
                        NSSound.beep()
                    }
                }
            }
        }
    }
    
    func selectAllItems() {
        self.selectedItemURLs = Set(self.folderContents.filter { !$0.isDirectory }.map { $0.url })
    }

    func selectAllItemsAndFolders() {
        self.selectedItemURLs = Set(self.folderContents.map { $0.url })
    }

    // MARK: - Búsqueda al escribir

    private var typedPrefix = ""
    private var lastTypedTime: TimeInterval = 0
    private static let typingTimeout: TimeInterval = 1.0

    /// Selecciona el primer elemento cuyo nombre empieza con lo tecleado, como el Finder.
    /// Repetir una misma letra recorre los elementos que empiezan con ella.
    /// - Returns: `false` si la tecla no pertenece a la búsqueda (p. ej. un espacio que debe abrir el archivo).
    @discardableResult
    func typeSelect(_ character: String, now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        if now - lastTypedTime > Self.typingTimeout { typedPrefix = "" }
        let candidate = typedPrefix + character

        func firstMatch(_ prefix: String) -> FileItem? {
            folderContents.first {
                $0.name.range(of: prefix, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil
            }
        }

        // El espacio también abre archivos: solo cuenta como texto si continúa un nombre real.
        if character == " " && (typedPrefix.isEmpty || firstMatch(candidate) == nil) { return false }

        typedPrefix = candidate
        lastTypedTime = now

        if candidate.count > 1, let match = firstMatch(candidate) {
            activeItemURL = match.url
            selectedItemURLs = [match.url]
        } else if Set(candidate.lowercased()).count == 1 {
            jumpToFirstItem(startingWith: character)
        }
        return true
    }

    /// Duplica la selección en la misma carpeta (⌘D) y deja seleccionadas las copias.
    func duplicateSelected() {
        guard let folder = currentFolderURL else { return }
        let selected = folderContents.map(\.url).filter { selectedItemURLs.contains($0) }
        guard !selected.isEmpty else { return }

        moveFiles(urls: selected, to: folder, isCopy: true, onCopied: { [weak self] copies in
            if copies.isEmpty {
                NSSound.beep()
                self?.showNotification("❌ No se pudo duplicar")
            } else {
                self?.refresh(selecting: copies)
            }
        })
    }

    /// Abre las propiedades del archivo seleccionado (⌘I).
    func showPropertiesOfSelection() {
        guard selectedItemURLs.count == 1, let url = selectedItemURLs.first,
              let item = folderContents.first(where: { $0.url == url }), !item.isDirectory else {
            showNotification("Selecciona un solo archivo para ver sus propiedades")
            return
        }
        propertiesURL = url
        isShowingProperties = true
    }

    func jumpToFirstItem(startingWith character: String) {
        guard !folderContents.isEmpty else { return }
        let prefix = character.lowercased()
        
        let currentIndex = folderContents.firstIndex { $0.url == activeItemURL } ?? -1
        var searchStartIndex = 0
        
        if currentIndex >= 0 {
            let currentItemName = folderContents[currentIndex].name.lowercased()
            if currentItemName.hasPrefix(prefix) {
                searchStartIndex = currentIndex + 1
            }
        }
        
        for i in searchStartIndex..<folderContents.count {
            if folderContents[i].name.lowercased().hasPrefix(prefix) {
                let match = folderContents[i]
                self.activeItemURL = match.url
                self.selectedItemURLs = [match.url]
                return
            }
        }
        
        if searchStartIndex > 0 {
            for i in 0...currentIndex {
                if folderContents[i].name.lowercased().hasPrefix(prefix) {
                    let match = folderContents[i]
                    self.activeItemURL = match.url
                    self.selectedItemURLs = [match.url]
                    return
                }
            }
        }
    }
    
    private func computeNextFocus(for itemURL: URL, excluding targets: Set<URL>, preferPrevious: Bool = false) -> URL? {
        let allItems = self.folderContents.filter { !$0.isDirectory }
        let targetPaths = Set(targets.map { $0.standardizedFileURL.path })

        let itemPath = itemURL.standardizedFileURL.path
        if let index = allItems.firstIndex(where: { $0.url.standardizedFileURL.path == itemPath }) {
            let searchRanges = preferPrevious
                ? [stride(from: index - 1, through: 0, by: -1), stride(from: index + 1, through: allItems.count - 1, by: 1)]
                : [stride(from: index + 1, through: allItems.count - 1, by: 1), stride(from: index - 1, through: 0, by: -1)]

            for range in searchRanges {
                for i in range {
                    if !targetPaths.contains(allItems[i].url.standardizedFileURL.path) {
                        return allItems[i].url
                    }
                }
            }
        }

        // 3. Fallback al primer item disponible que no esté en los removidos
        return allItems.first(where: { !targetPaths.contains($0.url.standardizedFileURL.path) })?.url
    }

    func deleteSelectedItem() {
        var targets = self.selectedItemURLs
        if let fsURL = self.fullScreenImageURL { targets.insert(fsURL) }
        delete(Array(targets))
    }

    /// Envía los archivos a la Papelera.
    func delete(_ targets: [URL]) {
        resetClickTracking()
        guard !targets.isEmpty else { return }

        pendingDeleteURLs = targets
        deleteConfirmationCount = targets.count
        performConfirmedDelete()
    }

    /// Quita de la lista lo ya borrado o movido. El foco se decide aquí y no al pedir la operación, porque
    /// el usuario pudo moverse mientras tanto: solo cambia si el elemento activo ya no está.
    private func removeFromList(_ removed: Set<URL>, preferPrevious: Bool = false) {
        // Si ya se abrió otra carpeta, su selección no se toca.
        guard allFolderContents.contains(where: { removed.contains($0.url) }) else { return }

        let current = fullScreenImageURL ?? activeItemURL
        let isCurrentRemoved = current.map(removed.contains) ?? false
        // La vecina se busca antes de quitar nada: después ya no se sabe dónde estaba.
        let next = isCurrentRemoved ? current.flatMap { computeNextFocus(for: $0, excluding: removed, preferPrevious: preferPrevious) } : current
        let remainingSelection = selectedItemURLs.subtracting(removed)

        allFolderContents.removeAll { removed.contains($0.url) }
        updateFilteredFolderContents()

        activeItemURL = next
        if isCurrentRemoved || remainingSelection.isEmpty {
            selectedItemURLs = next.map { [$0] } ?? []
        } else {
            selectedItemURLs = remainingSelection
        }
        if fullScreenImageURL != nil && isCurrentRemoved { fullScreenImageURL = next }
    }

    func performConfirmedDelete() {
        let targets = pendingDeleteURLs
        guard !targets.isEmpty else { return }
        pendingDeleteURLs = []

        let operationID = UUID()
        fileOperation.cancellationToken = operationID

        Task.detached(priority: .userInitiated) { [weak self] in
            guard let self else { return }

            await MainActor.run {
                self.fileOperation.isActive = true
                self.fileOperation.totalCount = targets.count
                self.fileOperation.processedCount = 0
            }

            var successCount = 0
            var deletedURLs: [URL] = []
            var trashed: [MovedItem] = []
            var hasErrors = false

            let accessedFlags = targets.map { $0.startAccessingSecurityScopedResource() }

            do {
                let locations = try await NSWorkspace.shared.recycle(targets)
                trashed = locations.map { MovedItem(from: $0.key, to: $0.value) }
                deletedURLs = targets
                successCount = targets.count
                await MainActor.run {
                    self.fileOperation.processedCount = successCount
                    self.fileOperation.progress = 1.0
                }
            } catch {
                hasErrors = true
                print("Error moving files to trash: \(error)")
                for url in targets {
                    if !FileManager.default.fileExists(atPath: url.path) {
                        deletedURLs.append(url)
                        successCount += 1
                        await MainActor.run {
                            self.fileOperation.processedCount = successCount
                            self.fileOperation.progress = Double(successCount) / Double(targets.count)
                        }
                    }
                }
            }

            for (url, accessed) in zip(targets, accessedFlags) {
                if accessed { url.stopAccessingSecurityScopedResource() }
            }

            await MainActor.run {
                if !deletedURLs.isEmpty { self.recordOperation(.delete(items: trashed)) }
                self.removeFromList(Set(deletedURLs))

                if hasErrors {
                    if successCount > 0 {
                        self.showNotification("⚠️ Enviados a papelera: \(successCount)/\(targets.count)")
                    } else {
                        self.showNotification("❌ No se pudo enviar a papelera")
                    }
                } else if successCount > 0 {
                    self.showNotification("✅ Enviados a papelera: \(successCount) archivos")
                }

                self.fileOperation.reset()
            }
        }
    }
    
    func moveItem(_ url: URL) {
        resetClickTracking()
        var targets = self.selectedItemURLs
        if !targets.contains(url) { targets.insert(url) }

        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Move"
        panel.message = "Choose destination folder"

        if panel.runModal() == .OK, let destinationURL = panel.url {
            let operationID = UUID()
            fileOperation.cancellationToken = operationID

            let targets = withoutPairedRAWs(Array(targets))
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }

                DispatchQueue.main.async { [weak self] in
                    self?.fileOperation.isActive = true
                    self?.fileOperation.totalCount = targets.count
                    self?.fileOperation.processedCount = 0
                }

                var movedURLs: Set<URL> = []

                do {
                    var processedCount = 0
                    for tURL in targets {
                        if self.fileOperation.cancellationToken != operationID { break }

                        let fileName = tURL.lastPathComponent
                        let ext = tURL.pathExtension.lowercased()
                        let isJpeg = ext == "jpg" || ext == "jpeg"

                        if isJpeg {
                            let companionSource = self.findCompanionCR2(for: tURL)
                            _ = try self.moveOrCopyImagePair(jpegURL: tURL, to: destinationURL, isCopy: false)
                            movedURLs.insert(tURL)
                            if let cr2 = companionSource {
                                movedURLs.insert(cr2)
                            }
                        } else {
                            let originalName = tURL.deletingPathExtension().lastPathComponent
                            var finalURL = destinationURL.appendingPathComponent(fileName)

                            var counter = 1
                            while FileManager.default.fileExists(atPath: finalURL.path) {
                                let newName = ext.isEmpty ? "\(originalName)_\(counter)" : "\(originalName)_\(counter).\(ext)"
                                finalURL = destinationURL.appendingPathComponent(newName)
                                counter += 1
                            }

                            try FileManager.default.moveItem(at: tURL, to: finalURL)
                            movedURLs.insert(tURL)
                        }

                        processedCount += 1
                        DispatchQueue.main.async { [weak self] in
                            self?.fileOperation.processedCount = processedCount
                            self?.fileOperation.progress = Double(processedCount) / Double(targets.count)
                            self?.fileOperation.currentFile = fileName
                        }
                    }

                    DispatchQueue.main.async { [weak self] in
                        guard let self = self else { return }
                        self.removeFromList(movedURLs)
                        self.updateMetadata(for: self.activeItemURL)
                        self.fileOperation.reset()
                    }
                } catch {
                    DispatchQueue.main.async { [weak self] in
                        print("Error moving file: \(error)")
                        NSSound.beep()
                        self?.fileOperation.reset()
                    }
                }
            }
        }
    }
    
    
    func showNotification(_ message: String) {
        notificationMessage = message
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) {
            if self.notificationMessage == message {
                self.notificationMessage = nil
            }
        }
    }

    static let supportedRawExtensions = ["cr2", "CR2", "raf", "RAF"]

    private func findCompanionCR2(for jpegURL: URL) -> URL? {
        let baseName = jpegURL.deletingPathExtension().lastPathComponent
        let directory = jpegURL.deletingLastPathComponent()

        for rawExt in Self.supportedRawExtensions {
            let rawURL = directory.appendingPathComponent("\(baseName).\(rawExt)")
            if FileManager.default.fileExists(atPath: rawURL.path) {
                // El disco no distingue mayúsculas: usa el nombre real (.CR2) para que coincida con la cuadrícula.
                let realPath = (try? rawURL.resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath
                let realName = realPath.map { ($0 as NSString).lastPathComponent } ?? rawURL.lastPathComponent
                return directory.appendingPathComponent(realName)
            }
        }
        return nil
    }

    /// Quita los RAW cuyo JPEG también está en la lista: ya viajan con él, y procesarlos
    /// aparte los duplicaría o haría fallar al JPEG por colisión.
    private func withoutPairedRAWs(_ urls: [URL]) -> [URL] {
        let companions = Set(urls
            .filter { ["jpg", "jpeg"].contains($0.pathExtension.lowercased()) }
            .compactMap { findCompanionCR2(for: $0)?.standardizedFileURL.path })
        return urls.filter { !companions.contains($0.standardizedFileURL.path) }
    }

    private func nextAvailableName(baseName: String, extension ext: String, in folder: URL) -> String {
        let finalName = ext.isEmpty ? baseName : "\(baseName).\(ext)"
        let finalURL = folder.appendingPathComponent(finalName)

        if !FileManager.default.fileExists(atPath: finalURL.path) {
            return baseName
        }

        var counter = 1
        while true {
            let newName = "\(baseName)_\(counter)"
            let newFullName = ext.isEmpty ? newName : "\(newName).\(ext)"
            let newURL = folder.appendingPathComponent(newFullName)
            if !FileManager.default.fileExists(atPath: newURL.path) {
                return newName
            }
            counter += 1
        }
    }

    private func moveOrCopyImagePair(
        jpegURL: URL,
        to destinationDir: URL,
        isCopy: Bool = false
    ) throws -> (URL, URL?) {
        let fm = FileManager.default

        let jpegSourceAccessed = jpegURL.startAccessingSecurityScopedResource()
        defer { if jpegSourceAccessed { jpegURL.stopAccessingSecurityScopedResource() } }

        let baseName = jpegURL.deletingPathExtension().lastPathComponent
        let jpegExt = jpegURL.pathExtension

        let companion = findCompanionCR2(for: jpegURL)
        let companionAccessed = companion.map { $0.startAccessingSecurityScopedResource() } ?? false
        defer { if companionAccessed { companion?.stopAccessingSecurityScopedResource() } }

        let nextName = nextAvailableName(baseName: baseName, extension: jpegExt, in: destinationDir)

        let finalJpegURL = destinationDir.appendingPathComponent(
            jpegExt.isEmpty ? nextName : "\(nextName).\(jpegExt)"
        )
        let finalCR2URL = companion.map { rawURL in
            destinationDir.appendingPathComponent("\(nextName).\(rawURL.pathExtension)")
        }

        if fm.fileExists(atPath: finalJpegURL.path) {
            throw NSError(domain: "BrowserSession", code: -1,
                         userInfo: [NSLocalizedDescriptionKey: "JPEG file already exists at destination"])
        }

        if let finalCR2 = finalCR2URL, fm.fileExists(atPath: finalCR2.path) {
            throw NSError(domain: "BrowserSession", code: -1,
                         userInfo: [NSLocalizedDescriptionKey: "RAW file already exists at destination"])
        }

        var jpegDone = false
        do {
            if isCopy {
                try fm.copyItem(at: jpegURL, to: finalJpegURL)
                jpegDone = true
                if let companion = companion, let finalCR2 = finalCR2URL {
                    try fm.copyItem(at: companion, to: finalCR2)
                }
            } else {
                try fm.moveItem(at: jpegURL, to: finalJpegURL)
                jpegDone = true
                if let companion = companion, let finalCR2 = finalCR2URL {
                    try fm.moveItem(at: companion, to: finalCR2)
                }
            }
        } catch {
            // Falló el RAW: regresar el JPEG a su lugar. Solo se borra el destino si es una copia.
            if jpegDone {
                if isCopy {
                    try? fm.removeItem(at: finalJpegURL)
                } else {
                    try? fm.moveItem(at: finalJpegURL, to: jpegURL)
                }
            }
            throw error
        }

        return (finalJpegURL, finalCR2URL)
    }

    /// Mueve (por defecto) o copia archivos al directorio destino.
    /// En modo copia los archivos de origen se conservan y la selección no cambia.
    func moveFiles(urls: [URL], to destinationDir: URL, isCopy: Bool = false, onCopied: (([URL]) -> Void)? = nil, completion: (() -> Void)? = nil) {
        resetClickTracking()
        let operationID = UUID()
        fileOperation.cancellationToken = operationID

        let urls = withoutPairedRAWs(urls)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }

            DispatchQueue.main.async { [weak self] in
                self?.fileOperation.isActive = true
                self?.fileOperation.totalCount = urls.count
                self?.fileOperation.processedCount = 0
            }

            let destAccessed = destinationDir.startAccessingSecurityScopedResource()
            defer { if destAccessed { destinationDir.stopAccessingSecurityScopedResource() } }

            var successfullyMoved: Set<URL> = []
            var movedItems: [MovedItem] = []
            var copiedDestinations: [URL] = []
            let fm = FileManager.default

            do {
                var processedCount = 0
                for sourceURL in urls {
                    if self.fileOperation.cancellationToken != operationID { break }

                    let fileName = sourceURL.lastPathComponent
                    let ext = sourceURL.pathExtension.lowercased()
                    let isJpeg = ext == "jpg" || ext == "jpeg"

                    if isJpeg {
                        do {
                            let companionSource = self.findCompanionCR2(for: sourceURL)
                            let (destJpeg, destCR2) = try self.moveOrCopyImagePair(jpegURL: sourceURL, to: destinationDir, isCopy: isCopy)
                            if isCopy {
                                copiedDestinations.append(destJpeg)
                                if let destCR2 { copiedDestinations.append(destCR2) }
                            } else {
                                successfullyMoved.insert(sourceURL)
                                movedItems.append(MovedItem(from: sourceURL, to: destJpeg))
                                if let cr2Source = companionSource {
                                    successfullyMoved.insert(cr2Source)
                                    if let destCR2 { movedItems.append(MovedItem(from: cr2Source, to: destCR2)) }
                                }
                            }
                        } catch {
                            print("Error \(isCopy ? "copying" : "moving") JPEG pair \(fileName): \(error)")
                        }
                    } else {
                        let sourceAccessed = sourceURL.startAccessingSecurityScopedResource()

                        let originalName = sourceURL.deletingPathExtension().lastPathComponent
                        var finalURL = destinationDir.appendingPathComponent(fileName)

                        var counter = 1
                        while fm.fileExists(atPath: finalURL.path) {
                            let newName = ext.isEmpty ? "\(originalName)_\(counter)" : "\(originalName)_\(counter).\(ext)"
                            finalURL = destinationDir.appendingPathComponent(newName)
                            counter += 1
                        }

                        do {
                            if isCopy {
                                try fm.copyItem(at: sourceURL, to: finalURL)
                                copiedDestinations.append(finalURL)
                            } else {
                                try fm.moveItem(at: sourceURL, to: finalURL)
                                successfullyMoved.insert(sourceURL)
                                movedItems.append(MovedItem(from: sourceURL, to: finalURL))
                            }
                        } catch {
                            print("Error \(isCopy ? "copying" : "moving") file \(fileName): \(error)")
                        }

                        if sourceAccessed {
                            sourceURL.stopAccessingSecurityScopedResource()
                        }
                    }

                    processedCount += 1
                    DispatchQueue.main.async { [weak self] in
                        self?.fileOperation.processedCount = processedCount
                        self?.fileOperation.progress = Double(processedCount) / Double(urls.count)
                        self?.fileOperation.currentFile = fileName
                    }
                }

                if isCopy {
                    // En copia el panel de origen no cambia: solo se registra el undo
                    // (que borra las copias creadas en el destino).
                    let destinations = copiedDestinations
                    DispatchQueue.main.async { [weak self] in
                        if !destinations.isEmpty {
                            self?.recordOperation(.copy(destinations: destinations))
                        }
                        self?.fileOperation.reset()
                        onCopied?(destinations)
                        completion?()
                    }
                } else if !successfullyMoved.isEmpty {
                    let items = movedItems
                    DispatchQueue.main.async { [weak self] in
                        self?.recordOperation(.move(items: items))
                    }

                    DispatchQueue.main.async { [weak self] in
                        guard let self = self else {
                            completion?()
                            return
                        }
                        self.resetClickTracking()
                        self.removeFromList(successfullyMoved, preferPrevious: true)
                        self.updateMetadata(for: self.activeItemURL)
                        self.fileOperation.reset()
                        completion?()
                    }
                } else {
                    DispatchQueue.main.async { [weak self] in
                        self?.fileOperation.reset()
                        completion?()
                    }
                }
            }
        }
    }
    
    // MARK: - Mover desde el visor

    /// Mueve la foto que se está viendo y muestra la siguiente (la anterior si era la última).
    func moveViewedPhoto(_ url: URL, to destination: URL, completion: @escaping (String) -> Void) {
        guard !isViewerMoving else { return }
        isViewerMoving = true
        let media = mediaItems.map(\.url)

        DispatchQueue.global(qos: .userInitiated).async {
            let accessed = destination.startAccessingSecurityScopedResource()
            defer { if accessed { destination.stopAccessingSecurityScopedResource() } }
            let result = Result { try PhotoGroup.move(PhotoGroup.files(of: url), to: destination) }

            DispatchQueue.main.async {
                self.isViewerMoving = false
                guard case .success(let items) = result else {
                    completion("❌ No se pudo mover \(url.lastPathComponent)")
                    return
                }
                let gone = Set(items.map { $0.from.standardizedFileURL.path })
                func stays(_ item: URL) -> Bool { !gone.contains(item.standardizedFileURL.path) }
                let index = media.firstIndex { $0.standardizedFileURL.path == url.standardizedFileURL.path } ?? 0
                let next = media.dropFirst(index).first(where: stays) ?? media.prefix(index).last(where: stays)

                self.recordOperation(.move(items: items))
                if let action = self.undoHistory.last { self.viewerMoves[action.timestamp] = url }
                self.allFolderContents.removeAll { !stays($0.url) }
                self.updateFilteredFolderContents()
                self.activeItemURL = next
                self.selectedItemURLs = next.map { [$0] } ?? []
                // Si el visor ya se cerró mientras se movía, no se vuelve a abrir.
                if self.fullScreenImageURL != nil { self.fullScreenImageURL = next }
                completion("✅ Movido a \(destination.lastPathComponent) · ⌘Z deshace")
            }
        }
    }

    /// ⌘Z en el visor: solo deshace movimientos hechos desde él, y vuelve a mostrar la foto.
    func undoViewerMove(completion: @escaping (String) -> Void) {
        guard !isViewerMoving else { return }
        guard let action = undoHistory.last, let shown = viewerMoves[action.timestamp],
              case .move(let items, _) = action.operation else {
            completion("⚠️ No hay ningún movimiento del visor que deshacer")
            return
        }
        isViewerMoving = true
        undoHistory.removeLast()
        canUndo = !undoHistory.isEmpty
        viewerMoves[action.timestamp] = nil

        DispatchQueue.global(qos: .userInitiated).async {
            var failures = 0
            for item in items {
                do { try FileManager.default.moveItem(at: item.to, to: item.from) }
                catch { failures += 1 }
            }
            DispatchQueue.main.async {
                self.isViewerMoving = false
                if self.fullScreenImageURL != nil, FileManager.default.fileExists(atPath: shown.path) {
                    self.fullScreenImageURL = shown
                }
                self.refresh(selecting: [shown])
                completion(failures == 0
                    ? "✅ \(shown.lastPathComponent) regresó"
                    : "⚠️ No se pudieron regresar \(failures) de \(items.count) archivos")
            }
        }
    }

    func saveBookmark(for url: URL) {
        do {
            let bookmarkData = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(bookmarkData, forKey: "lastFolderBookmark")
        } catch {
            print("Failed to save bookmark: \(error)")
        }
    }
    
    func restoreBookmark() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: "lastFolderBookmark") else { return nil }
        var isStale = false
        do {
            let url = try URL(resolvingBookmarkData: data, options: [.withSecurityScope, .withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &isStale)
            
            guard FileManager.default.fileExists(atPath: url.path) else {
                UserDefaults.standard.removeObject(forKey: "lastFolderBookmark")
                return nil
            }
            
            if isStale {
                saveBookmark(for: url)
            }
            return url
        } catch {
            print("Failed to restore secure last folder bookmark: \(error)")
            UserDefaults.standard.removeObject(forKey: "lastFolderBookmark")
            return nil
        }
    }
    
    func updateMetadata(for url: URL?) {
        metadataTask?.cancel()

        guard let url = url else {
            self.metadataString = ""
            return
        }

        let name = url.lastPathComponent
        self.metadataString = "\(name)  |  Loading..."

        metadataTask = Task.detached(priority: .userInitiated) {
            let isAccessed = url.startAccessingSecurityScopedResource()
            defer { if isAccessed { url.stopAccessingSecurityScopedResource() } }
            
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                await MainActor.run {
                    guard self.activeItemURL == url || (self.activeItemURL == nil && self.currentFolderURL == url) else { return }
                    self.metadataString = "Folder: \(name)"
                }
                return
            }
            
            var sizeStr = "Unknown Size"
            if let attr = try? FileManager.default.attributesOfItem(atPath: url.path), let size = attr[.size] as? Int64 {
                let formatter = ByteCountFormatter()
                formatter.allowedUnits = [.useMB, .useKB, .useBytes]
                formatter.countStyle = .file
                sizeStr = formatter.string(fromByteCount: size)
            }
            
            var dimensionsStr = ""
            if let imageSource = CGImageSourceCreateWithURL(url as CFURL, nil),
               let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any] {
                let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
                let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
                if width > 0 && height > 0 {
                    dimensionsStr = " - \(width) x \(height)"
                }
            }
            
            let finalMetadata = "\(name)  |  \(sizeStr)\(dimensionsStr)"
            
            await MainActor.run {
                guard self.activeItemURL == url || (self.activeItemURL == nil && self.currentFolderURL == url) else { return }
                self.metadataString = finalMetadata
            }
        }
    }
    
    func createNewFolderWithSelection() {
        guard let currentDir = self.currentFolderURL, !self.selectedItemURLs.isEmpty else { return }
        
        let fm = FileManager.default
        var newFolderName = "new folder"
        var finalURL = currentDir.appendingPathComponent(newFolderName)
        var counter = 1
        
        while fm.fileExists(atPath: finalURL.path) {
            newFolderName = "new folder \(counter)"
            finalURL = currentDir.appendingPathComponent(newFolderName)
            counter += 1
        }
        
        do {
            try fm.createDirectory(at: finalURL, withIntermediateDirectories: true, attributes: nil)
            
            let itemsToMove = Array(self.selectedItemURLs)
            for itemURL in itemsToMove {
                let destURL = finalURL.appendingPathComponent(itemURL.lastPathComponent)
                try fm.moveItem(at: itemURL, to: destURL)
            }
            
            refresh(selecting: [finalURL])

            // Delay (no solo async) para dejar que el tracking loop del menú contextual
            // termine de cerrarse antes de mostrar el NSAlert modal; si no, el accessory
            // textField del alert no queda enfocado (a diferencia del rename por F2,
            // que no viene de un menú).
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                self.promptSingleRename(for: finalURL)
            }

        } catch {
            print("Error creating folder with selection: \(error)")
            NSSound.beep()
        }
    }

    func createNewFolder() {
        guard let currentDir = self.currentFolderURL else { return }
        
        let alert = NSAlert()
        alert.messageText = "Create New Folder"
        alert.informativeText = "Enter a name for the new folder:"
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        
        let textField = NSTextField(frame: NSRect(x: 0, y: 0, width: 200, height: 24))
        textField.stringValue = "New Folder"
        alert.accessoryView = textField
        
        alert.layout()
        alert.window.initialFirstResponder = textField
        
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            let folderName = textField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !folderName.isEmpty else { return }
            
            createFolder(named: folderName, in: currentDir)
        }
    }

    func createFolder(named name: String, in folder: URL) {
        let newURL = folder.appendingPathComponent(name)
        guard !FileManager.default.fileExists(atPath: newURL.path) else {
            NSSound.beep()
            showNotification("⚠️ Ya existe “\(name)”")
            return
        }
        do {
            try FileManager.default.createDirectory(at: newURL, withIntermediateDirectories: true, attributes: nil)
            recordOperation(.createFolder(folderURL: newURL))
            refresh(selecting: [newURL])
        } catch {
            print("Error creating folder: \(error)")
            NSSound.beep()
        }
    }
    
    func openWithKrita(_ url: URL) {
        openItems(
            url,
            withBundleIdentifier: "org.kde.krita",
            fallbackURL: URL(fileURLWithPath: "/Applications/Krita.app"),
            appName: "Krita"
        )
    }

    func openWithPhotoshop(_ url: URL) {
        openItems(
            url,
            withBundleIdentifier: "com.adobe.Photoshop",
            fallbackURL: URL(fileURLWithPath: "/Applications/Adobe Photoshop 2026/Adobe Photoshop 2026.app"),
            appName: "Photoshop"
        )
    }

    func openWithCompositor(_ url: URL) {
        openItems(
            url,
            withBundleIdentifier: "com.d13.compositor.dev",
            fallbackURL: URL(fileURLWithPath: "/Applications/Compositor d13.app"),
            appName: "Compositor",
            // Las compilaciones de Xcode comparten identificador: se abre la copia instalada.
            prefersFallback: true
        )
    }

    func findInFinder(_ url: URL) {
        var targets = self.selectedItemURLs
        if !targets.contains(url) {
            targets.insert(url)
        }

        let accessed = targets.map { ($0, $0.startAccessingSecurityScopedResource()) }
        defer {
            for (target, isAccessed) in accessed where isAccessed {
                target.stopAccessingSecurityScopedResource()
            }
        }

        NSWorkspace.shared.activateFileViewerSelecting(Array(targets))
    }

    private func openItems(_ url: URL, withBundleIdentifier bundleID: String, fallbackURL: URL, appName: String, prefersFallback: Bool = false) {
        var targets = self.selectedItemURLs
        if !targets.contains(url) {
            targets.insert(url)
        }

        for target in targets {
            _ = target.startAccessingSecurityScopedResource()
        }

        let usesInstalled = prefersFallback && FileManager.default.fileExists(atPath: fallbackURL.path)
        let appURL = usesInstalled ? fallbackURL
            : NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) ?? fallbackURL
        let config = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open(Array(targets), withApplicationAt: appURL, configuration: config) { _, error in
            for target in targets {
                target.stopAccessingSecurityScopedResource()
            }
            if let error = error {
                print("Error opening with \(appName): \(error)")
            }
        }
    }
    
    func openWithLightroom(_ url: URL) {
        guard let favoritesURL = AppSettings.shared.favoritesURL else {
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = "Favorites Folder Not Set"
                alert.informativeText = "Please configure a Favorites folder in Settings to use Open with Lightroom."
                alert.alertStyle = .warning
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
            return
        }
        
        let fileManager = FileManager.default
        
        let isAccessed = url.startAccessingSecurityScopedResource()
        defer { if isAccessed { url.stopAccessingSecurityScopedResource() } }
        
        guard let rawURL = findCompanionCR2(for: url) else {
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = "RAW File Not Found"
                alert.informativeText = "Could not find a corresponding RAW (.cr2 / .raf) file for \(url.lastPathComponent)."
                alert.alertStyle = .warning
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
            return
        }
        
        let isFavoritesAccessed = favoritesURL.startAccessingSecurityScopedResource()
        defer { if isFavoritesAccessed { favoritesURL.stopAccessingSecurityScopedResource() } }
        
        let tempDirURL = favoritesURL.appendingPathComponent("LightroomTemp")
        do {
            if !fileManager.fileExists(atPath: tempDirURL.path) {
                try fileManager.createDirectory(at: tempDirURL, withIntermediateDirectories: true, attributes: nil)
            } else {
                let contents = try fileManager.contentsOfDirectory(at: tempDirURL, includingPropertiesForKeys: nil)
                for fileURL in contents {
                    try fileManager.removeItem(at: fileURL)
                }
            }
            
            let uniqueString = UUID().uuidString.prefix(6)
            let baseName = rawURL.deletingPathExtension().lastPathComponent
            let rawExt = rawURL.pathExtension
            let uniqueBaseName = "\(baseName)_\(uniqueString)"

            let destRawURL = tempDirURL.appendingPathComponent("\(uniqueBaseName).\(rawExt)")
            try fileManager.copyItem(at: rawURL, to: destRawURL)

            let now = Date()
            try fileManager.setAttributes([.creationDate: now, .modificationDate: now], ofItemAtPath: destRawURL.path)

            if url.standardizedFileURL != rawURL.standardizedFileURL && fileManager.fileExists(atPath: url.path) {
                let jpegExt = url.pathExtension
                let destJpegName = jpegExt.isEmpty ? uniqueBaseName : "\(uniqueBaseName).\(jpegExt)"
                let destJpegURL = tempDirURL.appendingPathComponent(destJpegName)
                try fileManager.copyItem(at: url, to: destJpegURL)
                try fileManager.setAttributes([.creationDate: now, .modificationDate: now], ofItemAtPath: destJpegURL.path)
            }
            
            let lightroomURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.adobe.LightroomClassicCC7") 
                           ?? URL(fileURLWithPath: "/Applications/Adobe Lightroom Classic/Adobe Lightroom Classic.app")
            
            let config = NSWorkspace.OpenConfiguration()
            NSWorkspace.shared.open([destRawURL], withApplicationAt: lightroomURL, configuration: config) { _, error in
                if let error = error {
                    print("Error opening with Lightroom: \(error)")
                }
            }
        } catch {
            DispatchQueue.main.async {
                let alert = NSAlert()
                alert.messageText = "Error"
                alert.informativeText = "An error occurred while preparing the file for Lightroom: \(error.localizedDescription)"
                alert.alertStyle = .critical
                alert.addButton(withTitle: "OK")
                alert.runModal()
            }
        }
    }
    func renameSelected() {
        if selectedItemURLs.count > 1 {
            promptBulkRename()
        } else if let active = activeItemURL {
            promptSingleRename(for: active)
        }
    }
    
    /// Ancho y de una sola línea: los nombres largos se desplazan en vez de partirse.
    private static func makeRenameField() -> NSTextField {
        let textField = NSTextField(frame: NSRect(x: 0, y: 0, width: 520, height: 24))
        textField.usesSingleLineMode = true
        textField.cell?.wraps = false
        textField.cell?.isScrollable = true
        return textField
    }

    func promptSingleRename(for url: URL) {
        let baseName = url.deletingPathExtension().lastPathComponent
        let alert = NSAlert()
        alert.messageText = "Rename File"
        alert.addButton(withTitle: "Rename")
        alert.addButton(withTitle: "Cancel")

        let textField = Self.makeRenameField()
        textField.stringValue = baseName
        alert.accessoryView = textField

        alert.layout()
        alert.window.initialFirstResponder = textField
        // Timer en modo .common: los bloques de DispatchQueue.main NO se ejecutan durante
        // el run loop modal de NSAlert, pero los Timers en .common sí. Cuando el alert se
        // abre desde un menú contextual, el foco inicial se pierde — este timer lo
        // recupera ya con el modal corriendo, y se invalida en cuanto lo logra.
        let focusTimer = Timer(timeInterval: 0.05, repeats: true) { [weak alert, weak textField] timer in
            guard let alert, let textField, alert.window.isVisible else { return }
            if alert.window.firstResponder === textField.currentEditor() {
                timer.invalidate()
                return
            }
            alert.window.makeFirstResponder(textField)
            textField.selectText(nil)
        }
        RunLoop.main.add(focusTimer, forMode: .common)
        defer { focusTimer.invalidate() }

        if alert.runModal() == .alertFirstButtonReturn {
            let newName = textField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !newName.isEmpty && newName != baseName {
                executeSingleRename(originalURL: url, newBaseName: newName)
            }
        }
    }

    func promptBulkRename() {
        let alert = NSAlert()
        alert.messageText = self.selectedItemURLs.count > 1 ? "Batch Rename \(self.selectedItemURLs.count) Files" : "Batch Rename All Files"
        alert.informativeText = "Enter base name for files:"
        alert.addButton(withTitle: self.selectedItemURLs.count > 1 ? "Rename" : "Rename All")
        alert.addButton(withTitle: "Cancel")
        
        let textField = Self.makeRenameField()
        alert.accessoryView = textField
        
        alert.layout()
        alert.window.initialFirstResponder = textField
        
        if alert.runModal() == .alertFirstButtonReturn {
            let newName = textField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !newName.isEmpty {
                executeBulkRename(baseName: newName)
            }
        }
    }

    func executeSingleRename(originalURL: URL, newBaseName: String) {
        let directory = originalURL.deletingLastPathComponent()
        let ext = originalURL.pathExtension
        let newURL = ext.isEmpty ? directory.appendingPathComponent(newBaseName) : directory.appendingPathComponent("\(newBaseName).\(ext)")

        Task { await processRenames(moves: [(originalURL, newURL)]) }
    }

    func executeBulkRename(baseName: String) {
        guard let dir = self.currentFolderURL else { return }

        let filesToRename: [FileItem]
        if self.selectedItemURLs.count > 1 {
            filesToRename = self.folderContents.filter { self.selectedItemURLs.contains($0.url) && !$0.isDirectory }
        } else {
            // Sin selección múltiple solo imágenes y videos, no los demás archivos que ahora se ven
            filesToRename = self.folderContents.filter { $0.isMedia && !$0.isDirectory }
        }

        var moves: [(URL, URL)] = []
        for (index, file) in filesToRename.enumerated() {
            let originalURL = file.url
            let ext = originalURL.pathExtension
            let sequenceStr = String(format: "%05d", index + 1)
            let newFileName = ext.isEmpty ? "\(baseName)_\(sequenceStr)" : "\(baseName)_\(sequenceStr).\(ext)"
            let newURL = dir.appendingPathComponent(newFileName)
            moves.append((originalURL, newURL))
        }

        let logStr = moves.map { "\($0.0.lastPathComponent) -> \($0.1.lastPathComponent)" }.joined(separator: "\n")
        try? logStr.write(toFile: "/tmp/rename_log.txt", atomically: true, encoding: .utf8)
        Task { await processRenames(moves: moves) }
    }

    @MainActor
    func processRenames(moves: [(URL, URL)]) async {
        let parentFolder = self.currentFolderURL
        let selectedBefore = self.selectedItemURLs

        let operationID = UUID()
        fileOperation.cancellationToken = operationID
        fileOperation.isActive = true
        fileOperation.totalCount = moves.count * 2

        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { continuation.resume(); return }

                let parentAccessed = parentFolder?.startAccessingSecurityScopedResource() ?? false
                defer { if parentAccessed { parentFolder?.stopAccessingSecurityScopedResource() } }

                do {
                    var processedCount = 0
                    var tempMoves: [(source: URL, temp: URL, destination: URL)] = []
                    var renamed: [MovedItem] = []
                    var failedCount = 0

                    // Phase 1: Rename to temporary names to avoid intra-batch collisions
                    for (source, destination) in moves {
                        if self.fileOperation.cancellationToken != operationID { break }

                        if source == destination {
                            DispatchQueue.main.async { [weak self] in
                                self?.fileOperation.processedCount += 1
                                self?.fileOperation.progress = Double(self?.fileOperation.processedCount ?? 0) / Double(moves.count * 2)
                            }
                            continue
                        }

                        let itemAccessed = source.startAccessingSecurityScopedResource()
                        let tempName = UUID().uuidString + "_" + source.lastPathComponent
                        let tempURL = source.deletingLastPathComponent().appendingPathComponent(tempName)

                        do {
                            try FileManager.default.moveItem(at: source, to: tempURL)
                            tempMoves.append((source, tempURL, destination))
                        } catch {
                            failedCount += 1
                            print("Error creating temp file for \(source.lastPathComponent): \(error)")
                        }

                        if itemAccessed {
                            source.stopAccessingSecurityScopedResource()
                        }

                        processedCount += 1
                        DispatchQueue.main.async { [weak self] in
                            self?.fileOperation.processedCount = processedCount
                            self?.fileOperation.progress = Double(processedCount) / Double(moves.count * 2)
                            self?.fileOperation.currentFile = source.lastPathComponent
                        }
                    }

                    // Phase 2: Rename to final names. No se cancela a medias: dejaría nombres temporales.
                    for (source, tempURL, destination) in tempMoves {
                        do {
                            // moveItem falla si el destino ya existe; nunca sobrescribe.
                            try FileManager.default.moveItem(at: tempURL, to: destination)
                            renamed.append(MovedItem(from: source, to: destination))
                        } catch {
                            failedCount += 1
                            print("Error renaming temp file to \(destination.lastPathComponent): \(error)")
                            do {
                                try FileManager.default.moveItem(at: tempURL, to: source)
                            } catch {
                                print("Could not restore original name of \(source.lastPathComponent): \(error)")
                            }
                        }

                        processedCount += 1
                        DispatchQueue.main.async { [weak self] in
                            self?.fileOperation.processedCount = processedCount
                            self?.fileOperation.progress = Double(processedCount) / Double(moves.count * 2)
                            self?.fileOperation.currentFile = destination.lastPathComponent
                        }
                    }

                    let completed = renamed
                    let failures = failedCount
                    DispatchQueue.main.async { [weak self] in
                        // Solo lo que realmente se renombró se puede deshacer
                        if !completed.isEmpty { self?.recordOperation(.rename(items: completed)) }
                        if failures > 0 {
                            self?.showNotification("⚠️ No se pudo renombrar: \(failures) (¿el nombre ya existe?)")
                        }
                        // Lo renombrado sigue seleccionado, con su nombre nuevo
                        let toSelect = completed.filter { moves.count == 1 || selectedBefore.contains($0.from) }
                        self?.refresh(selecting: toSelect.map(\.to))
                        self?.fileOperation.reset()
                        continuation.resume()
                    }
                }
            }
        }
    }
    
    func handleUpArrow(shift: Bool = false) {
        navigateGridRow(direction: -1, shift: shift)
    }
    
    func handleDownArrow(shift: Bool = false) {
        navigateGridRow(direction: 1, shift: shift)
    }
    
    func navigateToFirst() {
        if self.fullScreenImageURL != nil {
            if let first = mediaItems.first {
                self.fullScreenImageURL = first.url
                self.activeItemURL = first.url
                self.selectedItemURLs = [first.url]
            }
        } else {
            guard !self.folderContents.isEmpty else { return }
            if let first = self.folderContents.first {
                self.activeItemURL = first.url
                self.selectedItemURLs = [first.url]
            }
        }
    }
    
    func navigateToLast() {
        if self.fullScreenImageURL != nil {
            if let last = mediaItems.last {
                self.fullScreenImageURL = last.url
                self.activeItemURL = last.url
                self.selectedItemURLs = [last.url]
            }
        } else {
            guard !self.folderContents.isEmpty else { return }
            if let last = self.folderContents.last {
                self.activeItemURL = last.url
                self.selectedItemURLs = [last.url]
            }
        }
    }
    
    func handleLeftArrow(shift: Bool = false) {
        navigateGrid(direction: -1, shift: shift)
    }
    
    func handleRightArrow(shift: Bool = false) {
        navigateGrid(direction: 1, shift: shift)
    }
    
    func navigateGridRow(direction: Int, shift: Bool) {
        guard !self.folderContents.isEmpty else { return }
        guard let currentSelected = self.activeItemURL, let currentIndex = self.folderContents.firstIndex(where: { $0.url == currentSelected }) else {
            if let url = self.folderContents.first?.url {
                self.activeItemURL = url
                self.selectedItemURLs = [url]
                updateSelectionAnchor(url)
            }
            return
        }
        let newIndex = currentIndex + (direction * currentColumnCount)
        var targetURL: URL? = nil
        if newIndex >= 0 && newIndex < self.folderContents.count {
            targetURL = self.folderContents[newIndex].url
        } else if newIndex < 0 {
            targetURL = self.folderContents.first?.url
        } else if newIndex >= self.folderContents.count {
            targetURL = self.folderContents.last?.url
        }

        if let newURL = targetURL {
            self.activeItemURL = newURL
            if shift {
                extendSelection(to: newURL, from: currentSelected)
            } else {
                // No shift: single selection + reset anchor
                self.selectedItemURLs = [newURL]
                updateSelectionAnchor(newURL)
            }
        }
    }
    
    func navigateGrid(direction: Int, shift: Bool) {
        guard !self.folderContents.isEmpty else { return }
        guard let currentSelected = self.activeItemURL, let currentIndex = self.folderContents.firstIndex(where: { $0.url == currentSelected }) else {
            if let url = self.folderContents.first?.url {
                self.activeItemURL = url
                self.selectedItemURLs = [url]
                updateSelectionAnchor(url)
            }
            return
        }
        let newIndex = currentIndex + direction
        if newIndex >= 0 && newIndex < self.folderContents.count {
            let newURL = self.folderContents[newIndex].url
            self.activeItemURL = newURL
            if shift {
                extendSelection(to: newURL, from: currentSelected)
            } else {
                // No shift: single selection + reset anchor
                self.selectedItemURLs = [newURL]
                updateSelectionAnchor(newURL)
            }
        }
    }
    
    func navigateFullScreen(direction: Int) {
        guard let currentURL = self.fullScreenImageURL else { return }
        let images = mediaItems
        guard let currentIndex = images.firstIndex(where: { 
            $0.url == currentURL || $0.url.standardized == currentURL.standardized || $0.url.path == currentURL.path 
        }) else { return }
        
        let newIndex = currentIndex + direction
        if newIndex >= 0 && newIndex < images.count {
            let newURL = images[newIndex].url
            self.fullScreenImageURL = newURL
            self.activeItemURL = newURL
            self.selectedItemURLs = [newURL]
        }
    }
    
    func handleEnter() {
        guard self.fullScreenImageURL == nil else { return }
        guard let selected = self.activeItemURL else { return }
        
        if let item = self.folderContents.first(where: { $0.url == selected }) {
            if item.isDirectory {
                loadFolder(url: item.url, sidebarManager: nil)
            } else if item.isMedia {
                self.fullScreenImageURL = item.url
            }
        }
    }
    
    func navigateUp() {
        guard let current = self.currentFolderURL else { return }
        let parentURL = current.deletingLastPathComponent()

        if current.path == parentURL.path { return }

        if FileManager.default.isReadableFile(atPath: parentURL.path) {
            loadFolder(url: parentURL, sidebarManager: nil)
        } else {
            let panel = NSOpenPanel()
            panel.message = "Please grant access to the parent folder to navigate up."
            panel.prompt = "Grant Access"
            panel.canChooseFiles = false
            panel.canChooseDirectories = true
            panel.allowsMultipleSelection = false
            panel.directoryURL = parentURL

            if panel.runModal() == .OK, let selectedURL = panel.url {
                self.loadFolder(url: selectedURL, sidebarManager: nil)
            }
        }
    }

    func goBack() {
        guard navigationIndex > 0 else { return }
        navigationIndex -= 1
        let previousURL = navigationHistory[navigationIndex]
        loadFolder(url: previousURL, sidebarManager: nil, pushToHistory: false)
    }

    func goForward() {
        guard navigationIndex >= 0 && navigationIndex < navigationHistory.count - 1 else { return }
        navigationIndex += 1
        let nextURL = navigationHistory[navigationIndex]
        loadFolder(url: nextURL, sidebarManager: nil, pushToHistory: false)
    }

    private func withTimeout<T>(_ seconds: Double, operation: @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T?.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                return nil
            }

            while let result = try await group.next() {
                if let value = result {
                    group.cancelAll()
                    return value
                }
            }
            throw NSError(domain: "TimeoutError", code: -1, userInfo: [NSLocalizedDescriptionKey: "Folder load timed out"])
        }
    }

    nonisolated func sortItems(_ items: [FileItem], order: SortOrder) -> [FileItem] {
        return items.sorted {
            if $0.isDirectory && !$1.isDirectory { return true }
            if !$0.isDirectory && $1.isDirectory { return false }
            
            // Los empates se resuelven por nombre para que el orden no cambie entre recargas.
            switch order {
            case .date where $0.creationDate != $1.creationDate:
                return $0.creationDate > $1.creationDate
            case .size where $0.fileSize != $1.fileSize:
                return $0.fileSize > $1.fileSize
            default:
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
    }

    func sortItems(_ items: [FileItem]) -> [FileItem] {
        sortItems(items, order: currentSortOrder)
    }
    
    func loadFolder(url: URL, sidebarManager: SidebarManager?, pushToHistory: Bool = true, isReload: Bool = false) {
        // Una recarga no debe romper un doble clic a medias
        if !isReload { resetClickTracking() }
        loadTask?.cancel()
        preloadTask?.cancel()

        // Quick SMB connectivity check - fallback to home if unavailable
        if isSMBPath(url) {
            loadTask = Task.detached(priority: .userInitiated) { [weak self] in
                guard let self else { return }
                let isConnected = await self.checkSMBConnectivity(url)

                if Task.isCancelled { return }

                if !isConnected {
                    if isReload {
                        await MainActor.run { self.showNotification("⚠️ Network folder unavailable") }
                        return
                    }
                    await MainActor.run {
                        self.showNotification("⚠️ Network folder unavailable - loading home")
                    }
                    // Recursively load home instead
                    let homeURL = FileManager.default.homeDirectoryForCurrentUser
                    await MainActor.run {
                        self.loadFolder(url: homeURL, sidebarManager: sidebarManager, pushToHistory: pushToHistory, isReload: isReload)
                    }
                    return
                }

                // If connected, proceed with normal loading
                await MainActor.run {
                    self.performLoadFolder(url: url, sidebarManager: sidebarManager, pushToHistory: pushToHistory, isReload: isReload)
                }
            }
            return
        }

        performLoadFolder(url: url, sidebarManager: sidebarManager, pushToHistory: pushToHistory, isReload: isReload)
    }

    func reloadCurrentFolder(sidebarManager: SidebarManager? = nil) {
        guard let url = currentFolderURL else { return }
        loadFolder(url: url, sidebarManager: sidebarManager, pushToHistory: false, isReload: true)
    }

    /// Vuelve a leer la carpeta actual conservando filtro, historial y scroll.
    /// Si se indican archivos, quedan seleccionados al terminar.
    func refresh(selecting urls: [URL] = []) {
        pendingSelection = urls
        reloadCurrentFolder()
    }

    /// Abre el destino de "Ir a la ruta", selecciona el archivo y avisa si faltó una parte.
    func go(to destination: PathDestination) {
        let folder = destination.folder
        // Un archivo que el filtro del ojo ocultaría no se podría seleccionar.
        if let file = destination.file, !showAllFiles,
           !FileItem.imageExtensions.contains(file.pathExtension.lowercased()),
           !FileItem.isPlayableURL(file) {
            showAllFiles = true
        }

        if currentFolderURL?.standardizedFileURL.path == folder.standardizedFileURL.path {
            filterText = ""
            console.clear()
            refresh(selecting: destination.file.map { [$0] } ?? [])
        } else {
            if let file = destination.file { folderHistory[folder] = file }
            loadFolder(url: folder, sidebarManager: nil)
        }

        if let missing = destination.missing {
            showNotification("⚠️ No existe “\(missing)”. Abierto hasta \(folder.path)")
        }
    }

    // MARK: - Actualización automática

    /// Activa la vigilancia solo mientras el panel está en pantalla.
    func setWatching(_ watching: Bool) {
        guard isWatching != watching else { return }
        isWatching = watching
        updateWatcher()
        if watching {
            if hasLoadedFolder { scheduleAutoRefresh() }
        } else {
            autoRefreshTask?.cancel()
            autoRefreshTask = nil
        }
    }

    /// FSEvents no ve lo que cambian otros equipos en un disco de red.
    func refreshIfRemote() {
        guard isWatching, hasLoadedFolder, let url = currentFolderURL, isSMBPath(url) else { return }
        scheduleAutoRefresh()
    }

    private func updateWatcher() {
        watcher = nil
        guard isWatching, let url = currentFolderURL else { return }
        watcher = FolderWatcher(url: url) { [weak self] in
            MainActor.assumeIsolated { self?.scheduleAutoRefresh() }
        }
    }

    /// Agrupa ráfagas de cambios y nunca cancela una carga en curso: con escrituras continuas
    /// (render, copia grande) la carpeta jamás terminaría de cargar.
    private func scheduleAutoRefresh() {
        needsAutoRefresh = true
        guard autoRefreshTask == nil else { return }
        autoRefreshTask = Task { [weak self] in
            while let self, self.needsAutoRefresh {
                try? await Task.sleep(nanoseconds: 400_000_000)
                // Durante una operación propia hay nombres temporales a medias
                while self.fileOperation.isActive && !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                }
                await self.loadTask?.value
                if Task.isCancelled { return }
                self.needsAutoRefresh = false
                if let url = self.currentFolderURL {
                    if self.isSMBPath(url) {
                        guard await self.checkSMBConnectivity(url) else { continue }
                        if Task.isCancelled { return }
                    }
                    if self.currentFolderURL == url && self.hasLoadedFolder {
                        self.performLoadFolder(url: url, sidebarManager: nil, pushToHistory: false, isReload: true, isQuiet: true)
                        await self.loadTask?.value
                    }
                }
                if Task.isCancelled { return }
            }
            self?.autoRefreshTask = nil
        }
    }

    /// Publica el resultado de listar una carpeta, conservando la selección siempre que sea posible.
    private func applyLoadedItems(_ items: [FileItem], otherCount: Int) {
        let isFirstLoad = !hasLoadedFolder
        let requested = Set(pendingSelection.map { $0.standardizedFileURL.path })
        hasLoadedFolder = true
        pendingSelection = []
        if otherFileCount != otherCount { otherFileCount = otherCount }
        if !isFirstLoad && requested.isEmpty && items == allFolderContents { return }

        let oldContents = folderContents
        let oldActive = activeItemURL
        let oldSelection = selectedItemURLs

        allFolderContents = items
        updateFilteredFolderContents()

        func path(_ url: URL) -> String { url.standardizedFileURL.path }
        let visible = Dictionary(folderContents.map { (path($0.url), $0.url) }, uniquingKeysWith: { first, _ in first })

        let matches = requested.isEmpty ? [] : folderContents.map(\.url).filter { requested.contains(path($0)) }
        var newActive: URL?
        var newSelection: Set<URL>
        if let first = matches.first {
            newActive = first
            newSelection = Set(matches)
            selectionAnchorURL = nil
        } else {
            newSelection = Set(oldSelection.compactMap { visible[path($0)] })
            if let oldActive {
                newActive = visible[path(oldActive)]
                if newActive == nil {
                    // El elemento activo desapareció: pasa al vecino más cercano que siga ahí.
                    let index = oldContents.firstIndex(where: { path($0.url) == path(oldActive) }) ?? 0
                    let after = oldContents.dropFirst(index).lazy.compactMap { visible[path($0.url)] }.first
                    let before = oldContents.prefix(index).reversed().lazy.compactMap { visible[path($0.url)] }.first
                    newActive = after ?? before ?? folderContents.first?.url
                    if newSelection.isEmpty, let newActive { newSelection = [newActive] }
                } else if isFirstLoad && newSelection.isEmpty, let newActive {
                    newSelection = [newActive]
                }
            } else if isFirstLoad, let first = folderContents.first?.url {
                newActive = first
                newSelection = [first]
            }
        }
        if selectedItemURLs != newSelection { selectedItemURLs = newSelection }
        if activeItemURL != newActive { activeItemURL = newActive }
        keepsScrollPosition = !isFirstLoad && matches.isEmpty && newActive == oldActive

        if let fullScreen = fullScreenImageURL, visible[path(fullScreen)] == nil,
           !items.contains(where: { path($0.url) == path(fullScreen) }) {
            fullScreenImageURL = mediaItems.first(where: { $0.url == newActive })?.url
        }

        let oldItem = oldContents.first(where: { $0.url == newActive })
        let newItem = folderContents.first(where: { $0.url == newActive })
        if isFirstLoad || oldItem != newItem { updateMetadata(for: newActive) }
    }

    private func performLoadFolder(url: URL, sidebarManager: SidebarManager?, pushToHistory: Bool, isReload: Bool = false, isQuiet: Bool = false) {
        if !isReload {
            // Registrar la visita usando el manager pasado o la referencia guardada,
            // para que TODA navegación (doble-clic, Enter, subir a padre) cuente.
            (sidebarManager ?? self.sidebarManager)?.recordRecentVisit(url: url)
            if let current = self.currentFolderURL, let active = self.activeItemURL {
                folderHistory[current] = active
            }

            // Update navigation history for back/forward.
            // Skipped when called from goBack/goForward since they manage the index themselves.
            let isSameEntry = navigationHistory.indices.contains(navigationIndex) && navigationHistory[navigationIndex] == url
            if pushToHistory && !isSameEntry {
                navigationHistory = Array(navigationHistory.prefix(navigationIndex + 1))
                navigationHistory.append(url)
                navigationIndex = navigationHistory.count - 1
            }

            self.hasLoadedFolder = false
            self.typedPrefix = ""
            self.pendingSelection = []
            self.currentFolderURL = url
            self.filterText = ""
            self.console.clear()
            self.isFilterBarPresented = false
            self.allFolderContents = []
            self.folderContents = []
            self.otherFileCount = 0

            if let savedActive = folderHistory[url] {
                self.activeItemURL = savedActive
                self.selectedItemURLs = [savedActive]
            } else {
                self.activeItemURL = nil
                self.selectedItemURLs = []
            }
        }

        var isLocalFolder = true
        if let resourceValues = try? url.resourceValues(forKeys: [.volumeIsLocalKey]),
           let local = resourceValues.volumeIsLocal {
            isLocalFolder = local
        }
        thumbnailLoader.maxTasks = isLocalFolder ? 24 : 6

        let showAllFilesLocal = self.showAllFiles
        loadTask = Task.detached(priority: .userInitiated) { [weak self, isLocalFolder, showAllFilesLocal, isReload, isQuiet] in
            guard let self else { return }

            let keys: [URLResourceKey] = [.isDirectoryKey, .creationDateKey, .contentModificationDateKey, .fileSizeKey, .volumeIsLocalKey, .tagNamesKey]
            let timeoutSeconds = isLocalFolder ? 5.0 : 30.0

            let fileURLs: [URL]?
            do {
                fileURLs = try await self.withTimeout(timeoutSeconds) {
                    try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])
                }
            } catch {
                if Task.isCancelled { return }
                await MainActor.run {
                    guard self.currentFolderURL == url else { return }
                    if !isReload {
                        self.allFolderContents = []
                        self.folderContents = []
                    }
                    if !isQuiet { self.showNotification("⏱️ Folder load timed out") }
                }
                return
            }

            guard let fileURLs = fileURLs else {
                if Task.isCancelled { return }
                await MainActor.run {
                    guard self.currentFolderURL == url else { return }
                    if !isReload {
                        self.allFolderContents = []
                        self.folderContents = []
                    }
                }
                return
            }

            if Task.isCancelled { return }

            var batch: [FileItem] = []
            var allItems: [FileItem] = []
            let imageExtensions = FileItem.imageExtensions
            var otherCountLocal = 0

            for fileURL in fileURLs {
                if Task.isCancelled { return }

                var isDirectory = false
                var fileDate = Date.distantPast
                var modDate = Date.distantPast
                var fileSize: Int64 = 0
                var isLocal = true
                var tagColor: FinderColor? = nil

                if let resourceValues = try? fileURL.resourceValues(forKeys: Set(keys)) {
                    isDirectory = resourceValues.isDirectory ?? false
                    fileDate = resourceValues.creationDate ?? Date.distantPast
                    modDate = resourceValues.contentModificationDate ?? fileDate
                    fileSize = Int64(resourceValues.fileSize ?? 0)
                    isLocal = resourceValues.volumeIsLocal ?? true
                    tagColor = FinderColor.from(tags: resourceValues.tagNames)
                }

                let fileName = fileURL.lastPathComponent

                if !isDirectory {
                    let ext = fileURL.pathExtension.lowercased()
                    if imageExtensions.contains(ext) || FileItem.videoExtensions.contains(ext) || FileItem.audioExtensions.contains(ext) {
                        batch.append(FileItem(url: fileURL, name: fileName, isDirectory: false, creationDate: fileDate, modificationDate: modDate, fileSize: fileSize, isLocal: isLocal, tagColor: tagColor))
                    } else {
                        if showAllFilesLocal {
                            batch.append(FileItem(url: fileURL, name: fileName, isDirectory: false, creationDate: fileDate, modificationDate: modDate, fileSize: fileSize, isLocal: isLocal, tagColor: tagColor))
                        } else {
                            otherCountLocal += 1
                        }
                    }
                } else {
                    batch.append(FileItem(url: fileURL, name: fileName, isDirectory: true, creationDate: fileDate, modificationDate: modDate, fileSize: fileSize, isLocal: isLocal, tagColor: tagColor))
                }

                // Lotes crecientes (100 → 500 → 2000) para evitar publicaciones O(n²) en carpetas grandes.
                let batchThreshold = allItems.count < 100 ? 100 : (allItems.count < 600 ? 500 : 2000)
                if batch.count >= batchThreshold {
                    allItems.append(contentsOf: batch)
                    batch.removeAll(keepingCapacity: true)

                    if !isReload {
                        if Task.isCancelled { return }

                        let order = await MainActor.run { self.currentSortOrder }
                        let snapshot = self.sortItems(allItems, order: order)
                        let countSnapshot = otherCountLocal
                        await MainActor.run {
                            guard self.currentFolderURL == url else { return }
                            // El elemento recordado puede venir en un lote posterior: no lo pierdas.
                            let (active, selection) = (self.activeItemURL, self.selectedItemURLs)
                            self.allFolderContents = snapshot
                            self.updateFilteredFolderContents()
                            if active != nil {
                                self.activeItemURL = active
                                self.selectedItemURLs = selection
                            }
                            self.otherFileCount = countSnapshot
                            if self.activeItemURL == nil {
                                if let u = self.folderContents.first?.url { self.activeItemURL = u; self.selectedItemURLs = [u] }
                            }
                        }
                    }
                }
            }

            if Task.isCancelled { return }

            allItems.append(contentsOf: batch)
            if !allItems.isEmpty {
                let order = await MainActor.run { self.currentSortOrder }
                let sortedItems = self.sortItems(allItems, order: order)

                if Task.isCancelled { return }

                await MainActor.run {
                    guard !Task.isCancelled, self.currentFolderURL == url else { return }
                    self.applyLoadedItems(sortedItems, otherCount: otherCountLocal)
                }

                // En una actualización automática cada celda visible pide su propia miniatura.
                if isQuiet { return }

                // Pre-generación inteligente: Fase 1 (visibles) + Fase 2 (rest)
                let itemsToPreload = sortedItems.filter { !$0.isDirectory && $0.isMedia }
                let visibleCount = 40
                let (visibleItems, restItems) = (
                    Array(itemsToPreload.prefix(visibleCount)),
                    Array(itemsToPreload.dropFirst(visibleCount))
                )
                let loader = await MainActor.run { self.thumbnailLoader }

                await MainActor.run {
                    // Fase 1 y Fase 2 unificadas en self.preloadTask para cancelación inmediata
                    self.preloadTask = Task.detached(priority: .userInitiated) { [weak loader, isLocalFolder] in
                        guard let loader else { return }
                        for item in visibleItems {
                            guard !Task.isCancelled else { return }
                            await ThumbnailCache.load(item: item, using: loader)
                        }

                        // Fase 2 (precargar el resto) SOLO en folders locales en la misma tarea cancelable
                        if isLocalFolder && !restItems.isEmpty {
                            await withTaskGroup(of: Void.self) { group in
                                var iterator = restItems.makeIterator()
                                // Ancho fijo; el semáforo de ThumbnailLoader sigue limitando la concurrencia real.
                                for _ in 0..<12 {
                                    guard let item = iterator.next() else { break }
                                    group.addTask { await ThumbnailCache.load(item: item, using: loader) }
                                }
                                while await group.next() != nil {
                                    if Task.isCancelled { group.cancelAll(); return }
                                    if let item = iterator.next() {
                                        group.addTask { await ThumbnailCache.load(item: item, using: loader) }
                                    }
                                }
                            }
                        }
                    }
                }
            } else {
                await MainActor.run {
                    guard self.currentFolderURL == url else { return }
                    self.applyLoadedItems([], otherCount: otherCountLocal)
                }
            }
        }
    }

    /// Asigna o elimina el color de etiqueta de Finder para las URLs dadas y actualiza el estado en vivo.
    func setTagColor(_ color: FinderColor?, for urls: [URL], recordsUndo: Bool = true) {
        guard !urls.isEmpty else { return }
        var previous: [URL: FinderColor?] = [:]
        for targetURL in urls {
            let oldColor = FinderTagManager.tagColor(for: targetURL)
            do {
                try FinderTagManager.setTagColor(color, for: targetURL)
                previous.updateValue(oldColor, forKey: targetURL)
            } catch {
                print("Error setting tag color for \(targetURL.lastPathComponent): \(error.localizedDescription)")
            }
        }
        if recordsUndo && !previous.isEmpty { recordOperation(.tag(previous: previous)) }

        let targetSet = Set(previous.keys)
        self.allFolderContents = self.allFolderContents.map { item in
            if targetSet.contains(item.url) {
                var updated = item
                updated.tagColor = color
                return updated
            }
            return item
        }
        self.updateFilteredFolderContents()
    }

    func clearMemory() {
        // 1. Clear navigation & history
        navigationHistory.removeAll()
        navigationIndex = -1
        folderHistory.removeAll()

        // 2. Clear undo/redo history (aggressive memory cleanup)
        undoHistory.removeAll()
        canUndo = false

        // 3. Clear selections & temp states
        selectedItemURLs.removeAll()
        selectionAnchorURL = nil
        selectionBaseURLs.removeAll()

        // 4. Clear compare mode
        compareImageURLs = nil

        // 5. Clear metadata cache
        metadataString = ""

        // 6. Close any open dialogs/alerts
        isShowingProperties = false
        propertiesURL = nil
        isShowingSingleRenameAlert = false
        isShowingBulkRenameAlert = false
        notificationMessage = nil

        // 7. Reload current folder to refresh display
        if let current = self.currentFolderURL {
            self.loadFolder(url: current, sidebarManager: nil)
        }
    }

    // MARK: - SMB Connectivity Check

    private func isSMBPath(_ url: URL) -> Bool {
        var stat = statfs()
        if statfs(url.path, &stat) == 0 {
            let fsType = withUnsafePointer(to: &stat.f_fstypename) {
                $0.withMemoryRebound(to: CChar.self, capacity: 16) { String(cString: $0) }
            }
            if fsType == "smbfs" {
                return true
            }
        }
        if let resourceValues = try? url.resourceValues(forKeys: [.volumeIsLocalKey]),
           let isLocal = resourceValues.volumeIsLocal, !isLocal {
            return true
        }
        let pathString = url.path.lowercased()
        return pathString.hasPrefix("/volumes/") && (pathString.contains("smb") || pathString.contains("cifs"))
    }

    private func checkSMBConnectivity(_ url: URL) async -> Bool {
        guard isSMBPath(url) else { return true }

        let timeoutSeconds: TimeInterval = 2.0
        do {
            _ = try await withTimeout(timeoutSeconds) {
                try FileManager.default.attributesOfFileSystem(forPath: url.path)
            }
            return true
        } catch {
            return false
        }
    }

    // MARK: - Folder Partitioning (SMB Friendly)

    /// Reparte todas las fotos de la carpeta en grupos de 100 archivos por nombre, sin importar el filtro ni el orden.
    func partitionCurrentFolder() {
        guard let folderURL = currentFolderURL, !fileOperation.isActive else { return }
        let operationID = UUID()
        fileOperation.cancellationToken = operationID
        fileOperation.isActive = true
        fileOperation.processedCount = 0

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let accessed = folderURL.startAccessingSecurityScopedResource()
            defer { if accessed { folderURL.stopAccessingSecurityScopedResource() } }

            let result = try? FolderPartition.run(
                in: folderURL,
                imageExtensions: FileItem.imageExtensions,
                isCancelled: { self?.fileOperation.cancellationToken != operationID },
                progress: { done, total, name in
                    DispatchQueue.main.async {
                        self?.fileOperation.totalCount = total
                        self?.fileOperation.processedCount = done
                        self?.fileOperation.progress = Double(done) / Double(total)
                        self?.fileOperation.currentFile = name
                    }
                })

            DispatchQueue.main.async {
                guard let self else { return }
                self.fileOperation.reset()
                guard let result else {
                    self.showNotification("❌ No se pudo leer la carpeta")
                    return
                }
                if !result.folders.isEmpty {
                    self.recordOperation(.move(items: result.moved, createdFolders: result.folders))
                }
                if result.failures > 0 {
                    self.showNotification("⚠️ \(result.failures) fotos no se pudieron mover y siguen en su lugar")
                } else if result.folders.isEmpty {
                    self.showNotification("No hay fotos que repartir")
                } else {
                    self.showNotification("✅ \(result.photoCount) fotos en \(result.folders.count) carpetas")
                }
                self.refresh()
            }
        }
    }

    // MARK: - Undo/Redo Operations

    /// Registra una edición destructiva (recorte) para poder deshacerla, y refresca la carpeta.
    func recordImageEdit(target: URL, backup: URL) {
        recordOperation(.overwrite(target: target, backup: backup))
        ThumbnailCache.shared.remove(for: target)
        if let idx = allFolderContents.firstIndex(where: { 
            $0.url == target || $0.url.standardized == target.standardized || $0.url.path == target.path 
        }) {
            let existing = allFolderContents[idx]
            var modDate = Date()
            var size = existing.fileSize
            if let resourceValues = try? target.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) {
                modDate = resourceValues.contentModificationDate ?? Date()
                size = Int64(resourceValues.fileSize ?? 0)
            }
            allFolderContents[idx] = FileItem(
                url: existing.url,
                name: existing.name,
                isDirectory: existing.isDirectory,
                creationDate: existing.creationDate,
                modificationDate: modDate,
                fileSize: size,
                isLocal: existing.isLocal,
                tagColor: existing.tagColor
            )
            updateFilteredFolderContents()
        } else {
            refresh()
        }
    }

    private func recordOperation(_ operation: FileOperationType) {
        undoHistory.append(UndoableAction(operation: operation, timestamp: Date()))
        canUndo = !undoHistory.isEmpty
    }

    /// Registra un archivo que creó el visor (fotograma, tramo de video) para poder deshacerlo.
    func didCreateFile(_ url: URL) {
        recordOperation(.copy(destinations: [url]))
        if currentFolderURL?.standardizedFileURL.path == url.deletingLastPathComponent().standardizedFileURL.path {
            reloadCurrentFolder()
        }
    }

    func undoLastAction() {
        guard !undoHistory.isEmpty else {
            showNotification("⚠️ No undo operation available")
            return
        }

        let action = undoHistory.removeLast()
        canUndo = !undoHistory.isEmpty

        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            switch action.operation {
            case .move(let items, let createdFolders):
                let fm = FileManager.default
                var failures = 0
                for item in items {
                    do {
                        try fm.moveItem(at: item.to, to: item.from)
                    } catch {
                        failures += 1
                        print("Could not undo move of \(item.to.lastPathComponent): \(error)")
                    }
                }
                createdFolders.forEach { Self.removeIfEmpty($0) }
                self?.finishUndo(failures == 0
                    ? "✅ Undo: \(action.actionDescription)"
                    : "⚠️ No se pudieron regresar \(failures) de \(items.count) archivos")

            case .copy(let destinations):
                // Solo las copias creadas por la app, y a la Papelera: nunca borrado permanente.
                let fm = FileManager.default
                var failures = 0
                for destination in destinations where fm.fileExists(atPath: destination.path) {
                    do {
                        try fm.trashItem(at: destination, resultingItemURL: nil)
                    } catch {
                        failures += 1
                        print("Could not trash copy \(destination.lastPathComponent): \(error)")
                    }
                }
                self?.finishUndo(failures == 0
                    ? "✅ Undo: \(action.actionDescription)"
                    : "⚠️ No se pudieron enviar \(failures) copias a la papelera")

            case .rename(let items):
                let failures = Self.revertRenames(items)
                self?.finishUndo(failures == 0
                    ? "✅ Undo: \(action.actionDescription)"
                    : "⚠️ No se pudo recuperar el nombre de \(failures) de \(items.count) archivos")

            case .createFolder(let folderURL):
                if Self.removeIfEmpty(folderURL) {
                    self?.finishUndo("✅ Undo: Deleted folder")
                } else {
                    self?.finishUndo("❌ Folder not empty, cannot undo")
                }

            case .delete(let items):
                guard !items.isEmpty else {
                    self?.finishUndo("⚠️ Restáuralo desde la Papelera")
                    return
                }
                var failures = 0
                for item in items {
                    do {
                        // moveItem falla si el nombre original ya está ocupado; nunca sobrescribe.
                        try FileManager.default.moveItem(at: item.to, to: item.from)
                    } catch {
                        failures += 1
                        print("Could not restore \(item.from.lastPathComponent) from Trash: \(error)")
                    }
                }
                self?.finishUndo(failures == 0
                    ? "✅ Undo: \(action.actionDescription)"
                    : "⚠️ \(failures) de \(items.count) siguen en la Papelera")

            case .tag(let previous):
                DispatchQueue.main.async {
                    guard let self else { return }
                    for (color, urls) in Dictionary(grouping: previous.keys, by: { previous[$0] ?? nil }) {
                        self.setTagColor(color, for: urls, recordsUndo: false)
                    }
                    self.finishUndo("✅ Undo: \(action.actionDescription)")
                }

            case .overwrite(let target, let backup):
                let folder = target.deletingLastPathComponent()
                let fileAccessed = target.startAccessingSecurityScopedResource()
                let folderAccessed = folder.startAccessingSecurityScopedResource()
                defer {
                    if fileAccessed { target.stopAccessingSecurityScopedResource() }
                    if folderAccessed { folder.stopAccessingSecurityScopedResource() }
                }
                do {
                    _ = try FileManager.default.replaceItemAt(target, withItemAt: backup)
                    DispatchQueue.main.async {
                        ThumbnailCache.shared.remove(for: target)
                        self?.showNotification("✅ Undo: Restored '\(target.lastPathComponent)'")
                        self?.refresh()
                    }
                } catch {
                    DispatchQueue.main.async {
                        self?.showNotification("❌ Could not restore original")
                    }
                }
            }
        }
    }

    @discardableResult
    nonisolated private static func removeIfEmpty(_ folder: URL) -> Bool {
        let fm = FileManager.default
        if (try? fm.contentsOfDirectory(atPath: folder.path)) == [".DS_Store"] {
            try? fm.removeItem(at: folder.appendingPathComponent(".DS_Store"))
        }
        // rmdir solo elimina carpetas vacías; FileManager.removeItem borraría el contenido.
        return rmdir(folder.path) == 0
    }

    /// Devuelve los nombres originales en dos fases: en un lote, el nombre original de un archivo
    /// puede ser el nombre actual de otro. Retorna cuántos no se pudieron regresar.
    nonisolated private static func revertRenames(_ items: [MovedItem]) -> Int {
        let fm = FileManager.default
        var failures = 0
        var pending: [(item: MovedItem, temp: URL)] = []
        for item in items {
            let temp = item.to.deletingLastPathComponent()
                .appendingPathComponent("\(UUID().uuidString)_\(item.to.lastPathComponent)")
            do {
                try fm.moveItem(at: item.to, to: temp)
                pending.append((item, temp))
            } catch {
                failures += 1
                print("Could not undo rename of \(item.to.lastPathComponent): \(error)")
            }
        }
        for (item, temp) in pending {
            do {
                try fm.moveItem(at: temp, to: item.from)
            } catch {
                failures += 1
                print("Could not restore name \(item.from.lastPathComponent): \(error)")
                // Su nombre original ya está ocupado: conserva el que tenía, nunca el temporal.
                do {
                    try fm.moveItem(at: temp, to: item.to)
                } catch {
                    print("Could not leave temporary name \(temp.lastPathComponent): \(error)")
                }
            }
        }
        return failures
    }

    /// Cierra un undo ya aplicado en disco: avisa y recarga sin cambiar de carpeta.
    nonisolated private func finishUndo(_ message: String) {
        DispatchQueue.main.async {
            self.showNotification(message)
            self.reloadCurrentFolder()
            self.completedUndoCount += 1
        }
    }

    // MARK: - Range Selection (Shift+Arrow with deselection)

    func updateSelectionAnchor(_ url: URL) {
        self.selectionAnchorURL = url
        // Capture the current selection as the base for upcoming Shift+Arrow extensions.
        self.selectionBaseURLs = self.selectedItemURLs
    }

    /// Selecciona desde el ancla hasta `url` (⇧ clic y ⇧ flechas). El ancla no se mueve,
    /// así que un rango posterior más corto deselecciona lo que queda fuera.
    func extendSelection(to url: URL, from origin: URL? = nil) {
        guard let newIndex = folderContents.firstIndex(where: { $0.url == url }) else { return }

        // El ancla deja de valer si la selección cambió por otra vía (letra, ⌘↑, recuadro, recarga).
        if selectionAnchorIndex == nil || !selectedItemURLs.contains(selectionAnchorURL!) {
            updateSelectionAnchor(origin ?? activeItemURL ?? url)
        }
        // base ∪ range: contracting the range deselects items outside it,
        // while preserving ⌘-click selections captured in the base.
        let visible = Set(folderContents.map(\.url))
        let range = computeSelectionRange(from: selectionAnchorIndex ?? newIndex, to: newIndex)
        selectedItemURLs = selectionBaseURLs.intersection(visible).union(range)
        activeItemURL = url
    }

    func computeSelectionRange(from anchorIndex: Int, to newIndex: Int) -> Set<URL> {
        let start = min(anchorIndex, newIndex)
        let end = max(anchorIndex, newIndex)
        return Set(folderContents[start...end].map { $0.url })
    }

}
