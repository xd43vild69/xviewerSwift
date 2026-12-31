import Foundation

// Lenguaje de la consola: `consulta | acción | acción`.
// Aquí solo se interpreta texto; no se toca el disco ni la interfaz.

// MARK: - Tokens

struct ConsoleToken: Equatable {
    /// Texto ya sin comillas ni escapes.
    var text = ""
    /// Posición en `text` de los primeros dos puntos escritos sin comillas (`campo:valor`).
    var colon: Int?
    /// Empezó con comilla: es texto literal, nunca un comando, un campo ni una negación.
    var isLiteral = false
    /// Desde dónde reemplazar el token en la línea original al autocompletar.
    var start: String.Index
}

enum ConsoleLexer {
    /// Separa la línea por `|` y cada tramo por espacios, respetando comillas y `\`.
    static func segments(_ line: String) -> [[ConsoleToken]] {
        var result: [[ConsoleToken]] = [[]]
        var token: ConsoleToken?
        var quote: Character?
        var isEscaped = false

        func finish() {
            if let done = token { result[result.count - 1].append(done) }
            token = nil
        }

        for index in line.indices {
            let character = line[index]
            if isEscaped {
                token?.text.append(character)
                isEscaped = false
            } else if let open = quote {
                if character == open { quote = nil } else { token?.text.append(character) }
            } else if character == "|" {
                finish()
                result.append([])
            } else if character.isWhitespace {
                finish()
            } else {
                if token == nil {
                    token = ConsoleToken(isLiteral: character == "\"" || character == "'", start: index)
                    if token?.isLiteral == true { quote = character; continue }
                }
                switch character {
                case "\\": isEscaped = true
                // Un apóstrofo dentro de una palabra (d'or) no abre comillas.
                case "\"": quote = character
                case ":":
                    if let current = token, current.colon == nil { token?.colon = current.text.count }
                    token?.text.append(character)
                default: token?.text.append(character)
                }
            }
        }
        finish()
        return result
    }

    /// Deja un valor listo para insertarlo en la línea como un solo token.
    static func escape(_ value: String) -> String {
        var result = ""
        for character in value {
            if character.isWhitespace || "\\\"|".contains(character) { result.append("\\") }
            result.append(character)
        }
        return result
    }
}

struct ConsoleError: Error, Equatable {
    let message: String
    init(_ message: String) { self.message = message }
}

// MARK: - Consulta

/// Filtro sobre los elementos de una carpeta. Todos los términos deben cumplirse.
struct FileQuery: Equatable {
    enum Kind: String, CaseIterable {
        case image, video, audio, folder, raw, other

        static func from(_ text: String) -> Kind? {
            switch text.lowercased() {
            case "image", "img", "imagen": return .image
            case "video", "vid": return .video
            case "audio": return .audio
            case "folder", "dir", "carpeta": return .folder
            case "raw": return .raw
            case "other", "otro": return .other
            default: return nil
            }
        }
    }

    enum Predicate: Equatable {
        case name(String)
        case ext(Set<String>)
        case kind(Set<Kind>)
        /// `nil` dentro del conjunto significa "sin color".
        case tag(Set<FinderColor?>)
        case size(ClosedRange<Double>)
        case date(Range<Date>)
    }

    struct Term: Equatable {
        let isNegated: Bool
        let predicate: Predicate
    }

    static let fields = ["name", "ext", "type", "tag", "size", "date"]
    private static let rawExtensions: Set<String> = ["cr2", "cr3", "nef", "arw", "raf", "dng", "orf", "rw2"]

    var terms: [Term] = []

    /// La consulta pide carpetas de forma explícita. Si no, las acciones solo tocan archivos.
    var includesFolders: Bool {
        terms.contains { term in
            if case .kind(let kinds) = term.predicate { return !term.isNegated && kinds.contains(.folder) }
            return false
        }
    }

    func matches(_ item: FileItem) -> Bool {
        terms.allSatisfy { Self.matches(item, $0.predicate) != $0.isNegated }
    }

