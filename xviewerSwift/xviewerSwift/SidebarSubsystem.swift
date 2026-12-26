import SwiftUI
import AppKit
import CoreFoundation
import UniformTypeIdentifiers

// MARK: - 1. ARQUITECTURA DE DATOS (Model & Enum)

enum SidebarSection: String, CaseIterable {
    case sources = "Sources"
    case disks = "Disks"
    case network = "Network"
    case bookmarks = "Bookmarks"
    case recent = "Recents"
}

struct SidebarFolderItem: Identifiable, Hashable {
    let id = UUID()
    let url: URL
    let name: String
    let systemIcon: String
    var visitCount: Int = 1
    var lastVisitDate: Date = Date.now
    var isCurrentSessionVisit: Bool = true
    var bookmarkData: Data? = nil
    var isSecurityScopedAccessActive: Bool = false
    var tagColor: FinderColor? = nil
}

struct PersistedSidebarItem: Codable {
    let name: String
    let systemIcon: String
    let visitCount: Int
    let lastVisitDate: Date
    let bookmarkData: Data
}

// MARK: - 2. GESTOR DE ESTADO DESACOPLADO (SidebarManager)

@MainActor
class SidebarManager: ObservableObject {
    @Published var sources: [SidebarFolderItem] = []
    @Published var disks: [SidebarFolderItem] = []
    @Published var network: [SidebarFolderItem] = []
    @Published var bookmarks: [SidebarFolderItem] = []
    @Published var recent: [SidebarFolderItem] = []

    private let bookmarksKey = "sidebar_bookmarks_v1"
    private let networkKey = "sidebar_network_v1"
    private let recentKey = "sidebar_recent_v2"

    private let maxRecentItems = 7
    private let recencyWeightDays = 30.0

    private var accessedURLs: [URL] = []
    private var volumeNotificationObservers: [NSObjectProtocol] = []

    init() {
        loadDefaultSources()
        loadState()
        setupVolumeNotifications()
        refreshMountedVolumesAsync()
    }

