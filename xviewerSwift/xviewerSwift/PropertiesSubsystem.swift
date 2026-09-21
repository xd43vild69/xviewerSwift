import SwiftUI
import CoreGraphics
import UniformTypeIdentifiers
import ImageIO

struct PropertiesView: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    
    @State private var metadataText: String = "Extracting metadata..."
    @State private var showCopiedFeedback = false
    
    @State private var searchText: String = ""
    @State private var currentMatchIndex: Int = 0
    @State private var totalMatches: Int = 0
    
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("Properties")
                    .font(.title2)
                    .fontWeight(.bold)
                // Custom search bar
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .foregroundColor(.secondary)
                    TextField("Search...", text: $searchText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 150)
                        .onChange(of: searchText) { _ in
                            currentMatchIndex = 0
                        }
                    
                    if totalMatches > 0 {
                        Text("\(currentMatchIndex + 1)/\(totalMatches)")
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .frame(width: 40, alignment: .center)
                        
                        Button(action: {
                            if currentMatchIndex > 0 {
                                currentMatchIndex -= 1
                            } else {
                                currentMatchIndex = totalMatches - 1
                            }
                        }) {
                            Image(systemName: "chevron.up")
                        }
                        .buttonStyle(.borderless)
                        
                        Button(action: {
                            if currentMatchIndex < totalMatches - 1 {
                                currentMatchIndex += 1
                            } else {
                                currentMatchIndex = 0
                            }
                        }) {
                            Image(systemName: "chevron.down")
                        }
                        .buttonStyle(.borderless)
                    }
                }
                
                Button(action: {
                    dismiss()
                }) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                        .imageScale(.large)
                }
                .buttonStyle(.plain)
            }
            
            Text(url.lastPathComponent)
                .font(.headline)
            
            SearchableTextView(
                text: metadataText,
                searchText: $searchText,
                currentMatchIndex: $currentMatchIndex,
                totalMatches: $totalMatches
            )
            .background(Color(NSColor.textBackgroundColor))
            .cornerRadius(8)
            
            HStack {
                if showCopiedFeedback {
                    Text("Copied to clipboard!")
                        .font(.caption)
                        .foregroundColor(.green)
                        .transition(.opacity)
                }
                Spacer()
                Button(action: copyToClipboard) {
                    Label("Copy Metadata", systemImage: "doc.on.doc")
                }
                .disabled(metadataText.contains("No se detectaron"))
                Button("Close") {
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 600, height: 500)
        .onAppear {
            extractMetadata()
        }
    }
    
    private func extractMetadata() {
        Task.detached(priority: .userInitiated) {
            let isAccessed = url.startAccessingSecurityScopedResource()
            defer {
                if isAccessed {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            
            guard let pngDictionary = extractPNGTextChunks(from: url) else {
                await MainActor.run {
                    self.metadataText = "No se detectaron metadatos de ComfyUI en este asset (No tEXt chunks encontrados)."
                }
                return
            }
            
            var extractedText = ""
            
            if let comfyPrompt = pngDictionary["prompt"] {
                extractedText += "--- PROMPT ---\n\(comfyPrompt)\n\n"
            }
            if let workflow = pngDictionary["workflow"] {
                extractedText += "--- WORKFLOW ---\n\(workflow)\n"
            }
            
            if extractedText.isEmpty {
                extractedText = "No se detectaron metadatos de ComfyUI en este asset (faltan claves 'prompt' o 'workflow')."
            }
            
            let finalText = extractedText
            await MainActor.run {
                self.metadataText = finalText
            }
        }
    }
    
    nonisolated private func extractPNGTextChunks(from url: URL) -> [String: String]? {
        ComfyUIMetadataParser.extractPNGTextChunks(from: url)
    }
    
    private func copyToClipboard() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(metadataText, forType: .string)
        
        withAnimation {
            showCopiedFeedback = true
        }
        
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation {
                showCopiedFeedback = false
            }
        }
    }
}

