import SwiftUI

// MARK: - AppSettings
@MainActor
class AppSettings: ObservableObject {
    static let shared = AppSettings()
    
    @AppStorage("favoritesBookmarkData") private var favoritesBookmarkData: Data = Data()
    
    @Published var favoritesURL: URL? = nil
    
    init() {
        loadFavoritesURL()
    }
    
    private func loadFavoritesURL() {
        guard !favoritesBookmarkData.isEmpty else { return }
        var isStale = false
        do {
            let url = try URL(resolvingBookmarkData: favoritesBookmarkData, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &isStale)
            favoritesURL = url
        } catch {
            print("Failed to resolve favorites bookmark: \(error)")
            favoritesURL = nil
        }
    }
    
    func setFavoritesURL(_ url: URL) {
        do {
            let isAccessed = url.startAccessingSecurityScopedResource()
            defer { if isAccessed { url.stopAccessingSecurityScopedResource() } }
            
            let data = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            favoritesBookmarkData = data
            favoritesURL = url
        } catch {
            print("Failed to create bookmark for favorites: \(error)")
        }
    }
}

// MARK: - SettingsView
struct SettingsView: View {
    @Environment(\.presentationMode) var presentationMode
    @ObservedObject var settings = AppSettings.shared
    
    var body: some View {
        VStack(spacing: 0) {
            // Header
            HStack {
                Text("Settings")
                    .font(.headline)
                Spacer()
                Button {
                    presentationMode.wrappedValue.dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                        .imageScale(.large)
                }
                .buttonStyle(PlainButtonStyle())
            }
            .padding()
            .background(Color(NSColor.windowBackgroundColor))
            
            Divider()
            
            TabView {
                generalSettings
                    .tabItem {
                        Label("General", systemImage: "gearshape")
                    }
                
                shortcutsSettings
                    .tabItem {
                        Label("Shortcuts", systemImage: "keyboard")
                    }
            }
            .padding(20)
        }
        .frame(width: 550, height: 450)
    }
    
    private var generalSettings: some View {
        Form {
            LabeledContent {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(settings.favoritesURL?.path ?? "None Selected")
                            .foregroundColor(settings.favoritesURL == nil ? .secondary : .primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 250, alignment: .leading)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .background(Color(NSColor.controlBackgroundColor))
                            .cornerRadius(4)
                            .overlay(
                                RoundedRectangle(cornerRadius: 4)
                                    .stroke(Color(NSColor.separatorColor), lineWidth: 1)
                            )
                            .help(settings.favoritesURL?.path ?? "None Selected")
                        
                        Button("Choose...") {
                            selectFavoritesFolder()
                        }
                    }
                    
                    Text("Files marked as favorites will be moved to this folder.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } label: {
                Text("Favorites Path:")
            }
        }
    }
    
    private var shortcutsSettings: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                Group {
                    Text("General & File Operations").font(.headline).foregroundColor(.secondary)
                    ShortcutRow(action: "Select Folder", key: "Cmd + O")
                    ShortcutRow(action: "Select All Items", key: "Cmd + A")
                    ShortcutRow(action: "Select All (Items & Folders)", key: "Cmd + Control + A")
                    ShortcutRow(action: "Copy Item", key: "Cmd + C")
                    ShortcutRow(action: "Paste Item", key: "Cmd + V")
                    ShortcutRow(action: "Move Item", key: "Cmd + Shift + V / Cmd + Option + V")
                    ShortcutRow(action: "Copy Instead of Move (Drag)", key: "Hold Option while dropping")
                    ShortcutRow(action: "Delete Item", key: "Backspace / Delete / Cmd + Backspace")
                    ShortcutRow(action: "Undo Last Action", key: "Cmd + Z")
                    ShortcutRow(action: "Create New Folder", key: "Cmd + Shift + N")
                    ShortcutRow(action: "Rename Item", key: "Cmd + Return / F2 (Single Pane)")
                    ShortcutRow(action: "Filter", key: "Cmd + F / F3")
                    ShortcutRow(action: "Duplicate Selection", key: "Cmd + D")
                    ShortcutRow(action: "File Properties", key: "Cmd + I")
                    ShortcutRow(action: "Context Menu", key: "Cmd + /")
                    ShortcutRow(action: "Mount SMB Server", key: "Cmd + K")
                    ShortcutRow(action: "Reload Folder", key: "Cmd + R")
                }

                Divider().padding(.vertical, 8)

                Group {
                    Text("Navigation").font(.headline).foregroundColor(.secondary)
                    ShortcutRow(action: "Navigate Grid", key: "Arrow Keys")
                    ShortcutRow(action: "Multi-Select", key: "Shift + Arrow Keys")
                    ShortcutRow(action: "Select Range", key: "Shift + Click")
                    ShortcutRow(action: "Add / Remove from Selection", key: "Cmd + Click")
                    ShortcutRow(action: "Open Selected", key: "Enter / Space / Cmd + Down")
                    ShortcutRow(action: "Navigate Up Folder", key: "Cmd + Up")
                    ShortcutRow(action: "Navigate Back", key: "Cmd + [ / Cmd + Left")
                    ShortcutRow(action: "Navigate Forward", key: "Cmd + ] / Cmd + Right")
                    ShortcutRow(action: "Go to Path", key: "Cmd + Shift + G")
                    ShortcutRow(action: "Jump to First Item", key: "Cmd + Shift + Up")
                    ShortcutRow(action: "Jump to Last Item", key: "Cmd + Shift + Down")
                    ShortcutRow(action: "Jump to Item by Name", key: "Type the start of the name")
                }

