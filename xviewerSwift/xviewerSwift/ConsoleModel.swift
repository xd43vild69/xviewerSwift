import AppKit
import Combine

/// Lo que la consola necesita de la ventana, además de su propio panel.
struct ConsoleHost {
    let run: (AppCommand) -> Void
    let go: (PathDestination) -> Void
    /// Se movieron o copiaron archivos a esta carpeta.
    let didTransfer: (URL) -> Void
}

/// Consola de un panel: filtra mientras se escribe, explica qué hará ↵ y lo ejecuta.
@MainActor
final class ConsoleModel: ObservableObject {
    struct Status: Equatable {
        enum Level { case hint, ready, warning, error }
        var text: String
        var level: Level = .hint
    }

    struct Suggestion: Identifiable, Equatable {
        /// Reemplaza lo escrito desde `Completion.start`.
        let insertion: String
        let label: String
        var id: String { insertion }
    }

    private static let hint = Status(text: "ext:png size:>5mb date:today | mv ~/Best      “texto”  -excluir  type: tag: *.jpg")
    private static let maxSuggestions = 8

    @Published private(set) var text = ""
    @Published private(set) var isFocused = false
    @Published private(set) var status = ConsoleModel.hint
    @Published private(set) var suggestions: [Suggestion] = []
    @Published private(set) var highlighted: Int?
    @Published private(set) var summary = ""

    weak var field: CommandTextField?
    /// Carpeta del otro panel, para `mv other`. `nil` sin vista dividida.
    var otherFolder: () -> URL? = { nil }

    private unowned let session: BrowserSession
    private var program = ConsoleProgram()
    private var completionStart = "".startIndex
    private var evaluation: Task<Void, Never>?
    private var folderLookup: Task<Void, Never>?
    private var isSubmitting = false
    /// Archivos que ya se avisó que irán a la papelera; ↵ otra vez los envía.
    private var confirmedTargets: Set<URL>?
    /// Selección al entrar: escribir filtra la cuadrícula y la recortaría, y `mv` debe actuar sobre ella.
    private var savedSelection: (urls: Set<URL>, active: URL?)?
    private var historyIndex: Int?
    private var draft = ""
    private var sessionObserver: AnyCancellable?

    init(session: BrowserSession) {
        self.session = session
        sessionObserver = Publishers.CombineLatest(session.$folderContents, session.$selectedItemURLs)
            .debounce(for: .milliseconds(60), scheduler: RunLoop.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated { self?.contentsChanged() }
            }
    }

    var hasContent: Bool { !text.isEmpty || session.consoleQuery != nil }

    // MARK: - Foco

    func focus() {
        guard let field else { return }
        field.takeFocus()
        field.currentEditor()?.selectedRange = NSRange(location: (field.stringValue as NSString).length, length: 0)
    }

    private func leave() {
        guard let window = field?.window else { return }
        window.makeFirstResponder(window.contentView)
    }

    func didFocus() {
        guard !isFocused else { return }
        isFocused = true
        historyIndex = nil
        savedSelection = (session.selectedItemURLs, session.activeItemURL)
        evaluate()
    }

    func didBlur() {
        guard isFocused else { return }
        // Un filtro a medio aplicar debe coincidir con lo que quedó escrito.
        if evaluation != nil { evaluate() }
        isFocused = false
        savedSelection = nil
        confirmedTargets = nil
        folderLookup?.cancel()
        suggestions = []
        highlighted = nil
    }

    /// Esc: descarta lo escrito y recupera la selección.
    func cancel() {
        clear()
        leave()
    }

    func clear() {
        evaluation?.cancel()
        evaluation = nil
        historyIndex = nil
        highlighted = nil
        if !text.isEmpty { text = "" }
        evaluate()
    }

    /// Intercambia lo escrito cuando los paneles cambian de lado.
    func swapText(with other: ConsoleModel) {
        (text, other.text) = (other.text, text)
        evaluate()
        other.evaluate()
    }

    // MARK: - Escritura

    func userTyped(_ newText: String) {
        guard newText != text else { return }
        text = newText
        historyIndex = nil
        highlighted = nil
        scheduleEvaluation()
    }