    deinit {
        for observer in volumeNotificationObservers {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
        // Liberar todos los recursos security-scoped abiertos
        for url in accessedURLs {
            url.stopAccessingSecurityScopedResource()
        }
    }

    // MARK: - Scoring & Sorting (Hybrid Frequency + Recency)

    private func calculateScore(for item: SidebarFolderItem) -> Double {
        // Frecuencia normalizada (rango esperado: 1-50 visitas)
        let normalizedFrequency = min(Double(item.visitCount) / 50.0, 1.0)
        let frequencyScore = normalizedFrequency * 0.6  // 60% del peso

        // Recencia basada en lastVisitDate
        let daysSinceLastVisit = Date.now.timeIntervalSince(item.lastVisitDate) / 86400.0
        let recencyScore: Double

        if daysSinceLastVisit < 1 {  // hoy
            recencyScore = 1.0
        } else if daysSinceLastVisit < 7 {  // esta semana
            recencyScore = 0.9 - (daysSinceLastVisit / 7.0) * 0.2
        } else if daysSinceLastVisit < 30 {  // este mes
            recencyScore = 0.7 - (daysSinceLastVisit / 30.0) * 0.5
        } else {  // más antiguos
            recencyScore = max(0.2 - (daysSinceLastVisit / 90.0), 0.0)
        }
        let recencyWeight = recencyScore * 0.4  // 40% del peso

        // ✨ NUEVO: Ajuste por profundidad y contexto de navegación
        let depthAndContextBonus = calculateDepthAndContextBonus(for: item)

        return frequencyScore + recencyWeight + depthAndContextBonus
    }

    private func calculateDepthAndContextBonus(for item: SidebarFolderItem) -> Double {
        // Bonus por profundidad: carpetas más profundas (específicas) son más valiosas
        let pathComponents = item.url.pathComponents.count
        let depthBonus = min(Double(pathComponents) / 10.0, 0.2)  // Max 0.2 bonus

        // Detectar si hay subcarpetas activas (visitadas en sesión actual)
        let hasActiveChildren = recent.contains { child in
            child.isCurrentSessionVisit &&
            child.url.path.hasPrefix(item.url.path) &&
            child.url.path != item.url.path
        }

        // Si hay hijas activas en sesión, penalizar la padre para priorizar hijas
        if hasActiveChildren {
            return depthBonus * 0.3  // Reduce significativamente el bonus
        }

        return depthBonus
    }

    private func sortRecents() {
        // Separar: sesión actual vs histórico
        let currentSession = recent.filter { $0.isCurrentSessionVisit }
        let historical = recent.filter { !$0.isCurrentSessionVisit }

        // Ordenar cada grupo por score
        let sortedCurrent = currentSession.sorted {
            calculateScore(for: $0) > calculateScore(for: $1)
        }
        let sortedHistorical = historical.sorted {
            calculateScore(for: $0) > calculateScore(for: $1)
        }

        // Concatenar: sesión actual primero, luego histórico
        recent = sortedCurrent + sortedHistorical
    }

    private func loadDefaultSources() {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        
        let downloads = fm.urls(for: .downloadsDirectory, in: .userDomainMask).first ?? home.appendingPathComponent("Downloads")
        let pictures = fm.urls(for: .picturesDirectory, in: .userDomainMask).first ?? home.appendingPathComponent("Pictures")
        
        let homeColor = FinderTagManager.tagColor(for: home)
        let downColor = FinderTagManager.tagColor(for: downloads)
        let picColor = FinderTagManager.tagColor(for: pictures)

        self.sources = [
            SidebarFolderItem(url: home, name: "Home", systemIcon: "house", tagColor: homeColor),
            SidebarFolderItem(url: downloads, name: "Descargas", systemIcon: "arrow.down.circle", tagColor: downColor),
            SidebarFolderItem(url: pictures, name: "Imágenes", systemIcon: "photo.on.rectangle", tagColor: picColor)
        ]
    }
    
    /// Registro de visita con algoritmo híbrido (frecuencia + recencia, max 13)
    func recordRecentVisit(url: URL) {
        let tagColor = FinderTagManager.tagColor(for: url)
        if let index = recent.firstIndex(where: { $0.url == url }) {
            var item = recent.remove(at: index)
            item.visitCount += 1
            item.lastVisitDate = Date.now
            item.isCurrentSessionVisit = true
            item.tagColor = tagColor
            recent.insert(item, at: 0)
        } else {
            let bData = createBookmark(for: url)
            let newItem = SidebarFolderItem(
                url: url,
                name: url.lastPathComponent,
                systemIcon: "clock",
                visitCount: 1,
                lastVisitDate: Date.now,
                isCurrentSessionVisit: true,
                bookmarkData: bData,
                tagColor: tagColor
            )
            recent.insert(newItem, at: 0)
        }

        // Re-ordenar con lógica híbrida (frecuencia + recencia, sesión actual primero)
        sortRecents()

        // Limitar a 13 items máximo
        while recent.count > maxRecentItems {
            let removed = recent.removeLast()
            if removed.isSecurityScopedAccessActive {
                removed.url.stopAccessingSecurityScopedResource()
                accessedURLs.removeAll { $0 == removed.url }
            }
        }
        saveState()
    }
    
    func pinFolder(url: URL) {
        guard !bookmarks.contains(where: { $0.url == url }) else { return }
        let bData = createBookmark(for: url)
        let tagColor = FinderTagManager.tagColor(for: url)
        let newItem = SidebarFolderItem(url: url, name: url.lastPathComponent, systemIcon: "bookmark.fill", visitCount: 1, bookmarkData: bData, tagColor: tagColor)
        bookmarks.append(newItem)
        saveState()
    }
    
    func unpinFolder(url: URL) {
        if let item = bookmarks.first(where: { $0.url == url }), item.isSecurityScopedAccessActive {
            url.stopAccessingSecurityScopedResource()
            accessedURLs.removeAll { $0 == url }
        }
        bookmarks.removeAll { $0.url == url }
        saveState()
    }

    /// Asigna o elimina el tag de color de Finder en una carpeta y actualiza todas las secciones del sidebar.
    func setFolderTagColor(_ color: FinderColor?, for url: URL) {
        do {
            try FinderTagManager.setTagColor(color, for: url)
        } catch {
            print("Error updating Finder tag for \(url.lastPathComponent): \(error.localizedDescription)")
        }
        updateTagColor(for: url, color: color)
    }

    /// Actualiza el color en memoria de todas las ocurrencias de una URL en el sidebar.
    func updateTagColor(for url: URL, color: FinderColor?) {
        func applyColor(to list: inout [SidebarFolderItem]) {
            for idx in list.indices {
                if list[idx].url == url {
                    list[idx].tagColor = color
                }
            }
        }
        applyColor(to: &sources)
        applyColor(to: &disks)
        applyColor(to: &network)
        applyColor(to: &bookmarks)
        applyColor(to: &recent)
    }

    func addNetworkMount(url: URL) {
        guard !network.contains(where: { $0.url == url }) else { return }
        let bData = createBookmark(for: url)
        let tagColor = FinderTagManager.tagColor(for: url)
        let newItem = SidebarFolderItem(url: url, name: url.lastPathComponent, systemIcon: "network", visitCount: 1, bookmarkData: bData, tagColor: tagColor)
        network.append(newItem)
        saveState()
    }

    func removeNetworkMount(url: URL) {
        if let item = network.first(where: { $0.url == url }), item.isSecurityScopedAccessActive {
            url.stopAccessingSecurityScopedResource()
            accessedURLs.removeAll { $0 == url }
        }
        network.removeAll { $0.url == url }
        saveState()
    }

    func addMountedDisk(url: URL) {
        guard !disks.contains(where: { $0.url == url }) else { return }
        let bData = createBookmark(for: url)
        let displayName = (try? url.resourceValues(forKeys: [.volumeLocalizedNameKey]).volumeLocalizedName) ?? url.lastPathComponent
        let tagColor = FinderTagManager.tagColor(for: url)
        let newItem = SidebarFolderItem(url: url, name: displayName, systemIcon: "externaldrive.fill", visitCount: 1, bookmarkData: bData, tagColor: tagColor)
        disks.append(newItem)
    }

    func removeMountedDisk(url: URL) {
        if let item = disks.first(where: { $0.url == url }), item.isSecurityScopedAccessActive {
            url.stopAccessingSecurityScopedResource()
            accessedURLs.removeAll { $0 == url }
        }
        disks.removeAll { $0.url == url }
    }

    /// Ejecuta la detección de discos y volúmenes de red en segundo plano para no congelar el hilo principal.
    func refreshMountedVolumesAsync() {
        Task.detached(priority: .userInitiated) { [weak self] in
            let detectedDisks = NetworkMount.currentMountedLocalDisks()
            let detectedNetwork = NetworkMount.currentMountedNetworkVolumes()

            await MainActor.run { [weak self] in
                guard let self = self else { return }
                // 1. Discos locales/externos
                self.disks.removeAll { item in
                    !FileManager.default.fileExists(atPath: item.url.path)
                }
                for url in detectedDisks {
                    self.addMountedDisk(url: url)
                }

                // 2. Volúmenes de red
                self.network.removeAll { item in
                    !FileManager.default.fileExists(atPath: item.url.path)
                }
                for url in detectedNetwork {
                    self.addNetworkMount(url: url)
                }
            }
        }
    }

    /// Mantiene compatibilidad disparando el escaneo en segundo plano.
    func refreshMountedDisks() {
        refreshMountedVolumesAsync()
    }

    func refreshMountedNetworkVolumes() {
        refreshMountedVolumesAsync()
    }

    private func setupVolumeNotifications() {
        let didMountObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didMountNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.refreshMountedVolumesAsync()
        }

        let didUnmountObs = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didUnmountNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            self?.refreshMountedVolumesAsync()
        }