                Divider().padding(.vertical, 8)

                Group {
                    Text("Tabs").font(.headline).foregroundColor(.secondary)
                    ShortcutRow(action: "New Tab", key: "Cmd + T")
                    ShortcutRow(action: "Close Tab", key: "Cmd + W")
                    ShortcutRow(action: "Next Tab", key: "Control + Tab / Cmd + Shift + ]")
                    ShortcutRow(action: "Previous Tab", key: "Control + Shift + Tab / Cmd + Shift + [")
                }

                Divider().padding(.vertical, 8)

                Group {
                    Text("Split View").font(.headline).foregroundColor(.secondary)
                    ShortcutRow(action: "Toggle Split View", key: "Cmd + S")
                    ShortcutRow(action: "Switch Active Pane", key: "Tab")
                    ShortcutRow(action: "Copy to Other Pane", key: "F1")
                    ShortcutRow(action: "Move to Other Pane", key: "F2")
                    ShortcutRow(action: "Move to Left / Right Pane", key: "Option + Left / Right")
                    ShortcutRow(action: "Copy to Left / Right Pane", key: "Cmd + Option + Left / Right")
                    ShortcutRow(action: "Select Tabs for Split Merge", key: "Cmd + Click (2 tabs), then \"Split\"")
                }

                Divider().padding(.vertical, 8)

                Group {
                    Text("Full-Screen Image Viewer").font(.headline).foregroundColor(.secondary)
                    ShortcutRow(action: "Close Viewer", key: "Esc / Cmd + W / Space (Images)")
                    ShortcutRow(action: "Toggle UI", key: "Tab")
                    ShortcutRow(action: "Previous/Next Image", key: "Arrow Keys")
                    ShortcutRow(action: "Copy to Favorites", key: "Cmd + M")
                    ShortcutRow(action: "Copy to Other Pane (Split View)", key: "F1")
                    ShortcutRow(action: "Invert Colors", key: "Cmd + I")
                    ShortcutRow(action: "Black & White", key: "Cmd + B")
                    ShortcutRow(action: "Flip Horizontal", key: "Cmd + H")
                    ShortcutRow(action: "Rotate Left", key: "Cmd + Left")
                    ShortcutRow(action: "Rotate Right", key: "Cmd + Right")
                    ShortcutRow(action: "Reset Rotation", key: "Delete")
                    ShortcutRow(action: "Cycle Background Color", key: "Cmd + 1")
                    ShortcutRow(action: "Crop & Straighten", key: "C")
                    ShortcutRow(action: "Copy Image", key: "Cmd + C")
                    ShortcutRow(action: "Open in Photoshop", key: "Cmd + O")
                    ShortcutRow(action: "Show Generation Metadata", key: "Option + I")
                    ShortcutRow(action: "Copy Prompt", key: "F3")
                }

                Divider().padding(.vertical, 8)

                Group {
                    Text("Video (in the full-screen viewer)").font(.headline).foregroundColor(.secondary)
                    Group {
                        ShortcutRow(action: "Play / Pause", key: "Space")
                        ShortcutRow(action: "Reverse / Pause / Forward (repeat = faster)", key: "J / K / L")
                        ShortcutRow(action: "Mark In / Out", key: "I / O")
                        ShortcutRow(action: "Clear Marks", key: "X")
                        ShortcutRow(action: "Export Marked Range (Lossless)", key: "E")
                        ShortcutRow(action: "Export Marked Range (Re-encoded)", key: "Shift + E")
                    }
                    Group {
                        ShortcutRow(action: "Save Frame as PNG", key: "F")
                        ShortcutRow(action: "Copy Frame", key: "Cmd + C")
                        ShortcutRow(action: "Previous / Next Frame", key: ", / .")
                        ShortcutRow(action: "Skip 2 Seconds", key: "Shift + Left / Right")
                        ShortcutRow(action: "Speed / Mute / Image Adjustments", key: "S / M / A")
                    }
                }

                Divider().padding(.vertical, 8)

                Group {
                    Text("Crop Editor (press C in the viewer)").font(.headline).foregroundColor(.secondary)
                    ShortcutRow(action: "Apply (overwrites the original)", key: "Enter")
                    ShortcutRow(action: "Cancel", key: "Esc")
                    ShortcutRow(action: "Fine Rotation ±0.1°", key: "Left / Right")
                    ShortcutRow(action: "Fine Rotation ±1°", key: "Shift + Left / Right")
                    ShortcutRow(action: "Rotate 90°", key: "Cmd + Left / Cmd + Right")
                    ShortcutRow(action: "Reset Crop & Rotation", key: "R")
                    ShortcutRow(action: "Aspect Ratio Presets", key: "1…6 (Free, Original, 1:1, 4:3, 16:9, 3:2)")
                    ShortcutRow(action: "Undo the Edit (grid view)", key: "Cmd + Z")
                }
            }
            .padding()
        }
    }
    
    private func selectFavoritesFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Select"
        panel.message = "Choose the folder where favorite files will be moved"
        
        if panel.runModal() == .OK, let url = panel.url {
            settings.setFavoritesURL(url)
        }
    }
}

struct ShortcutRow: View {
    let action: String
    let key: String
    
    var body: some View {
        HStack {
            Text(action)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .foregroundColor(.secondary)
            Text("-")
                .foregroundColor(.secondary)
            Text(key)
                .frame(maxWidth: .infinity, alignment: .leading)
                .font(.system(.body, design: .monospaced))
        }
    }
}