    private func scheduleEvaluation() {
        evaluation?.cancel()
        evaluation = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 70_000_000)
            if Task.isCancelled { return }
            self?.evaluate()
        }
    }

    private func evaluate() {
        evaluation?.cancel()
        evaluation = nil
        confirmedTargets = nil
        program = ConsoleProgram.parse(text, commands: AppCommand.consoleNames)

        let hadQuery = session.consoleQuery != nil
        session.consoleQuery = program.query
        if hadQuery && program.query == nil { restoreSelection() }

        updateStatus()
        updateSummary()
        if highlighted == nil { updateSuggestions() }
    }

    private func restoreSelection() {
        guard let savedSelection else { return }
        let visible = Set(session.folderContents.map(\.url))
        session.selectedItemURLs = savedSelection.urls.intersection(visible)
        session.activeItemURL = savedSelection.active.flatMap { visible.contains($0) ? $0 : nil } ?? session.activeItemURL
    }

    private func contentsChanged() {
        updateSummary()
        if isFocused && confirmedTargets == nil && !isSubmitting { updateStatus() }
    }

    // MARK: - Vista previa

    /// Con consulta, lo que coincide; sin ella, la selección.
    private func targets() -> [FileItem] {
        guard let query = program.query else {
            return session.folderContents.filter { session.selectedItemURLs.contains($0.url) }
        }
        return session.folderContents.filter { query.includesFolders || !$0.isDirectory }
    }

    private func updateSummary() {
        let items = session.folderContents
        let selected = session.selectedItemURLs.count > 1 ? items.filter { session.selectedItemURLs.contains($0.url) } : []
        var parts = ["\(session.allFolderContents.count.formatted()) items"]
        if program.query != nil { parts.append("\(items.count.formatted()) match") }
        if !selected.isEmpty { parts.append("\(selected.count.formatted()) sel") }
        let measured = selected.isEmpty ? items : selected
        parts.append(ByteCountFormatter.string(fromByteCount: measured.reduce(0) { $0 + $1.fileSize }, countStyle: .file))
        let newSummary = parts.joined(separator: " · ")
        if summary != newSummary { summary = newSummary }
    }

    private func updateStatus() {
        let newStatus = makeStatus()
        if status != newStatus { status = newStatus }
    }

    private func makeStatus() -> Status {
        if program.isEmpty { return Self.hint }
        if let error = program.error { return Status(text: error, level: .error) }
        if let name = program.command, let command = AppCommand.named(name) {
            return Status(text: "↵ \(command.title)", level: .ready)
        }
        if program.actions.isEmpty {
            return Status(text: "↵ Dejar el filtro puesto  ·  | para actuar sobre lo filtrado  ·  Esc lo quita")
        }
        let items = targets()
        do {
            let steps = try program.actions.map { try describe($0, items) }
            let isTrash = program.actions.last == .trash
            return Status(text: "↵ " + steps.joined(separator: ", luego "), level: isTrash ? .warning : .ready)
        } catch {
            return Status(text: (error as? ConsoleError)?.message ?? error.localizedDescription, level: .error)
        }
    }

    private func describe(_ action: ConsoleAction, _ items: [FileItem]) throws -> String {
        switch action {
        case .changeFolder(let path): return "Ir a \(path)"
        case .makeFolder(let name): return "Crear la carpeta “\(name)”"
        case .sort(let order): return "Ordenar por \(order.rawValue)"
        default: break
        }
        guard !items.isEmpty else {
            throw ConsoleError(program.query == nil ? "No hay nada seleccionado" : "Ningún archivo coincide")
        }
        let files = items.count == 1 ? "“\(items[0].name)”" : "\(items.count.formatted()) elementos"
        switch action {
        case .move(let path): return "Mover \(files) → \(path)"
        case .copy(let path): return "Copiar \(files) → \(path)"
        case .tag(let color): return color.map { "Etiquetar \(files) en \($0.localizedName.lowercased())" } ?? "Quitar la etiqueta a \(files)"
        case .rename(let template):
            let moves = try RenameTemplate.moves(for: items, template: template, existing: session.allFolderContents)
            return "Renombrar \(files):  \(moves[0].0.lastPathComponent) → \(moves[0].1.lastPathComponent)"
        case .trash: return "Enviar \(files) a la papelera"
        case .select: return "Seleccionar \(files)"
        case .compare:
            guard items.count == 2, items.allSatisfy(\.isImage) else { throw ConsoleError("compare necesita exactamente dos imágenes") }
            return "Comparar “\(items[0].name)” y “\(items[1].name)”"
        case .open:
            guard let media = items.first(where: \.isMedia) else { throw ConsoleError("No hay imágenes ni videos que abrir") }
            return "Abrir “\(media.name)”"
        case .changeFolder, .makeFolder, .sort: return ""
        }
    }

    // MARK: - Ejecución

    func submit(host: ConsoleHost) {
        guard !isSubmitting else { return }
        if evaluation != nil { evaluate() }

        if program.isEmpty {
            leave()
            return
        }
        if status.level == .error {
            NSSound.beep()
            return
        }
        if let name = program.command, let command = AppCommand.named(name) {
            remember()
            clear()
            leave()
            host.run(command)
            return
        }
        if program.actions.isEmpty {
            // Solo consulta: el filtro queda puesto y el teclado vuelve a la cuadrícula.
            remember()
            leave()
            return
        }

        let actions = program.actions
        let items = targets()
        if actions.last == .trash {
            let urls = Set(items.map(\.url))
            guard confirmedTargets == urls else {
                confirmedTargets = urls
                status = Status(text: "↵ otra vez para enviar \(items.count.formatted()) a la papelera  ·  Esc cancela", level: .warning)
                return
            }
        }

        guard let path = Self.path(in: actions) else {
            finish(actions, items, destination: nil, host: host)
            return
        }

        // Fuera del hilo principal: un disco de red caído puede tardar en responder.
        isSubmitting = true
        let submitted = text
        let base = session.currentFolderURL
        let other = otherFolder()
        Task {
            let destination = await Task.detached { () -> PathDestination? in
                if path == "other" { return other.map { PathDestination(folder: $0, file: nil, missing: nil) } }
                return PathDestination.resolve(path, relativeTo: base)
            }.value
            isSubmitting = false
            // Si mientras tanto cambió la línea o la carpeta, ya no es lo que se pidió.
            guard text == submitted, session.currentFolderURL == base else { return }
            if let problem = Self.problem(with: destination, path: path, action: actions.last, items: items) {
                status = Status(text: problem, level: .error)
                NSSound.beep()
                return
            }
            finish(actions, items, destination: destination, host: host)
        }
    }

    private static func path(in actions: [ConsoleAction]) -> String? {
        switch actions.last {
        case .move(let path), .copy(let path), .changeFolder(let path): return path
        default: return nil
        }
    }

    private static func problem(with destination: PathDestination?, path: String, action: ConsoleAction?, items: [FileItem]) -> String? {
        guard let destination else {
            return path == "other" ? "No hay otro panel abierto" : "No es una ruta válida"
        }
        if let missing = destination.missing { return "No existe “\(missing)” en \(destination.folder.path)" }
        if case .changeFolder = action { return nil }
        if destination.file != nil { return "“\(path)” es un archivo, no una carpeta" }
        var isCopy = false
        if case .copy = action { isCopy = true }
        if FileDrop.droppable(items.map(\.url), to: destination.folder, isCopy: isCopy).count != items.count {
            return "Algún elemento ya está en esa carpeta o la contiene"
        }
        return nil
    }

    private func finish(_ actions: [ConsoleAction], _ items: [FileItem], destination: PathDestination?, host: ConsoleHost) {
        remember()
        clear()
        leave()
        for action in actions { perform(action, items, destination: destination, host: host) }
    }

    private func perform(_ action: ConsoleAction, _ items: [FileItem], destination: PathDestination?, host: ConsoleHost) {
        let urls = items.map(\.url)
        switch action {
        case .move:
            if let folder = destination?.folder { transfer(urls, to: folder, isCopy: false, host: host) }
        case .copy:
            if let folder = destination?.folder { transfer(urls, to: folder, isCopy: true, host: host) }
        case .tag(let color):
            session.setTagColor(color, for: urls)
        case .rename(let template):
            guard let moves = try? RenameTemplate.moves(for: items, template: template, existing: session.allFolderContents) else { return }
            Task { await session.processRenames(moves: moves) }
        case .trash:
            session.delete(urls)
        case .select:
            session.selectedItemURLs = Set(urls)
            session.activeItemURL = urls.first
        case .compare:
            session.compareImageURLs = urls
        case .open:
            guard let url = items.first(where: \.isMedia)?.url else { return }
            session.selectedItemURLs = [url]
            session.activeItemURL = url
            session.fullScreenImageURL = url
        case .sort(let order):
            session.currentSortOrder = order
        case .changeFolder:
            if let destination { host.go(destination) }
        case .makeFolder(let name):
            if let folder = session.currentFolderURL { session.createFolder(named: name, in: folder) }
        }
    }

    private func transfer(_ urls: [URL], to folder: URL, isCopy: Bool, host: ConsoleHost) {
        let session = self.session
        var copied = 0
        session.moveFiles(urls: urls, to: folder, isCopy: isCopy, onCopied: { copied = $0.count }) {
            // Lo que se movió ya no está en la lista del panel.
            let remaining = Set(session.allFolderContents.map(\.url)).intersection(urls).count
            let done = isCopy ? copied : urls.count - remaining
            let isComplete = isCopy ? copied >= urls.count : remaining == 0
            session.showNotification("\(isComplete ? "✅" : "⚠️") \(isCopy ? "Copiados" : "Movidos"): \(done) → \(folder.lastPathComponent)"
                                     + (isComplete ? "" : " (pedidos: \(urls.count))"))
            host.didTransfer(folder)
        }
    }

    // MARK: - Historial

    private static let historyKey = "consoleHistory"
    private static let maxHistory = 100
    private static var history: [String] {
        get { UserDefaults.standard.stringArray(forKey: historyKey) ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: historyKey) }
    }

    private func remember() {
        let line = text.trimmingCharacters(in: .whitespaces)
        guard !line.isEmpty else { return }
        Self.history = Array((Self.history.filter { $0 != line } + [line]).suffix(Self.maxHistory))
    }

    func recallHistory(older: Bool) {
        let history = Self.history
        guard !history.isEmpty else { return }
        if historyIndex == nil {
            guard older else { return }
            draft = text
        }
        let next = (historyIndex ?? history.count) + (older ? -1 : 1)
        guard next >= 0 else { return }
        highlighted = nil
        if next >= history.count {
            historyIndex = nil
            text = draft
        } else {
            historyIndex = next
            text = history[next]
        }
        scheduleEvaluation()
    }

    // MARK: - Autocompletado

    /// Tab: completa; si hay varias opciones, cada Tab pasa a la siguiente.
    func complete(backwards: Bool = false) {
        if evaluation != nil && highlighted == nil { evaluate() }
        guard !suggestions.isEmpty else { return }
        let count = suggestions.count
        accept(at: highlighted.map { ($0 + (backwards ? count - 1 : 1)) % count } ?? (backwards ? count - 1 : 0))
    }

    func accept(at index: Int) {
        guard suggestions.indices.contains(index) else { return }
        highlighted = suggestions.count > 1 ? index : nil
        historyIndex = nil
        let prefix = String(text[..<completionStart])
        text = prefix + suggestions[index].insertion
        // El texto es otro String: el índice se recalcula sobre él.
        completionStart = text.index(text.startIndex, offsetBy: prefix.count)
        scheduleEvaluation()
    }

    private func updateSuggestions() {
        folderLookup?.cancel()
        guard isFocused else {
            suggestions = []
            return
        }
        let segments = ConsoleLexer.segments(text)
        let isFirst = segments.count == 1
        var tokens = segments[segments.count - 1]
        let current: ConsoleToken
        if let last = tokens.last, text.last?.isWhitespace == false || text.hasSuffix("\\ ") {
            current = last
            tokens.removeLast()
        } else {
            current = ConsoleToken(start: text.endIndex)
        }

        let action = tokens.first.flatMap { $0.isLiteral ? nil : ConsoleAction.spec(named: $0.text) }
        if let action, action.takesArgument {
            suggestArgument(for: action.name, arguments: Array(tokens.dropFirst()) + [current])
        } else if isFirst, let colon = current.colon, !current.isLiteral {
            suggestValues(for: current, colon: colon)
        } else if current.isLiteral || (current.text.isEmpty && !(tokens.isEmpty && !isFirst)) {
            // Con la línea vacía basta la pista; no se sugiere nada hasta escribir.
            suggestions = []
        } else {
            suggestWords(for: current, isHead: tokens.isEmpty, isFirst: isFirst)
        }
    }

    private func show(_ options: [Suggestion], from start: String.Index) {
        completionStart = start
        let written = String(text[start...])
        let useful = options.filter { $0.insertion != written }
        suggestions = Array(useful.prefix(Self.maxSuggestions))
    }

    private func suggestWords(for token: ConsoleToken, isHead: Bool, isFirst: Bool) {
        let typed = token.text.lowercased()
        let sign = isFirst && typed.hasPrefix("-") ? "-" : ""
        let prefix = String(typed.dropFirst(sign.count))
        var options: [Suggestion] = []
        if isFirst {
            options += FileQuery.fields.filter { $0.hasPrefix(prefix) }.map { Suggestion(insertion: "\(sign)\($0):", label: "\($0):") }
        }
        if isHead && sign.isEmpty {
            options += ConsoleAction.specs
                .filter { $0.name.hasPrefix(prefix) && (isFirst || !["cd", "mkdir"].contains($0.name)) }
                .map { Suggestion(insertion: $0.takesArgument ? "\($0.name) " : $0.name, label: "\($0.name)  \($0.summary)") }
            if isFirst {
                options += AppCommand.all.compactMap { command in
                    guard let name = command.consoleName, name.hasPrefix(prefix) else { return nil }
                    return Suggestion(insertion: name, label: "\(name)  \(command.title)")
                }
            }
        }
        show(options, from: token.start)
    }

    private func suggestValues(for token: ConsoleToken, colon: Int) {
        let field = String(token.text.prefix(colon)).lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        let value = String(token.text.dropFirst(colon + 1))
        let values: [String]
        switch field {
        case "ext":
            let counts = Dictionary(grouping: session.allFolderContents.filter { !$0.isDirectory && !$0.url.pathExtension.isEmpty },
                                    by: { $0.url.pathExtension.lowercased() }).mapValues(\.count)
            values = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map(\.key)
        case "type": values = FileQuery.Kind.allCases.map(\.rawValue)
        case "tag": values = FileQuery.colorNames + ["any", "none"]
        case "size": values = [">1mb", ">5mb", ">20mb", "<500kb", "1mb..5mb"]
        case "date": values = ["today", "yesterday", "week", "month", "<7d", ">30d"]
        default: values = []
        }
        // Tras una coma se completa solo el último valor.
        let parts = value.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        let last = (parts.last ?? "").lowercased()
        let head = String(token.text.prefix(colon + 1)) + parts.dropLast().map { $0 + "," }.joined()
        let used = Set(parts.dropLast().map { $0.lowercased() })
        show(values.filter { $0.hasPrefix(last) && !used.contains($0) }
            .map { Suggestion(insertion: head + $0, label: $0) }, from: token.start)
    }

    private func suggestArgument(for action: String, arguments: [ConsoleToken]) {
        let start = arguments[0].start
        let typed = arguments.map(\.text).joined(separator: " ")
        func plain(_ values: [String]) {
            show(values.filter { $0.hasPrefix(typed.lowercased()) }.map { Suggestion(insertion: $0, label: $0) }, from: start)
        }
        switch action {
        case "tag": plain(FileQuery.colorNames + ["none"])
        case "sort": plain(SortOrder.allCases.map(\.rawValue))
        case "rename":
            show(RenameTemplate.placeholders.map { Suggestion(insertion: ConsoleLexer.escape(typed) + $0, label: $0) }, from: start)
        case "mv", "cp", "cd": suggestFolders(typed, start: start, includesOther: action != "cd")
        default: suggestions = []
        }
    }

    private func suggestFolders(_ typed: String, start: String.Index, includesOther: Bool) {
        let slash = typed.lastIndex(of: "/")
        let parentText = slash.map { String(typed[...$0]) } ?? ""
        let prefix = slash.map { String(typed[typed.index(after: $0)...]) } ?? typed
        let base = session.currentFolderURL
        let offersOther = includesOther && slash == nil && "other".hasPrefix(prefix) && otherFolder() != nil
        let line = text

        folderLookup = Task { [weak self] in
            let names = await Task.detached { Self.folders(in: parentText, prefix: prefix, base: base) }.value
            guard let self, !Task.isCancelled, self.text == line, self.highlighted == nil else { return }
            var options = offersOther ? [Suggestion(insertion: "other", label: "other  Otro panel")] : []
            options += names.map { Suggestion(insertion: ConsoleLexer.escape(parentText + $0) + "/", label: $0) }
            self.show(options, from: start)
        }
    }

    nonisolated private static func folders(in parent: String, prefix: String, base: URL?) -> [String] {
        let expanded = (parent as NSString).expandingTildeInPath
        let folder: URL
        if expanded.hasPrefix("/") {
            folder = URL(fileURLWithPath: expanded, isDirectory: true)
        } else if let base {
            folder = base.appendingPathComponent(expanded, isDirectory: true)
        } else {
            return []
        }
        let options: FileManager.DirectoryEnumerationOptions = prefix.hasPrefix(".") ? [] : [.skipsHiddenFiles]
        let contents = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: options)) ?? []
        return contents
            .filter { prefix.isEmpty || $0.lastPathComponent.range(of: prefix, options: [.anchored, .caseInsensitive, .diacriticInsensitive]) != nil }
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
            .map(\.lastPathComponent)
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }
}