    static func kind(of item: FileItem) -> Kind {
        if item.isDirectory { return .folder }
        if item.isImage { return .image }
        if item.isVideo { return .video }
        if item.isAudio { return .audio }
        return rawExtensions.contains(item.url.pathExtension.lowercased()) ? .raw : .other
    }

    private static func matches(_ item: FileItem, _ predicate: Predicate) -> Bool {
        switch predicate {
        case .name(let pattern):
            if pattern.contains("*") || pattern.contains("?") {
                return fnmatch(pattern, item.name, FNM_CASEFOLD) == 0
            }
            return item.name.localizedStandardContains(pattern)
        case .ext(let extensions):
            return !item.isDirectory && extensions.contains(item.url.pathExtension.lowercased())
        case .kind(let kinds): return kinds.contains(kind(of: item))
        case .tag(let colors): return colors.contains(item.tagColor)
        case .size(let range): return !item.isDirectory && range.contains(Double(item.fileSize))
        case .date(let range): return range.contains(item.creationDate)
        }
    }

    // MARK: Interpretación

    static func term(from token: ConsoleToken, now: Date = Date()) throws -> Term {
        var text = token.text
        var colon = token.colon
        var isNegated = false
        if !token.isLiteral, text.count > 1, text.hasPrefix("-") {
            isNegated = true
            text.removeFirst()
            colon = colon.map { $0 - 1 }
        }
        guard !token.isLiteral, let colon, colon > 0 else {
            return Term(isNegated: isNegated, predicate: .name(text))
        }

        let field = String(text.prefix(colon)).lowercased()
        let value = String(text.dropFirst(colon + 1))
        guard fields.contains(field) else {
            throw ConsoleError("No existe el campo “\(field)”. Hay: \(fields.joined(separator: ", "))")
        }
        guard !value.isEmpty else { throw ConsoleError("Falta el valor de \(field):") }
        return Term(isNegated: isNegated, predicate: try predicate(field, value, now: now))
    }