        volumeNotificationObservers = [didMountObs, didUnmountObs]
    }
    
    private func createBookmark(for url: URL) -> Data? {
        do {
            let isAccessed = url.startAccessingSecurityScopedResource()
            defer { if isAccessed { url.stopAccessingSecurityScopedResource() } }
            return try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
        } catch {
            do {
                return try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            } catch {
                return nil
            }
        }
    }
    
    func makeSecureURL(_ url: URL) -> URL {
        guard let bData = createBookmark(for: url) else { return url }
        var isStale = false
        if let secureURL = try? URL(resolvingBookmarkData: bData, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale) {
            _ = secureURL.startAccessingSecurityScopedResource()
            return secureURL
        }
        return url
    }

    // MARK: - Persistence
    
    private func saveState() {
        saveItems(bookmarks, forKey: bookmarksKey)
        saveItems(network, forKey: networkKey)
        // Solo persistir la última ruta visitada para la siguiente sesión
        if let lastVisited = recent.max(by: { $0.lastVisitDate < $1.lastVisitDate }) {
            saveItems([lastVisited], forKey: recentKey)
        } else {
            saveItems([], forKey: recentKey)
        }
    }

    private func loadState() {
        bookmarks = loadItems(forKey: bookmarksKey)
        network = loadItems(forKey: networkKey)

        let loadedRecent = loadItems(forKey: recentKey)
        // Al iniciar la aplicación solo se conserva la última ruta visitada
        recent = Array(loadedRecent.prefix(1)).map { item in
            var modifiedItem = item
            modifiedItem.visitCount = 1
            modifiedItem.isCurrentSessionVisit = true
            return modifiedItem
        }
    }
    
    private func saveItems(_ items: [SidebarFolderItem], forKey key: String) {
        let persistedItems = items.compactMap { item -> PersistedSidebarItem? in
            guard let data = item.bookmarkData ?? createBookmark(for: item.url) else { return nil }
            return PersistedSidebarItem(
                name: item.name,
                systemIcon: item.systemIcon,
                visitCount: item.visitCount,
                lastVisitDate: item.lastVisitDate,
                bookmarkData: data
            )
        }
        if let encoded = try? JSONEncoder().encode(persistedItems) {
            UserDefaults.standard.set(encoded, forKey: key)
        }
    }
    
    private func loadItems(forKey key: String) -> [SidebarFolderItem] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let persistedItems = try? JSONDecoder().decode([PersistedSidebarItem].self, from: data) else {
            return []
        }

        var loadedItems: [SidebarFolderItem] = []
        for pItem in persistedItems {
            var isStale = false
            var url: URL?
            do {
                url = try URL(resolvingBookmarkData: pItem.bookmarkData, options: [.withSecurityScope, .withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &isStale)
                if let resolvedURL = url, !FileManager.default.fileExists(atPath: resolvedURL.path) {
                    continue
                }
            } catch {
                print("Failed to resolve secure bookmark: \(error)")
                continue
            }
            if let validURL = url {
                let isAccessed = validURL.startAccessingSecurityScopedResource()
                if isAccessed {
                    accessedURLs.append(validURL)
                }
                let isLocal = (try? validURL.resourceValues(forKeys: [.volumeIsLocalKey]))?.volumeIsLocal ?? true
                let color = isLocal ? FinderTagManager.tagColor(for: validURL) : nil
                var item = SidebarFolderItem(
                    url: validURL,
                    name: pItem.name,
                    systemIcon: pItem.systemIcon,
                    visitCount: pItem.visitCount,
                    lastVisitDate: pItem.lastVisitDate,
                    isCurrentSessionVisit: false,
                    bookmarkData: pItem.bookmarkData,
                    tagColor: color
                )
                item.isSecurityScopedAccessActive = isAccessed
                loadedItems.append(item)
            }
        }
        return loadedItems
    }
}

