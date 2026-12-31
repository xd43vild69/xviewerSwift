import SwiftUI
import UniformTypeIdentifiers

struct PaneBrowserView: View {
    @ObservedObject var sidebarManager: SidebarManager
    @Binding var sidebarSelection: URL?
    @ObservedObject var session: BrowserSession
    var otherPaneSelectedImageCount: Int = 0
    var crossPaneCompareAction: (() -> Void)? = nil
    var onActivatePane: (() -> Void)? = nil
    /// Recibe lo soltado y la carpeta destino (una celda de carpeta o la carpeta del panel).
    var onDropFiles: (([NSItemProvider], URL) -> Void)? = nil
    @State private var scrollDebounceTask: Task<Void, Never>?
    @State private var isDropTargeted: Bool = false
    /// Local al panel: en la sesión, cada paso del scroll redibujaba la ventana entera.
    @State private var isScrolling = false

    var body: some View {

        GeometryReader { geometry in
            let isList = session.viewMode == .list
            let columns = isList ? 1 : GridLayout.columnCount(for: geometry.size.width)
            let bookmarkedURLs = Set(sidebarManager.bookmarks.map(\.url))
            let selectedImageCount: Int = {
                guard !session.selectedItemURLs.isEmpty else { return 0 }
                let imageURLs = Set(session.imageItems.map(\.url))
                return session.selectedItemURLs.intersection(imageURLs).count
            }()
            let canSamePaneCompare = (selectedImageCount == 2)
            let canCrossPaneCompare = (crossPaneCompareAction != nil && selectedImageCount == 1 && otherPaneSelectedImageCount == 1)

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(minimum: 100)), count: columns), spacing: GridLayout.rowSpacing(isList: isList)) {
                        ForEach(session.folderContents) { item in
                            GridItemCell(
                                item: item,
                                isSelected: session.selectedItemURLs.contains(item.url),
                                selectedItemURLs: $session.selectedItemURLs,
                                activeItemURL: $session.activeItemURL,
                                fullScreenImageURL: $session.fullScreenImageURL,
                                currentSortOrder: $session.currentSortOrder,
                                loadFolderAction: { url in
                                    sidebarSelection = nil
                                    session.loadFolder(url: url, sidebarManager: sidebarManager)
                                },
                                moveItemAction: { url in
                                    session.moveItem(url)
                                },
                                createNewFolderAction: {
                                    session.createNewFolder()
                                },
                                newFolderWithSelectionAction: {
                                    session.createNewFolderWithSelection()
                                },
                                openWithKritaAction: { url in
                                    session.openWithKrita(url)
                                },
                                openWithLightroomAction: { url in
                                    session.openWithLightroom(url)
                                },
                                openWithPhotoshopAction: { url in
                                    session.openWithPhotoshop(url)
                                },
                                openWithCompositorAction: { url in
                                    session.openWithCompositor(url)
                                },
                                findInFinderAction: { url in
                                    session.findInFinder(url)
                                },
                                renameItemAction: { url in
                                    if session.selectedItemURLs.count > 1 && session.selectedItemURLs.contains(url) {
                                        session.promptBulkRename()
                                    } else {
                                        session.promptSingleRename(for: url)
                                    }
                                },
                                showPropertiesAction: { url in
                                    session.propertiesURL = url
                                    session.isShowingProperties = true
                                },
                                isBookmarked: bookmarkedURLs.contains(item.url),
                                toggleBookmarkAction: {
                                    if bookmarkedURLs.contains(item.url) {
                                        sidebarManager.unpinFolder(url: item.url)
                                    } else {
                                        sidebarManager.pinFolder(url: item.url)
                                    }
                                },
                                isSingleSelection: session.selectedItemURLs.count == 1 && session.selectedItemURLs.contains(item.url),
                                performDropAction: { providers, destinationURL in
                                    onDropFiles?(providers, destinationURL)
                                },
                                onDragStart: { url in
                                    InternalDrag.shared.begin(origin: url, session: session)
                                },
                                updateSelectionAnchorAction: { url in
                                    session.updateSelectionAnchor(url)
                                },
                                isActive: session.activeItemURL == item.url,
                                canCompare: !item.isDirectory && (canSamePaneCompare || canCrossPaneCompare) && session.selectedItemURLs.contains(item.url),
                                compareAction: {
                                    let singlePaneURLs = session.folderContents.filter {
                                        !$0.isDirectory && $0.isImage && session.selectedItemURLs.contains($0.url)
                                    }.map(\.url)
                                    if singlePaneURLs.count == 2 {
                                        session.compareImageURLs = singlePaneURLs
                                    } else {
                                        crossPaneCompareAction?()
                                    }
                                },
                                setTagColorAction: { targetURL, color in
                                    let urlsToUpdate: [URL]
                                    if session.selectedItemURLs.contains(targetURL) && session.selectedItemURLs.count > 1 {
                                        urlsToUpdate = Array(session.selectedItemURLs)
                                    } else {
                                        urlsToUpdate = [targetURL]
                                    }
                                    session.setTagColor(color, for: urlsToUpdate)
                                    sidebarManager.updateTagColor(for: targetURL, color: color)
                                },
                                onActivatePane: onActivatePane,
                                onItemClick: { clickedItem in
                                    session.handleItemClick(clickedItem) { url in
                                        sidebarSelection = nil
                                        session.loadFolder(url: url, sidebarManager: sidebarManager)
                                    }
                                },
                                isListRow: isList,
                                rowWidth: geometry.size.width
                            )
                            .id(item.url)
                        }
                    }
                    .environment(\.thumbnailLoader, session.thumbnailLoader)
                    .padding(GridLayout.padding)
                    .background(
                        GeometryReader { geo in
                            Color.clear
                                .onAppear {
                                    GridScrollOffset.contentMinY = geo.frame(in: .named("GridSpace")).minY
                                }
                                .onChange(of: geo.frame(in: .named("GridSpace")).minY) { _, minY in
                                    GridScrollOffset.contentMinY = minY
                                    if !isScrolling { isScrolling = true }
                                    scrollDebounceTask?.cancel()
                                    scrollDebounceTask = Task { @MainActor in
                                        try? await Task.sleep(nanoseconds: 150_000_000)
                                        guard !Task.isCancelled else { return }
                                        isScrolling = false
                                    }
                                }
                        }
                    )
                    .environment(\.isScrolling, isScrolling)
                }
                .coordinateSpace(name: "GridSpace")
                .rubberBandSelection(
                    selectedItemURLs: $session.selectedItemURLs,
                    activeItemURL: $session.activeItemURL,
                    folderContents: session.folderContents,
                    columns: columns,
                    viewportWidth: geometry.size.width,
                    isList: isList
                )
                .onChange(of: session.activeItemURL) { oldURL, newURL in
                    if let url = newURL {
                        proxy.scrollTo(url)
                    }
                }
                .onChange(of: session.folderContents) { _, newContents in
                    if !session.keepsScrollPosition, !newContents.isEmpty, let url = session.activeItemURL {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                            proxy.scrollTo(url)
                        }
                    }
                }
            }
            .onChange(of: columns, initial: true) { _, newColumns in
                session.currentColumnCount = newColumns
            }
            .onChange(of: session.currentSortOrder) { oldOrder, newOrder in
                session.updateFilteredFolderContents()
            }
        }
        .overlay {
            // Evita borrar una carpeta creyendo que está vacía
            if session.folderContents.isEmpty && session.filterText.isEmpty
                && !session.showAllFiles && session.otherFileCount > 0 {
                VStack(spacing: 10) {
                    Image(systemName: "eye.slash")
                        .font(.system(size: 32))
                    Text(session.otherFileCount == 1
                         ? "Esta carpeta no está vacía: hay 1 archivo oculto"
                         : "Esta carpeta no está vacía: hay \(session.otherFileCount) archivos ocultos")
                    Button("Mostrar todos") {
                        session.showAllFiles = true
                        session.reloadCurrentFolder(sidebarManager: sidebarManager)
                    }
                }
                .foregroundColor(.secondary)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(isDropTargeted ? Color.blue.opacity(0.08) : Color.clear)
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .stroke(isDropTargeted ? Color.blue : Color.clear, lineWidth: 2)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            onActivatePane?()
            session.selectedItemURLs.removeAll()
            session.activeItemURL = nil
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            guard let onDropFiles, let folder = session.currentFolderURL else { return false }
            onDropFiles(providers, folder)
            return true
        }
        .contextMenu {
            Button { session.viewMode = session.viewMode == .grid ? .list : .grid } label: {
                Label(session.viewMode == .grid ? "View as List" : "View as Grid",
                      systemImage: session.viewMode == .grid ? "list.bullet" : "square.grid.2x2")
            }
            Divider()
            Button { session.currentSortOrder = .name } label: {
                Label("Order by name", systemImage: session.currentSortOrder == .name ? "checkmark" : "")
            }
            Button { session.currentSortOrder = .date } label: {
                Label("Order by date", systemImage: session.currentSortOrder == .date ? "checkmark" : "")
            }
            Button { session.currentSortOrder = .size } label: {
                Label("Order by size", systemImage: session.currentSortOrder == .size ? "checkmark" : "")
            }
            Divider()
            Button { session.createNewFolder() } label: {
                Label("New Folder", systemImage: "folder.badge.plus")
            }
            if let folder = session.currentFolderURL {
                Button { TerminalLauncher.open(at: folder) } label: {
                    Label("Abrir Terminal aquí", systemImage: "terminal")
                }
            }
            Button { session.promptBulkRename() } label: {
                Label(session.selectedItemURLs.count > 1 ? "Rename \(session.selectedItemURLs.count) Items..." : "Rename All...", systemImage: "pencil.line")
            }
            // Un filtro no la oculta: reparte la carpeta completa.
            if !session.allFolderContents.isEmpty || session.otherFileCount > 0 {
                Divider()
                Button { session.partitionCurrentFolder() } label: {
                    Label("Partitioning (100 files/folder, by name)", systemImage: "rectangle.split.3x1")
                }
            }
        }
    
    }
}
