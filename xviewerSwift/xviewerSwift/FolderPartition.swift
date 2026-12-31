import Foundation

/// Reparte las fotos de una carpeta en subcarpetas `Nombre_1`, `Nombre_2`...
///
/// Lee la carpeta del disco, no la cuadrícula: un filtro o los archivos ocultos dejarían fotos fuera.
enum FolderPartition {
    static let filesPerFolder = 100
    static let rawExtensions: Set<String> = ["cr2", "raf"]

    struct Result {
        var moved: [MovedItem] = []
        var folders: [URL] = []
        var photoCount = 0
        var failures = 0
    }

    /// Archivos agrupados por foto y ordenados por nombre. Una foto es todo lo que comparte nombre:
    /// el JPEG con su CR2 o RAF, o un RAW solo.
    static func photos(in files: [URL], imageExtensions: Set<String>) -> [[URL]] {
        let accepted = imageExtensions.union(rawExtensions)
        let photos = Dictionary(grouping: files.filter { accepted.contains($0.pathExtension.lowercased()) }) {
            $0.deletingPathExtension().lastPathComponent.lowercased()
        }
        return photos
            .sorted {
                let order = $0.key.localizedStandardCompare($1.key)
                return order == .orderedSame ? $0.key < $1.key : order == .orderedAscending
            }
            .map { $0.value.sorted { $0.lastPathComponent < $1.lastPathComponent } }
    }

    /// Grupos de hasta `filesPerFolder` archivos. Una foto nunca se parte: si no cabe, pasa al siguiente.
    static func blocks(of photos: [[URL]]) -> [[[URL]]] {
        var blocks: [[[URL]]] = []
        var count = 0
        for photo in photos {
            if blocks.isEmpty || count + photo.count > filesPerFolder {
                blocks.append([])
                count = 0
            }
            blocks[blocks.count - 1].append(photo)
            count += photo.count
        }
        return blocks
    }

    /// `progress` recibe carpetas terminadas, total y el nombre de la última.
    static func run(in folder: URL, imageExtensions: Set<String>, isCancelled: () -> Bool,
                    progress: (Int, Int, String) -> Void) throws -> Result {
        let fm = FileManager.default
        let files = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory != true }
        let photos = photos(in: files, imageExtensions: imageExtensions)
        let blocks = blocks(of: photos)

        var result = Result()
        var number = 1
        for (index, block) in blocks.enumerated() {
            if isCancelled() { break }
            var destination: URL
            repeat {
                destination = folder.appendingPathComponent("\(folder.lastPathComponent)_\(number)", isDirectory: true)
                number += 1
            } while fm.fileExists(atPath: destination.path)

            do {
                try fm.createDirectory(at: destination, withIntermediateDirectories: false)
            } catch {
                // Lo ya repartido se devuelve igual, para que se pueda deshacer.
                result.failures += blocks[index...].reduce(0) { $0 + $1.count }
                break
            }
            result.folders.append(destination)

            for photo in block {
                if let moved = move(photo, to: destination) {
                    result.moved += moved
                    result.photoCount += 1
                } else {
                    result.failures += 1
                }
            }
            progress(index + 1, blocks.count, destination.lastPathComponent)
        }
        return result
    }

    /// Mueve todos los archivos de la foto o ninguno: el JPEG y su RAW nunca quedan separados.
    private static func move(_ photo: [URL], to folder: URL) -> [MovedItem]? {
        var moved: [MovedItem] = []
        for source in photo {
            let destination = folder.appendingPathComponent(source.lastPathComponent)
            do {
                try FileManager.default.moveItem(at: source, to: destination)
                moved.append(MovedItem(from: source, to: destination))
            } catch {
                print("Error moving \(source.lastPathComponent): \(error)")
                for item in moved { try? FileManager.default.moveItem(at: item.to, to: item.from) }
                return nil
            }
        }
        return moved
    }
}

/// Los archivos que forman una foto y se mueven juntos: el JPEG con su CR2 o RAF y su PSD.
enum PhotoGroup {
    static let extensions: Set<String> = ["jpg", "jpeg", "psd", "cr2", "raf"]

    /// El archivo indicado primero y después sus acompañantes. Otros formatos van solos.
    static func files(of url: URL) -> [URL] {
        guard extensions.contains(url.pathExtension.lowercased()) else { return [url] }
        let folder = url.deletingLastPathComponent()
        let base = url.deletingPathExtension().lastPathComponent.lowercased()
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let others = names.sorted()
            .map { folder.appendingPathComponent($0) }
            .filter {
                $0.lastPathComponent != url.lastPathComponent
                    && extensions.contains($0.pathExtension.lowercased())
                    && $0.deletingPathExtension().lastPathComponent.lowercased() == base
            }
        return [url] + others
    }

    /// Mueve todos o ninguno. Si algún nombre ya existe en el destino, todos reciben el mismo sufijo.
    static func move(_ files: [URL], to folder: URL) throws -> [MovedItem] {
        let fm = FileManager.default
        func destinations(_ suffix: String) -> [URL] {
            files.map {
                folder.appendingPathComponent($0.deletingPathExtension().lastPathComponent + suffix)
                    .appendingPathExtension($0.pathExtension)
            }
        }
        var targets = destinations("")
        var number = 1
        while targets.contains(where: { fm.fileExists(atPath: $0.path) }) {
            targets = destinations("_\(number)")
            number += 1
        }
        var moved: [MovedItem] = []
        do {
            for (source, target) in zip(files, targets) {
                try fm.moveItem(at: source, to: target)
                moved.append(MovedItem(from: source, to: target))
            }
        } catch {
            for item in moved { try? fm.moveItem(at: item.to, to: item.from) }
            throw error
        }
        return moved
    }
}