// MARK: - 3. COMPONENTE DE INTERFAZ DE USUARIO (SidebarNavigationView)

struct SidebarNavigationView: View {
    @ObservedObject var manager: SidebarManager
    @Binding var selectedFolderURL: URL?
    var performDropAction: (([NSItemProvider], URL) -> Void)?

    var body: some View {
        List(selection: $selectedFolderURL) {

            // Sección: Fuentes
            Section(header: Text(SidebarSection.sources.rawValue)) {
                ForEach(manager.sources) { item in
                    SidebarItemRow(item: item, performDropAction: performDropAction)
                        .tag(item.url)
                        .contextMenu {
                            tagColorMenu(for: item)
                            Divider()
                            Button { TerminalLauncher.open(at: item.url) } label: {
                                Label("Abrir Terminal aquí", systemImage: "terminal")
                            }
                            Button {
                                NSWorkspace.shared.activateFileViewerSelecting([item.url])
                            } label: {
                                Label("Mostrar en Finder", systemImage: "folder")
                            }
                        }
                }
            }

            // Sección: Discos
            if !manager.disks.isEmpty {
                Section(header: Text(SidebarSection.disks.rawValue)) {
                    ForEach(manager.disks) { item in
                        SidebarItemRow(item: item, performDropAction: performDropAction)
                            .tag(item.url)
                            .contextMenu {
                                tagColorMenu(for: item)
                                Divider()
                                Button { TerminalLauncher.open(at: item.url) } label: {
                                    Label("Abrir Terminal aquí", systemImage: "terminal")
                                }
                                Button {
                                    NSWorkspace.shared.activateFileViewerSelecting([item.url])
                                } label: {
                                    Label("Mostrar en Finder", systemImage: "folder")
                                }
                            }
                    }
                }
            }

            // Sección: Network
            if !manager.network.isEmpty {
                Section(header: Text(SidebarSection.network.rawValue)) {
                    ForEach(manager.network) { item in
                        SidebarItemRow(item: item, performDropAction: performDropAction)
                            .tag(item.url)
                            .contextMenu {
                                tagColorMenu(for: item)
                                Divider()
                                Button { TerminalLauncher.open(at: item.url) } label: {
                                    Label("Abrir Terminal aquí", systemImage: "terminal")
                                }
                                Button(role: .destructive) {
                                    manager.removeNetworkMount(url: item.url)
                                } label: {
                                    Label("Desconectar", systemImage: "trash")
                                }
                            }
                    }
                }
            }

            // Sección: Marcadores
            Section(header: Text(SidebarSection.bookmarks.rawValue)) {
                ForEach(manager.bookmarks) { item in
                    SidebarItemRow(item: item, performDropAction: performDropAction)
                        .tag(item.url)
                        .contextMenu {
                            tagColorMenu(for: item)
                            Divider()
                            Button { TerminalLauncher.open(at: item.url) } label: {
                                Label("Abrir Terminal aquí", systemImage: "terminal")
                            }
                            Button(role: .destructive) {
                                manager.unpinFolder(url: item.url)
                            } label: {
                                Label("Eliminar Marcador", systemImage: "trash")
                            }
                        }
                }
            }

            // Sección: Recientes
            Section(header: Text(SidebarSection.recent.rawValue)) {
                ForEach(manager.recent) { item in
                    SidebarItemRow(item: item, performDropAction: performDropAction)
                        .tag(item.url)
                        .contextMenu {
                            tagColorMenu(for: item)
                            Divider()
                            Button { TerminalLauncher.open(at: item.url) } label: {
                                Label("Abrir Terminal aquí", systemImage: "terminal")
                            }
                            Button {
                                manager.pinFolder(url: item.url)
                            } label: {
                                Label("Añadir a Marcadores", systemImage: "bookmark")
                            }
                        }
                }
            }
        }
        .listStyle(.sidebar)
    }