    private static func predicate(_ field: String, _ value: String, now: Date) throws -> Predicate {
        let options = value.split(separator: ",").map(String.init)
        switch field {
        case "ext":
            return .ext(Set(options.map { $0.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".*")) }))
        case "type":
            return .kind(Set(try options.map { option in
                guard let kind = Kind.from(option) else {
                    throw ConsoleError("Tipo desconocido “\(option)”. Hay: \(Kind.allCases.map(\.rawValue).joined(separator: ", "))")
                }
                return kind
            }))
        case "tag":
            var colors: Set<FinderColor?> = []
            for option in options {
                if option.lowercased() == "any" {
                    FinderColor.allCases.forEach { colors.insert($0) }
                } else {
                    colors.insert(try color(option))
                }
            }
            return .tag(colors)
        case "size": return .size(try sizeRange(value))
        case "date": return .date(try dateRange(value, now: now))
        default: return .name(value)
        }
    }

    /// Color de etiqueta, o `nil` para "none".
    static func color(_ text: String) throws -> FinderColor? {
        if ["none", "ninguno", "clear"].contains(text.lowercased()) { return nil }
        guard let color = FinderColor.from(tagString: text) else {
            throw ConsoleError("Color desconocido “\(text)”. Hay: \(colorNames.joined(separator: ", ")), none")
        }
        return color
    }

    static let colorNames = ["red", "orange", "yellow", "green", "blue", "purple", "gray"]

    /// Separa `>=5mb` en operador y valor.
    private static func comparison(_ text: String) -> (op: String, value: String) {
        for op in [">=", "<=", ">", "<"] where text.hasPrefix(op) {
            return (op, String(text.dropFirst(op.count)))
        }
        return ("", text)
    }

    private static func bounds(_ text: String) -> (String, String)? {
        guard let dots = text.range(of: "..") else { return nil }
        return (String(text[..<dots.lowerBound]), String(text[dots.upperBound...]))
    }

    private static func sizeRange(_ text: String) throws -> ClosedRange<Double> {
        let limit = Double.greatestFiniteMagnitude
        if let (from, to) = bounds(text) {
            let low = try bytes(from), high = try bytes(to)
            guard low <= high else { throw ConsoleError("El rango de tamaño está invertido") }
            return low...high
        }
        let (op, value) = comparison(text)
        let amount = try bytes(value)
        switch op {
        case ">": return amount.nextUp...limit
        case ">=": return amount...limit
        case "<": return 0...max(0, amount.nextDown)
        case "<=": return 0...amount
        default: throw ConsoleError("Usa size:>5mb, size:<200kb o size:1mb..5mb")
        }
    }

    private static func bytes(_ text: String) throws -> Double {
        let lower = text.lowercased().replacingOccurrences(of: ",", with: ".")
        let number = lower.prefix { $0.isNumber || $0 == "." }
        let units: [String: Double] = ["": 1, "b": 1, "k": 1e3, "kb": 1e3, "m": 1e6, "mb": 1e6, "g": 1e9, "gb": 1e9]
        guard let amount = Double(number), let unit = units[String(lower.dropFirst(number.count))] else {
            throw ConsoleError("Tamaño no válido “\(text)”. Ejemplo: 5mb")
        }
        return amount * unit
    }

    private static func dateRange(_ text: String, now: Date) throws -> Range<Date> {
        if let (from, to) = bounds(text) {
            let low = try day(from, now: now), high = try day(to, now: now)
            guard low.lowerBound < high.upperBound else { throw ConsoleError("El rango de fechas está invertido") }
            return low.lowerBound..<high.upperBound
        }
        let (op, value) = comparison(text)
        if !op.isEmpty, let start = age(value, now: now) {
            // `<7d` es "de hace menos de 7 días".
            return op.hasPrefix("<") ? start..<Date.distantFuture : Date.distantPast..<start
        }
        let period = try day(value, now: now)
        switch op {
        case ">": return period.upperBound..<Date.distantFuture
        case ">=": return period.lowerBound..<Date.distantFuture
        case "<": return Date.distantPast..<period.lowerBound
        case "<=": return Date.distantPast..<period.upperBound
        default: return period
        }
    }

    /// `7d`, `12h` o `2w` contados hacia atrás desde ahora.
    private static func age(_ text: String, now: Date) -> Date? {
        let seconds: [Character: Double] = ["h": 3_600, "d": 86_400, "w": 604_800]
        guard let unit = text.lowercased().last, let scale = seconds[unit], let amount = Double(text.dropLast()) else { return nil }
        return now.addingTimeInterval(-amount * scale)
    }

    /// Periodo que nombra el texto: un día, un mes (`2026-12`) o una palabra como `today`.
    private static func day(_ text: String, now: Date) throws -> Range<Date> {
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)
        func shift(_ days: Int) -> Date { calendar.date(byAdding: .day, value: days, to: today) ?? today }

        switch text.lowercased() {
        case "today", "hoy": return today..<shift(1)
        case "yesterday", "ayer": return shift(-1)..<today
        case "week", "semana": return shift(-6)..<shift(1)
        case "month", "mes": return shift(-29)..<shift(1)
        default: break
        }

        let rawParts = text.split(separator: "-", omittingEmptySubsequences: false)
        let parts = rawParts.compactMap { Int($0) }
        if parts.count == rawParts.count, (2...3).contains(parts.count), parts[0] >= 1970 {
            var components = DateComponents(year: parts[0], month: parts[1], day: parts.count == 3 ? parts[2] : 1)
            components.calendar = calendar
            if components.isValidDate, let start = calendar.date(from: components),
               let end = calendar.date(byAdding: parts.count == 3 ? .day : .month, value: 1, to: start) {
                return start..<end
            }
        }
        throw ConsoleError("Fecha no válida “\(text)”. Ejemplos: today, <7d, 2026-12-24")
    }
}

// MARK: - Acciones

enum ConsoleAction: Equatable {
    case move(String)
    case copy(String)
    case tag(FinderColor?)
    case rename(String)
    case trash
    case select
    case compare
    case open
    case sort(SortOrder)
    case changeFolder(String)
    case makeFolder(String)

    struct Spec {
        let name: String
        let usage: String
        let summary: String
        let takesArgument: Bool
    }

