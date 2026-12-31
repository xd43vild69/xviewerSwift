import AppKit

/// Combinación de teclas de un comando.
struct KeyChord: Equatable {
    enum Key: Equatable {
        case character(String)
        /// Tecla física, para las que no producen un carácter.
        case code(UInt16)
    }

    static let relevantModifiers: NSEvent.ModifierFlags = [.command, .shift, .option, .control]

    let key: Key
    let modifiers: NSEvent.ModifierFlags

    init(_ character: String, _ modifiers: NSEvent.ModifierFlags = []) {
        key = .character(character)
        self.modifiers = modifiers
    }

    init(code: UInt16, _ modifiers: NSEvent.ModifierFlags = []) {
        key = .code(code)
        self.modifiers = modifiers
    }

    func matches(_ event: NSEvent) -> Bool {
        let pressed = event.modifierFlags.intersection(Self.relevantModifiers)
        switch key {
        case .code(let code):
            return event.keyCode == code && pressed == modifiers
        case .character(let character):
            guard event.charactersIgnoringModifiers?.lowercased() == character else { return false }
            // Los símbolos pueden necesitar ⇧ según el teclado (en español, "/" es ⇧7).
            let isLetter = character.rangeOfCharacter(from: .letters) != nil
            return isLetter ? pressed == modifiers : pressed.subtracting(.shift) == modifiers.subtracting(.shift)
        }
    }

    private static let keyNames: [UInt16: String] = [
        36: "Return", 76: "Enter", 48: "Tab", 49: "Space", 51: "Backspace", 117: "Delete", 53: "Esc",
        122: "F1", 120: "F2", 99: "F3", 100: "F8", 101: "F9", 123: "Left", 124: "Right", 125: "Down", 126: "Up", 33: "[", 30: "]"
    ]

    var label: String {
        var parts: [String] = []
        if modifiers.contains(.control) { parts.append("Control") }
        if modifiers.contains(.command) { parts.append("Cmd") }
        if modifiers.contains(.option) { parts.append("Option") }
        if modifiers.contains(.shift) { parts.append("Shift") }
        switch key {
        case .character(let character): parts.append(character.uppercased())
        case .code(let code): parts.append(Self.keyNames[code] ?? "\(code)")
        }
        return parts.joined(separator: " + ")
    }
}

enum CommandID: String, CaseIterable {
    case console, clearConsole
    case openFolder, selectAll, selectAllWithFolders, copy, paste, pasteMove, delete, undo, newFolder, newFolderWithSelection
    case rename, filter, toggleFilter, duplicate, properties, contextMenu, mountServer, reload, compare
    case sortByName, sortByDate, sortBySize, toggleOtherFiles, toggleList, clearMemory, settings
    case krita, lightroom, photoshop, compositor, finder, terminal
    case moveUp, moveDown, moveLeft, moveRight, open, parentFolder, back, forward, goToPath, first, last
    case toggleSplit, switchPane, swapPanes, copyToOther, moveToOtherOrRename
    case moveToLeft, moveToRight, copyToLeft, copyToRight, compareAcross
}

/// Un comando de la cuadrícula. El teclado, la consola, el menú contextual y la lista de atajos
/// de Ajustes salen de aquí; `WorkspaceView.perform` lo ejecuta.
struct AppCommand {
    enum Section: String {
        case general = "General & File Operations"
        case navigation = "Navigation"
        case split = "Split View"
    }

    let id: CommandID
    let title: String
    let section: Section
    /// Nombre para escribirlo en la consola; `nil` si solo tiene sentido con el teclado.
    var consoleName: String?
    var chords: [KeyChord] = []
    var needsSplit = false
    /// Mantener la tecla presionada lo repite.
    var repeats = false
    /// Funciona aunque el foco esté en un campo de texto.
    var worksWhileTyping = false

    var shortcutLabel: String { chords.map(\.label).joined(separator: " / ") }