struct SearchableTextView: NSViewRepresentable {
    var text: String
    @Binding var searchText: String
    @Binding var currentMatchIndex: Int
    @Binding var totalMatches: Int
    
    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        
        if let textView = scrollView.documentView as? NSTextView {
            textView.isEditable = false
            textView.isSelectable = true
            textView.font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
            textView.textColor = NSColor.textColor
            textView.backgroundColor = .clear
            textView.textContainerInset = NSSize(width: 10, height: 10)
        }
        
        return scrollView
    }
    
    func updateNSView(_ nsView: NSScrollView, context: Context) {
        if let textView = nsView.documentView as? NSTextView {
            if textView.string != text {
                textView.string = text
            }
            
            let nsString = textView.string as NSString
            let fullRange = NSRange(location: 0, length: nsString.length)
            
            // Limpiar resaltados anteriores
            textView.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: fullRange)
            
            if searchText.isEmpty {
                DispatchQueue.main.async {
                    if self.totalMatches != 0 { self.totalMatches = 0 }
                }
                return
            }
            
            var ranges: [NSRange] = []
            var searchRange = fullRange
            
            while searchRange.location < nsString.length {
                let range = nsString.range(of: searchText, options: .caseInsensitive, range: searchRange)
                if range.location != NSNotFound {
                    ranges.append(range)
                    // Resaltado suave para todas las coincidencias
                    textView.layoutManager?.addTemporaryAttribute(.backgroundColor, value: NSColor.systemYellow.withAlphaComponent(0.3), forCharacterRange: range)
                    searchRange.location = range.location + range.length
                    searchRange.length = nsString.length - searchRange.location
                } else {
                    break
                }
            }
            
            DispatchQueue.main.async {
                if self.totalMatches != ranges.count {
                    self.totalMatches = ranges.count
                }
            }
            
            if !ranges.isEmpty {
                let safeIndex = max(0, min(currentMatchIndex, ranges.count - 1))
                let activeRange = ranges[safeIndex]
                
                // Resaltado fuerte para la coincidencia actual
                textView.layoutManager?.addTemporaryAttribute(.backgroundColor, value: NSColor.systemYellow, forCharacterRange: activeRange)
                textView.scrollRangeToVisible(activeRange)
            }
        }
    }
}

// MARK: - Modelos de Metadatos de Sampler y Generación

struct SamplerParameter: Identifiable, Equatable, Sendable {
    let id = UUID()
    let key: String
    let label: String
    let value: String
    let isBoolean: Bool
    let boolValue: Bool
}

struct SamplerNodeInfo: Equatable, Sendable {
    let nodeName: String
    let parameters: [SamplerParameter]
}

struct ImageGenerationMetadata: Equatable, Sendable {
    var sampler: SamplerNodeInfo?
    var pp13Prompt: String?
    
    var isEmpty: Bool {
        (sampler == nil || sampler?.parameters.isEmpty == true) &&
        (pp13Prompt == nil || pp13Prompt?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true)
    }
}

// MARK: - Parser de Metadatos de ComfyUI

enum ComfyUIMetadataParser {
    