    @ViewBuilder
    private func tagColorMenu(for item: SidebarFolderItem) -> some View {
        Menu {
            Button {
                manager.setFolderTagColor(nil, for: item.url)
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
                    manager.setFolderTagColor(fColor, for: item.url)
                } label: {
                    HStack {
                        Label(fColor.localizedName, systemImage: item.tagColor == fColor ? "checkmark.circle.fill" : "circle.fill")
                    }
                }
            }
        } label: {
            Label("Color de etiqueta...", systemImage: "tag")
        }
    }
}

// Componente visual aislado para mantener limpio el List principal
fileprivate struct SidebarItemRow: View {
    let item: SidebarFolderItem
    var performDropAction: (([NSItemProvider], URL) -> Void)?

    @State private var isTargeted: Bool = false

    var body: some View {
        HStack {
            Image(systemName: item.systemIcon)
                .foregroundColor(item.tagColor?.color ?? .accentColor)
            Text(item.name)
            Spacer()
            if item.visitCount > 1 {
                Text("\(item.visitCount)")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.15))
                    .cornerRadius(3)
            }
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(isTargeted ? Color.blue.opacity(0.2) : Color.clear)
        .cornerRadius(4)
        .onDrop(of: [.fileURL], isTargeted: $isTargeted) { providers in
            performDropAction?(providers, item.url)
            return true
        }
    }
}