    static let specs: [Spec] = [
        Spec(name: "mv", usage: "mv carpeta", summary: "Mover", takesArgument: true),
        Spec(name: "cp", usage: "cp carpeta", summary: "Copiar", takesArgument: true),
        Spec(name: "tag", usage: "tag red", summary: "Etiquetar con un color", takesArgument: true),
        Spec(name: "rename", usage: "rename foto_{n:3}", summary: "Renombrar en lote", takesArgument: true),
        Spec(name: "trash", usage: "trash", summary: "Enviar a la papelera", takesArgument: false),
        Spec(name: "select", usage: "select", summary: "Seleccionar", takesArgument: false),
        Spec(name: "compare", usage: "compare", summary: "Comparar dos imágenes", takesArgument: false),
        Spec(name: "open", usage: "open", summary: "Abrir en el visor", takesArgument: false),
        Spec(name: "sort", usage: "sort date", summary: "Ordenar", takesArgument: true),
        Spec(name: "cd", usage: "cd carpeta", summary: "Ir a una carpeta", takesArgument: true),
        Spec(name: "mkdir", usage: "mkdir nombre", summary: "Crear carpeta", takesArgument: true)
    ]

    static func spec(named name: String) -> Spec? {
        specs.first { $0.name == name.lowercased() }
    }

    static func parse(_ tokens: [ConsoleToken]) throws -> ConsoleAction {
        guard let head = tokens.first else { throw ConsoleError("Falta la acción después de |") }
        guard !head.isLiteral, let spec = spec(named: head.text) else {
            throw ConsoleError("Acción desconocida “\(head.text)”. Hay: \(specs.map(\.name).joined(separator: ", "))")
        }
        // Un nombre con espacios sin comillas también vale.
        let argument = tokens.dropFirst().map(\.text).joined(separator: " ")
        if spec.takesArgument && argument.isEmpty { throw ConsoleError("Uso: \(spec.usage)") }
        if !spec.takesArgument && !argument.isEmpty { throw ConsoleError("\(spec.name) no lleva nada después") }

        switch spec.name {
        case "mv": return .move(argument)
        case "cp": return .copy(argument)
        case "tag": return .tag(try FileQuery.color(argument))
        case "rename":
            try RenameTemplate.validate(argument)
            return .rename(argument)
        case "trash": return .trash
        case "select": return .select
        case "compare": return .compare
        case "open": return .open
        case "sort":
            guard let order = SortOrder(rawValue: argument.lowercased()) else {
                throw ConsoleError("Uso: sort name, sort date o sort size")
            }
            return .sort(order)
        case "cd": return .changeFolder(argument)
        default:
            guard !argument.contains("/"), !argument.contains(":"), argument != ".", argument != ".." else {
                throw ConsoleError("El nombre de la carpeta no puede llevar / ni :")
            }
            return .makeFolder(argument)
        }
    }

    /// Cambia o abre archivos: lo que venga después ya no encontraría los originales.
    var mustBeLast: Bool {
        switch self {
        case .move, .copy, .rename, .trash, .compare, .open, .changeFolder, .makeFolder: return true
        case .tag, .select, .sort: return false
        }
    }

    /// No actúa sobre archivos, así que no tiene sentido detrás de una consulta.
    var isStandalone: Bool {
        switch self {
        case .changeFolder, .makeFolder: return true
        default: return false
        }
    }
}

// MARK: - Programa

/// Resultado de interpretar una línea. Aunque haya error conserva los términos válidos,
/// para que el filtro en vivo no parpadee mientras se escribe.
struct ConsoleProgram: Equatable {
    var query: FileQuery?
    var actions: [ConsoleAction] = []
    /// Comando de la app sin argumentos (`undo`, `split`...).
    var command: String?
    var error: String?

    var isEmpty: Bool { query == nil && actions.isEmpty && command == nil && error == nil }