    static let all: [AppCommand] = [
        AppCommand(id: .console, title: "Command Console", section: .general,
                   chords: [KeyChord(":"), KeyChord("p", [.command, .shift])]),
        AppCommand(id: .clearConsole, title: "Clear Console Filter", section: .general, chords: [KeyChord(code: 53)]),
        AppCommand(id: .openFolder, title: "Select Folder", section: .general,
                   chords: [KeyChord("o", .command)], worksWhileTyping: true),
        AppCommand(id: .selectAll, title: "Select All Items", section: .general, consoleName: "all",
                   chords: [KeyChord("a", .command)]),
        AppCommand(id: .selectAllWithFolders, title: "Select All (Items & Folders)", section: .general,
                   chords: [KeyChord("a", [.command, .control])]),
        AppCommand(id: .copy, title: "Copy Item", section: .general, consoleName: "clip", chords: [KeyChord("c", .command)]),
        AppCommand(id: .paste, title: "Paste Item", section: .general, consoleName: "paste", chords: [KeyChord("v", .command)]),
        AppCommand(id: .pasteMove, title: "Move Item", section: .general,
                   chords: [KeyChord("v", [.command, .shift]), KeyChord("v", [.command, .option])]),
        AppCommand(id: .delete, title: "Delete Item", section: .general,
                   chords: [KeyChord(code: 51), KeyChord(code: 117), KeyChord(code: 51, .command), KeyChord(code: 117, .command)]),
        AppCommand(id: .undo, title: "Undo Last Action", section: .general, consoleName: "undo",
                   chords: [KeyChord("z", .command)], repeats: true),
        AppCommand(id: .newFolder, title: "Create New Folder", section: .general, chords: [KeyChord("n", [.command, .shift])]),
        AppCommand(id: .newFolderWithSelection, title: "New Folder with Selection", section: .general, consoleName: "group"),
        AppCommand(id: .rename, title: "Rename Item", section: .general,
                   chords: [KeyChord(code: 36, .command), KeyChord(code: 76, .command)]),
        AppCommand(id: .filter, title: "Filter", section: .general, chords: [KeyChord("f", .command)]),
        AppCommand(id: .toggleFilter, title: "Toggle Filter", section: .general, chords: [KeyChord(code: 99)], worksWhileTyping: true),
        AppCommand(id: .duplicate, title: "Duplicate Selection", section: .general, consoleName: "dup",
                   chords: [KeyChord("d", .command)]),
        AppCommand(id: .properties, title: "File Properties", section: .general, consoleName: "props",
                   chords: [KeyChord("i", .command)]),
        AppCommand(id: .contextMenu, title: "Context Menu", section: .general, chords: [KeyChord("/", .command)]),
        AppCommand(id: .mountServer, title: "Mount SMB Server", section: .general, consoleName: "mount",
                   chords: [KeyChord("k", .command)]),
        AppCommand(id: .reload, title: "Reload Folder", section: .general, consoleName: "reload", chords: [KeyChord("r", .command)]),
        AppCommand(id: .compare, title: "Compare", section: .general),
        AppCommand(id: .sortByName, title: "Sort by Name", section: .general),
        AppCommand(id: .sortByDate, title: "Sort by Date", section: .general),
        AppCommand(id: .sortBySize, title: "Sort by Size", section: .general),
        AppCommand(id: .toggleOtherFiles, title: "Show / Hide Other Files", section: .general, consoleName: "others"),
        AppCommand(id: .toggleList, title: "List / Grid View", section: .general, consoleName: "list",
                   chords: [KeyChord("l", .command)], worksWhileTyping: true),
        AppCommand(id: .clearMemory, title: "Clear Memory & Undo History", section: .general),
        AppCommand(id: .settings, title: "Settings", section: .general, consoleName: "settings"),
        AppCommand(id: .krita, title: "Open with Krita", section: .general, consoleName: "krita"),
        AppCommand(id: .lightroom, title: "Open with Lightroom", section: .general, consoleName: "lightroom"),
        AppCommand(id: .photoshop, title: "Open with Photoshop", section: .general, consoleName: "photoshop",
                   chords: [KeyChord(code: 100)]),
        AppCommand(id: .compositor, title: "Open with Compositor", section: .general, consoleName: "compositor",
                   chords: [KeyChord(code: 101)]),
        AppCommand(id: .finder, title: "Find in Finder", section: .general, consoleName: "finder"),
        AppCommand(id: .terminal, title: "Abrir Terminal aquí", section: .general, consoleName: "term"),

        AppCommand(id: .moveUp, title: "Select Above", section: .navigation,
                   chords: [KeyChord(code: 126), KeyChord(code: 126, .shift)], repeats: true),
        AppCommand(id: .moveDown, title: "Select Below", section: .navigation,
                   chords: [KeyChord(code: 125), KeyChord(code: 125, .shift)], repeats: true),
        AppCommand(id: .moveLeft, title: "Select Previous", section: .navigation,
                   chords: [KeyChord(code: 123), KeyChord(code: 123, .shift)], repeats: true),
        AppCommand(id: .moveRight, title: "Select Next", section: .navigation,
                   chords: [KeyChord(code: 124), KeyChord(code: 124, .shift)], repeats: true),
        AppCommand(id: .open, title: "Open Selected", section: .navigation,
                   chords: [KeyChord(code: 36), KeyChord(code: 76), KeyChord(code: 49), KeyChord(code: 125, .command)]),
        AppCommand(id: .parentFolder, title: "Navigate Up Folder", section: .navigation, consoleName: "up",
                   chords: [KeyChord(code: 126, .command)], repeats: true),
        AppCommand(id: .back, title: "Navigate Back", section: .navigation, consoleName: "back",
                   chords: [KeyChord(code: 33, .command), KeyChord(code: 123, .command)], repeats: true),
        AppCommand(id: .forward, title: "Navigate Forward", section: .navigation, consoleName: "fwd",
                   chords: [KeyChord(code: 30, .command), KeyChord(code: 124, .command)], repeats: true),
        AppCommand(id: .goToPath, title: "Go to Path", section: .navigation, chords: [KeyChord("g", [.command, .shift])]),
        AppCommand(id: .first, title: "Jump to First Item", section: .navigation, consoleName: "first",
                   chords: [KeyChord(code: 126, [.command, .shift])]),
        AppCommand(id: .last, title: "Jump to Last Item", section: .navigation, consoleName: "last",
                   chords: [KeyChord(code: 125, [.command, .shift])]),

        AppCommand(id: .toggleSplit, title: "Toggle Split View", section: .split, consoleName: "split",
                   chords: [KeyChord("s", .command)], worksWhileTyping: true),
        AppCommand(id: .switchPane, title: "Switch Active Pane", section: .split, chords: [KeyChord(code: 48)], needsSplit: true),
        AppCommand(id: .swapPanes, title: "Swap Panes", section: .split, consoleName: "swap", needsSplit: true),
        AppCommand(id: .copyToOther, title: "Copy to Other Pane", section: .split, chords: [KeyChord(code: 122)], needsSplit: true),
        AppCommand(id: .moveToOtherOrRename, title: "Move to Other Pane (Single Pane: Rename)", section: .split,
                   chords: [KeyChord(code: 120)]),
        AppCommand(id: .moveToLeft, title: "Move to Left Pane", section: .split,
                   chords: [KeyChord(code: 123, .option)], needsSplit: true),
        AppCommand(id: .moveToRight, title: "Move to Right Pane", section: .split,
                   chords: [KeyChord(code: 124, .option)], needsSplit: true),
        AppCommand(id: .copyToLeft, title: "Copy to Left Pane", section: .split,
                   chords: [KeyChord(code: 123, [.command, .option])], needsSplit: true),
        AppCommand(id: .copyToRight, title: "Copy to Right Pane", section: .split,
                   chords: [KeyChord(code: 124, [.command, .option])], needsSplit: true),
        AppCommand(id: .compareAcross, title: "Compare (Left vs Right)", section: .split, needsSplit: true)
    ]

    static let consoleNames = Set(all.compactMap(\.consoleName))

    static func matching(_ event: NSEvent) -> AppCommand? {
        all.first { command in command.chords.contains { $0.matches(event) } }
    }

    static func named(_ name: String) -> AppCommand? {
        all.first { $0.consoleName == name }
    }

    /// Los que tienen atajo, para la lista de Ajustes.
    static func shortcuts(in section: Section) -> [AppCommand] {
        all.filter { $0.section == section && !$0.chords.isEmpty }
    }
}