    nonisolated static func extractGenerationMetadata(from url: URL) -> ImageGenerationMetadata? {
        let isAccessed = url.startAccessingSecurityScopedResource()
        defer {
            if isAccessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        
        var textDict = extractPNGTextChunks(from: url) ?? [:]
        if textDict["prompt"] == nil && textDict["workflow"] == nil {
            let ioDict = extractMetadataViaImageIO(from: url)
            textDict.merge(ioDict) { (_, new) in new }
        }
        guard !textDict.isEmpty else { return nil }
        
        let sampler = extractSamplerMetadata(from: textDict, targetNodeName: "ClownsharKSampler")
        let pp13Prompt = extractNodePromptText(from: textDict, targetNodeName: "pp13")
        
        if sampler == nil && (pp13Prompt == nil || pp13Prompt?.isEmpty == true) {
            return nil
        }
        return ImageGenerationMetadata(sampler: sampler, pp13Prompt: pp13Prompt)
    }
    
    nonisolated static func extractSamplerMetadata(from url: URL, targetNodeName: String = "ClownsharKSampler") -> SamplerNodeInfo? {
        let isAccessed = url.startAccessingSecurityScopedResource()
        defer {
            if isAccessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        
        var textDict = extractPNGTextChunks(from: url) ?? [:]
        if textDict["prompt"] == nil && textDict["workflow"] == nil {
            let ioDict = extractMetadataViaImageIO(from: url)
            textDict.merge(ioDict) { (_, new) in new }
        }
        guard !textDict.isEmpty else { return nil }
        return extractSamplerMetadata(from: textDict, targetNodeName: targetNodeName)
    }
    
    nonisolated static func extractSamplerMetadata(from textDict: [String: String], targetNodeName: String = "ClownsharKSampler") -> SamplerNodeInfo? {
        // 1. Intentar buscar en prompt JSON
        if let promptStr = textDict["prompt"] ?? textDict["Prompt"],
           let promptData = promptStr.data(using: .utf8),
           let promptJson = (try? JSONSerialization.jsonObject(with: promptData, options: [])) as? [String: Any] {
            
            // Buscar nodo por class_type o _meta.title
            for (_, nodeVal) in promptJson {
                guard let nodeDict = nodeVal as? [String: Any] else { continue }
                let classType = (nodeDict["class_type"] as? String) ?? ""
                let metaTitle = ((nodeDict["_meta"] as? [String: Any])?["title"] as? String) ?? ""
                
                if matchesNodeName(classType, target: targetNodeName) ||
                   matchesNodeName(metaTitle, target: targetNodeName) {
                    let displayName = metaTitle.isEmpty ? classType : metaTitle
                    let inputs = (nodeDict["inputs"] as? [String: Any]) ?? [:]
                    return parseParameters(from: inputs, nodeName: displayName)
                }
            }
            
            // 2. Si no se encontró directo en prompt, buscar en workflow JSON para mapear el ID al prompt
            if let workflowStr = textDict["workflow"] ?? textDict["Workflow"],
               let workflowData = workflowStr.data(using: .utf8),
               let workflowJson = (try? JSONSerialization.jsonObject(with: workflowData, options: [])) as? [String: Any],
               let nodes = workflowJson["nodes"] as? [[String: Any]] {
                
                for node in nodes {
                    let type = (node["type"] as? String) ?? ""
                    let title = (node["title"] as? String) ?? ""
                    if matchesNodeName(type, target: targetNodeName) ||
                       matchesNodeName(title, target: targetNodeName) {
                        let displayName = title.isEmpty ? type : title
                        if let id = node["id"] {
                            let idStr = "\(id)"
                            if let promptNode = promptJson[idStr] as? [String: Any],
                               let inputs = promptNode["inputs"] as? [String: Any] {
                                return parseParameters(from: inputs, nodeName: displayName)
                            }
                        }
                    }
                }
            }
        }
        
        // 3. Fallback: Si no hay prompt pero hay workflow con widgets_values
        if let workflowStr = textDict["workflow"] ?? textDict["Workflow"],
           let workflowData = workflowStr.data(using: .utf8),
           let workflowJson = (try? JSONSerialization.jsonObject(with: workflowData, options: [])) as? [String: Any],
           let nodes = workflowJson["nodes"] as? [[String: Any]] {
            for node in nodes {
                let type = (node["type"] as? String) ?? ""
                let title = (node["title"] as? String) ?? ""
                if matchesNodeName(type, target: targetNodeName) ||
                   matchesNodeName(title, target: targetNodeName) {
                    let displayName = title.isEmpty ? type : title
                    if let widgetsValues = node["widgets_values"] as? [String: Any] {
                        return parseParameters(from: widgetsValues, nodeName: displayName)
                    } else if let widgetsValuesArray = node["widgets_values"] as? [Any] {
                        var dict: [String: Any] = [:]
                        let keys = [
                            "eta", "sampler_name", "scheduler", "steps", "steps_to_run",
                            "denoise", "cfg", "seed", "control after generate",
                            "sampler_mode", "bongmath"
                        ]
                        for (i, val) in widgetsValuesArray.enumerated() {
                            if i < keys.count {
                                dict[keys[i]] = val
                            }
                        }
                        if !dict.isEmpty {
                            return parseParameters(from: dict, nodeName: displayName)
                        }
                    }
                }
            }
        }
        
        return nil
    }
    
    nonisolated static func extractNodePromptText(from textDict: [String: String], targetNodeName: String = "pp13") -> String? {
        // 1. Buscar en prompt JSON
        if let promptStr = textDict["prompt"] ?? textDict["Prompt"],
           let promptData = promptStr.data(using: .utf8),
           let promptJson = (try? JSONSerialization.jsonObject(with: promptData, options: [])) as? [String: Any] {
            
            // Buscar por class_type o _meta.title
            for (_, nodeVal) in promptJson {
                guard let nodeDict = nodeVal as? [String: Any] else { continue }
                let classType = (nodeDict["class_type"] as? String) ?? ""
                let metaTitle = ((nodeDict["_meta"] as? [String: Any])?["title"] as? String) ?? ""
                
                if matchesNodeName(classType, target: targetNodeName) ||
                   matchesNodeName(metaTitle, target: targetNodeName) {
                    if let text = extractTextFromInputs(nodeDict["inputs"] as? [String: Any]) {
                        return text
                    }
                }
            }
            
            // Buscar en workflow JSON para mapear id al prompt
            if let workflowStr = textDict["workflow"] ?? textDict["Workflow"],
               let workflowData = workflowStr.data(using: .utf8),
               let workflowJson = (try? JSONSerialization.jsonObject(with: workflowData, options: [])) as? [String: Any],
               let nodes = workflowJson["nodes"] as? [[String: Any]] {
                
                for node in nodes {
                    let type = (node["type"] as? String) ?? ""
                    let title = (node["title"] as? String) ?? ""
                    if matchesNodeName(type, target: targetNodeName) ||
                       matchesNodeName(title, target: targetNodeName) {
                        if let id = node["id"] {
                            let idStr = "\(id)"
                            if let promptNode = promptJson[idStr] as? [String: Any],
                               let text = extractTextFromInputs(promptNode["inputs"] as? [String: Any]) {
                                return text
                            }
                        }
                        if let text = extractTextFromWidgetsValues(node["widgets_values"]) {
                            return text
                        }
                    }
                }
            }
        }
        
        // 2. Si no hay prompt, buscar directo en workflow
        if let workflowStr = textDict["workflow"] ?? textDict["Workflow"],
           let workflowData = workflowStr.data(using: .utf8),
           let workflowJson = (try? JSONSerialization.jsonObject(with: workflowData, options: [])) as? [String: Any],
           let nodes = workflowJson["nodes"] as? [[String: Any]] {
            for node in nodes {
                let type = (node["type"] as? String) ?? ""
                let title = (node["title"] as? String) ?? ""
                if matchesNodeName(type, target: targetNodeName) ||
                   matchesNodeName(title, target: targetNodeName) {
                    if let text = extractTextFromWidgetsValues(node["widgets_values"]) {
                        return text
                    }
                }
            }
        }
        
        return nil
    }
    
    private static func extractTextFromInputs(_ inputs: [String: Any]?) -> String? {
        guard let inputs = inputs else { return nil }
        let candidateKeys = ["text", "prompt", "value", "string", "text_positive", "positive"]
        for key in candidateKeys {
            if let str = inputs[key] as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return str.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        for (_, val) in inputs {
            if let str = val as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return str.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }
        return nil
    }
    
    private static func extractTextFromWidgetsValues(_ wv: Any?) -> String? {
        if let arr = wv as? [Any] {
            for item in arr {
                if let str = item as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return str.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        } else if let dict = wv as? [String: Any] {
            return extractTextFromInputs(dict)
        } else if let str = wv as? String, !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return str.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nil
    }
    
    nonisolated private static func matchesNodeName(_ candidate: String, target: String) -> Bool {
        guard !candidate.isEmpty else { return false }
        if candidate.localizedCaseInsensitiveContains(target) { return true }
        let c1 = candidate.lowercased().filter { $0.isLetter || $0.isNumber }
        let c2 = target.lowercased().filter { $0.isLetter || $0.isNumber }
        if c1.contains(c2) || c2.contains(c1) { return true }
        if target.lowercased().contains("clownshark") && c1.contains("clownshark") { return true }
        if target.lowercased().contains("pp13") && c1.contains("pp13") { return true }
        return false
    }
    
    nonisolated private static func parseParameters(from inputs: [String: Any], nodeName: String) -> SamplerNodeInfo {
        var params: [SamplerParameter] = []
        
        for (key, val) in inputs {
            // Descartar conexiones de grafo de ComfyUI: tuplas [node_id, slot_index]
            if let arr = val as? [Any], arr.count == 2 {
                if (arr[0] is String || arr[0] is NSNumber) && arr[1] is NSNumber {
                    continue
                }
            }
            if val is [String: Any] {
                continue
            }
            
            var isBool = false
            var boolVal = false
            var displayVal = ""
            
            if let num = val as? NSNumber {
                if CFGetTypeID(num as CFTypeRef) == CFBooleanGetTypeID() {
                    isBool = true
                    boolVal = num.boolValue
                    displayVal = num.boolValue ? "true" : "false"
                } else {
                    let lower = key.lowercased()
                    if lower == "eta" || lower == "denoise" || lower == "cfg" {
                        displayVal = String(format: "%.2f", num.doubleValue)
                    } else if floor(num.doubleValue) == num.doubleValue {
                        displayVal = String(num.int64Value)
                    } else {
                        displayVal = String(format: "%g", num.doubleValue)
                    }
                }
            } else if let str = val as? String {
                displayVal = str
            } else {
                displayVal = "\(val)"
            }
            
            var label = key
            if key == "control_after_generate" {
                label = "control after generate"
            }
            
            params.append(SamplerParameter(
                key: key,
                label: label,
                value: displayVal,
                isBoolean: isBool,
                boolValue: boolVal
            ))
        }
        
        let preferredKeys = [
            "eta",
            "sampler_name",
            "scheduler",
            "steps",
            "steps_to_run",
            "denoise",
            "cfg",
            "seed",
            "control after generate",
            "control_after_generate",
            "sampler_mode",
            "bongmath"
        ]
        
        params.sort { p1, p2 in
            let idx1 = preferredKeys.firstIndex(where: {
                $0.caseInsensitiveCompare(p1.key) == .orderedSame || $0.caseInsensitiveCompare(p1.label) == .orderedSame
            }) ?? (preferredKeys.count + 100)
            
            let idx2 = preferredKeys.firstIndex(where: {
                $0.caseInsensitiveCompare(p2.key) == .orderedSame || $0.caseInsensitiveCompare(p2.label) == .orderedSame
            }) ?? (preferredKeys.count + 100)
            
            if idx1 != idx2 {
                return idx1 < idx2
            }
            return p1.label.localizedCaseInsensitiveCompare(p2.label) == .orderedAscending
        }
        
        return SamplerNodeInfo(nodeName: nodeName, parameters: params)
    }
    
    nonisolated static func extractPNGTextChunks(from url: URL) -> [String: String]? {
        guard let fileHandle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fileHandle.close() }
        
        do {
            let signature = try fileHandle.read(upToCount: 8)
            let expectedSignature = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
            guard signature == expectedSignature else { return nil }
            
            var textDict: [String: String] = [:]
            
            while true {
                guard let lengthData = try fileHandle.read(upToCount: 4), lengthData.count == 4 else { break }
                let length = Int(UInt32(bigEndian: lengthData.withUnsafeBytes { $0.load(as: UInt32.self) }))
                
                guard let typeData = try fileHandle.read(upToCount: 4), typeData.count == 4 else { break }
                let type = String(data: typeData, encoding: .ascii)
                
                if type == "tEXt" {
                    if let chunkData = try fileHandle.read(upToCount: length) {
                        if let nullIndex = chunkData.firstIndex(of: 0) {
                            let keywordData = chunkData[0..<nullIndex]
                            let textData = chunkData[(nullIndex + 1)...]
                            if let keyword = String(data: keywordData, encoding: .isoLatin1),
                               let text = String(data: textData, encoding: .utf8) ?? String(data: textData, encoding: .isoLatin1) {
                                textDict[keyword] = text
                            }
                        }
                    }
                } else if type == "iTXt" {
                    if let chunkData = try fileHandle.read(upToCount: length) {
                        if let null1 = chunkData.firstIndex(of: 0),
                           let keyword = String(data: chunkData[0..<null1], encoding: .isoLatin1) {
                            var offset = null1 + 1
                            if offset + 2 <= chunkData.count {
                                let compFlag = chunkData[offset]
                                offset += 2 // saltar compFlag y compMethod
                                if let null2 = chunkData[offset...].firstIndex(of: 0) {
                                    offset = null2 + 1 // saltar lang tag
                                    if let null3 = chunkData[offset...].firstIndex(of: 0) {
                                        offset = null3 + 1 // saltar translated keyword
                                        let textData = chunkData[offset...]
                                        if compFlag == 0 {
                                            if let text = String(data: textData, encoding: .utf8) {
                                                textDict[keyword] = text
                                            }
                                        } else {
                                            if let decompressed = try? (textData as NSData).decompressed(using: .zlib) as Data,
                                               let text = String(data: decompressed, encoding: .utf8) {
                                                textDict[keyword] = text
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                } else if type == "IEND" {
                    break
                } else {
                    try fileHandle.seek(toOffset: try fileHandle.offset() + UInt64(length))
                }
                
                try fileHandle.seek(toOffset: try fileHandle.offset() + 4) // CRC
            }
            return textDict.isEmpty ? nil : textDict
        } catch {
            return nil
        }
    }
    
    nonisolated static func extractMetadataViaImageIO(from url: URL) -> [String: String] {
        var result: [String: String] = [:]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any] else {
            return result
        }
        
        if let png = props["{PNG}"] as? [String: Any] {
            for (k, v) in png {
                if let s = v as? String { result[k] = s }
            }
        }
        if let exif = props["{Exif}"] as? [String: Any], let comment = exif["UserComment"] as? String {
            result["prompt"] = comment
        }
        if let tiff = props["{TIFF}"] as? [String: Any], let desc = tiff["ImageDescription"] as? String {
            if result["prompt"] == nil { result["prompt"] = desc }
        }
        return result
    }
    
    nonisolated static func formatMetadataSummary(_ info: SamplerNodeInfo) -> String {
        var lines: [String] = ["Node: \(info.nodeName)"]
        for p in info.parameters {
            lines.append("\(p.label): \(p.value)")
        }
        return lines.joined(separator: "\n")
    }
    
    nonisolated static func formatFullSummary(metadata: ImageGenerationMetadata) -> String {
        var parts: [String] = []
        if let prompt = metadata.pp13Prompt, !prompt.isEmpty {
            parts.append("Prompt (pp13):\n\(prompt)")
        }
        if let sampler = metadata.sampler, !sampler.parameters.isEmpty {
            parts.append(formatMetadataSummary(sampler))
        }
        return parts.joined(separator: "\n\n")
    }
}

// MARK: - Vista HUD de Metadatos de ClownsharKSampler & pp13

struct ClownsharkSamplerHUDView: View {
    let url: URL
    let onClose: () -> Void
    
    @State private var metadata: ImageGenerationMetadata? = nil
    @State private var isLoading: Bool = true
    @State private var showCopiedAlert: Bool = false
    @State private var copiedItemKey: String? = nil
    @State private var copiedPromptAlert: Bool = false
    
    private var headerTitle: String {
        if let meta = metadata {
            if meta.sampler != nil && meta.pp13Prompt != nil {
                return "ClownsharKSampler & pp13"
            } else if meta.sampler != nil {
                return meta.sampler?.nodeName ?? "ClownsharKSampler"
            } else if meta.pp13Prompt != nil {
                return "Prompt (pp13)"
            }
        }
        return "ClownsharKSampler"
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Cabecera
            HStack(spacing: 8) {
                Image(systemName: "slider.horizontal.3")
                    .foregroundColor(Color(red: 0.45, green: 0.75, blue: 0.88))
                    .font(.system(size: 14, weight: .bold))
                
                Text(headerTitle)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundColor(.white)
                    .lineLimit(1)
                
                Spacer()
                
                if let meta = metadata, !meta.isEmpty {
                    Button(action: copyAll) {
                        HStack(spacing: 4) {
                            Image(systemName: showCopiedAlert ? "checkmark" : "doc.on.doc")
                                .font(.system(size: 11))
                            Text(showCopiedAlert ? "Copiado" : "Copiar todo")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundColor(showCopiedAlert ? .green : Color(white: 0.8))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.12))
                        .cornerRadius(6)
                    }
                    .buttonStyle(.plain)
                    .help("Copiar prompt y parámetros al portapapeles")
                }
                
                Text("⌥I")
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundColor(Color(white: 0.6))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.white.opacity(0.08))
                    .cornerRadius(4)
                
                Button(action: onClose) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(Color(white: 0.6))
                        .font(.system(size: 15))
                }
                .buttonStyle(.plain)
                .help("Cerrar (⌥I)")
            }
            .padding(.bottom, 2)
            
            Divider()
                .background(Color.white.opacity(0.2))
            
            // Contenido
            if isLoading {
                HStack {
                    Spacer()
                    ProgressView()
                        .controlSize(.small)
                        .padding(.vertical, 12)
                    Spacer()
                }
            } else if let meta = metadata, !meta.isEmpty {
                ScrollView(.vertical, showsIndicators: true) {
                    VStack(alignment: .leading, spacing: 10) {
                        // Sección Prompt pp13
                        if let prompt = meta.pp13Prompt, !prompt.isEmpty {
                            VStack(alignment: .leading, spacing: 6) {
                                HStack(spacing: 6) {
                                    Image(systemName: "text.quote")
                                        .font(.system(size: 11, weight: .bold))
                                        .foregroundColor(Color(red: 0.95, green: 0.75, blue: 0.35))
                                    
                                    Text("pp13 (Prompt)")
                                        .font(.system(size: 11.5, weight: .bold))
                                        .foregroundColor(Color(white: 0.9))
                                    
                                    Spacer()
                                    
                                    Button(action: { copyPrompt(prompt) }) {
                                        HStack(spacing: 3) {
                                            Image(systemName: copiedPromptAlert ? "checkmark" : "doc.on.doc")
                                                .font(.system(size: 9))
                                            Text(copiedPromptAlert ? "Copiado" : "Copiar prompt")
                                                .font(.system(size: 9.5, weight: .medium))
                                        }
                                        .foregroundColor(copiedPromptAlert ? .green : Color(white: 0.8))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.white.opacity(0.12))
                                        .cornerRadius(4)
                                    }
                                    .buttonStyle(.plain)
                                    .help("Copiar solo el texto del prompt")
                                }
                                
                                Text(prompt)
                                    .font(.system(size: 11.5, weight: .regular))
                                    .foregroundColor(.white)
                                    .lineSpacing(2.5)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(8)
                                    .background(
                                        RoundedRectangle(cornerRadius: 8)
                                            .fill(copiedPromptAlert ? Color.green.opacity(0.2) : Color(white: 0.14))
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8)
                                            .stroke(Color.white.opacity(0.12), lineWidth: 0.8)
                                    )
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        copyPrompt(prompt)
                                    }
                                    .help("Clic para copiar el prompt")
                            }
                        }
                        
                        // Sección ClownsharKSampler
                        if let sampler = meta.sampler, !sampler.parameters.isEmpty {
                            VStack(alignment: .leading, spacing: 5) {
                                if meta.pp13Prompt != nil {
                                    HStack(spacing: 5) {
                                        Image(systemName: "slider.horizontal.2")
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundColor(Color(red: 0.45, green: 0.75, blue: 0.88))
                                        Text(sampler.nodeName)
                                            .font(.system(size: 11.5, weight: .bold))
                                            .foregroundColor(Color(white: 0.85))
                                    }
                                    .padding(.top, 4)
                                }
                                
                                ForEach(sampler.parameters) { param in
                                    parameterRow(param)
                                }
                            }
                        }
                    }
                    .padding(.trailing, 2)
                }
                .frame(maxHeight: 480)
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                        .foregroundColor(.yellow)
                    Text("No se detectaron metadatos de ClownsharKSampler ni pp13 en esta imagen.")
                        .font(.system(size: 12))
                        .foregroundColor(Color(white: 0.85))
                }
                .padding(.vertical, 8)
            }
        }
        .padding(12)
        .frame(width: 350)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Color.black.opacity(0.85))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(Color.white.opacity(0.18), lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(0.6), radius: 12, x: 0, y: 6)
        .contentShape(Rectangle())
        .onTapGesture { }
        .task(id: url) {
            loadMetadata()
        }
    }
    