    static func parse(_ line: String, commands: Set<String> = [], now: Date = Date()) -> ConsoleProgram {
        var program = ConsoleProgram()
        var segments = ConsoleLexer.segments(line)
        guard !(segments.count == 1 && segments[0].isEmpty) else { return program }

        let first = segments[0]
        if segments.count == 1, first.count == 1, !first[0].isLiteral, commands.contains(first[0].text.lowercased()) {
            program.command = first[0].text.lowercased()
            return program
        }

        if !startsWithAction(first) {
            segments.removeFirst()
            var query = FileQuery()
            for token in first {
                do {
                    query.terms.append(try FileQuery.term(from: token, now: now))
                } catch {
                    program.error = program.error ?? (error as? ConsoleError)?.message
                }
            }
            if !query.terms.isEmpty { program.query = query }
        }

        for (index, segment) in segments.enumerated() {
            do {
                let action = try ConsoleAction.parse(segment)
                if action.isStandalone && (program.query != nil || segments.count > 1) {
                    throw ConsoleError("\(segment[0].text) va solo, sin consulta ni otras acciones")
                }
                if action.mustBeLast && index < segments.count - 1 {
                    throw ConsoleError("\(segment[0].text) debe ser la última acción")
                }
                program.actions.append(action)
            } catch {
                program.error = program.error ?? (error as? ConsoleError)?.message
            }
        }
        return program
    }

    /// Sin consulta, la acción se aplica a la selección. Las que no llevan argumento
    /// solo cuentan si van solas: `open sea` busca esas palabras.
    private static func startsWithAction(_ tokens: [ConsoleToken]) -> Bool {
        guard let head = tokens.first, !head.isLiteral, let spec = ConsoleAction.spec(named: head.text) else { return false }
        return spec.takesArgument || tokens.count == 1
    }
}

// MARK: - Renombrado

/// Plantilla de nombres: `{name}`, `{n}`, `{n:3}`, `{date}`. La extensión se conserva siempre.
enum RenameTemplate {
    static let placeholders = ["{name}", "{n}", "{n:3}", "{date}"]

    static func validate(_ template: String) throws {
        _ = try render(template, name: "x", index: 1, date: Date())
    }

    /// Falla si dos archivos acabarían con el mismo nombre o si el nombre ya lo usa otro.
    static func moves(for items: [FileItem], template: String, existing: [FileItem]) throws -> [(URL, URL)] {
        var used = Set<String>()
        let renamed = Set(items.map(\.url))
        let taken = Set(existing.filter { !renamed.contains($0.url) }.map { $0.name.lowercased() })

        return try items.enumerated().map { index, item in
            let ext = item.isDirectory ? "" : item.url.pathExtension
            let base = ext.isEmpty ? item.url.lastPathComponent : item.url.deletingPathExtension().lastPathComponent
            let rendered = try render(template, name: base, index: index + 1, date: item.creationDate)
            let name = ext.isEmpty ? rendered : "\(rendered).\(ext)"
            guard used.insert(name.lowercased()).inserted else {
                throw ConsoleError("Varios archivos se llamarían “\(name)”. Agrega {n} o {name}")
            }
            guard !taken.contains(name.lowercased()) else { throw ConsoleError("Ya existe “\(name)”") }
            return (item.url, item.url.deletingLastPathComponent().appendingPathComponent(name))
        }
    }

    private static let dateFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    private static func render(_ template: String, name: String, index: Int, date: Date) throws -> String {
        var result = ""
        var rest = Substring(template)
        while let open = rest.firstIndex(of: "{") {
            result += rest[..<open]
            guard let close = rest[open...].firstIndex(of: "}") else { throw ConsoleError("Falta cerrar } en la plantilla") }
            let key = rest[rest.index(after: open)..<close].lowercased()
            switch key {
            case "name": result += name
            case "date": result += dateFormatter.string(from: date)
            case "n": result += String(index)
            default:
                guard key.hasPrefix("n:"), let width = Int(key.dropFirst(2)), (1...9).contains(width) else {
                    throw ConsoleError("No existe {\(key)}. Hay: \(placeholders.joined(separator: " "))")
                }
                let digits = String(index)
                result += String(repeating: "0", count: max(0, width - digits.count)) + digits
            }
            rest = rest[rest.index(after: close)...]
        }
        result += rest
        guard !result.contains("/"), !result.contains(":"), !result.hasPrefix(".") else {
            throw ConsoleError("El nombre no puede llevar / ni : ni empezar con punto")
        }
        return result
    }
}