    @ViewBuilder
    private func parameterRow(_ param: SamplerParameter) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "arrowtriangle.backward.fill")
                .font(.system(size: 7))
                .foregroundColor(Color(white: 0.4))
            
            Text(param.label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundColor(Color(white: 0.78))
                .lineLimit(1)
            
            Spacer()
            
            if param.isBoolean {
                HStack(spacing: 6) {
                    Text(param.value)
                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white)
                    
                    Circle()
                        .fill(param.boolValue ? Color(red: 0.45, green: 0.75, blue: 0.88) : Color.gray.opacity(0.5))
                        .frame(width: 14, height: 14)
                        .overlay(
                            Circle().stroke(Color.white.opacity(0.4), lineWidth: 1)
                        )
                }
            } else {
                Text(param.value)
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white)
                    .lineLimit(1)
                
                Image(systemName: "arrowtriangle.forward.fill")
                    .font(.system(size: 7))
                    .foregroundColor(Color(white: 0.4))
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7)
                .fill(copiedItemKey == param.key ? Color.green.opacity(0.25) : Color(white: 0.17))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7)
                .stroke(Color.white.opacity(0.12), lineWidth: 0.8)
        )
        .contentShape(Rectangle())
        .onTapGesture {
            copySingleValue(param)
        }
        .help("Clic para copiar '\(param.value)'")
    }
    
    private func loadMetadata() {
        isLoading = true
        let targetURL = url
        Task.detached(priority: .userInitiated) {
            let meta = ComfyUIMetadataParser.extractGenerationMetadata(from: targetURL)
            await MainActor.run {
                guard self.url == targetURL else { return }
                self.metadata = meta
                self.isLoading = false
            }
        }
    }
    
    private func copyAll() {
        guard let meta = metadata, !meta.isEmpty else { return }
        let summary = ComfyUIMetadataParser.formatFullSummary(metadata: meta)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(summary, forType: .string)
        withAnimation { showCopiedAlert = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            withAnimation { showCopiedAlert = false }
        }
    }
    
    private func copyPrompt(_ prompt: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(prompt, forType: .string)
        withAnimation { copiedPromptAlert = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            withAnimation { copiedPromptAlert = false }
        }
    }
    
    private func copySingleValue(_ param: SamplerParameter) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(param.value, forType: .string)
        withAnimation { copiedItemKey = param.key }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
            withAnimation {
                if copiedItemKey == param.key {
                    copiedItemKey = nil
                }
            }
        }
    }
}
