# xviewerSwift

**xviewerSwift** is a modern, lightweight, and fast image viewer and file manager built natively for macOS using SwiftUI. Designed for efficiency and seamless navigation, xviewerSwift provides a rich set of features that combine the power of a dedicated file manager with an intuitive image browsing experience.

## Features

### 🖼 Core Image Viewing
- **Responsive Grid View:** Browse thumbnails and folders in a fast, dynamic grid layout that adapts to your window size.
- **Full-Screen Viewer:** Double-click or press Space/Enter to launch a distraction-free, full-screen image viewer.
- **Adaptive Downsampling (OOM Prevention):** Full-screen image loading dynamically downsamples large high-resolution images to the screen's native resolution, resulting in up to a **93% memory reduction** (e.g., 288MB to 19MB) to prevent Out-Of-Memory crashes.
- **Fast EXIF Thumbnail Extraction for SMB/Remote Volumes:** For remote files (SMB/CIFS), the app prioritizes reading only the embedded EXIF thumbnail (~30KB) instead of pulling and decoding the full file over the network, dramatically speeding up preview times over network drives.
- **GIF Lazy Frame Evaluation:** Animated GIF playback extracts and decodes frames lazily (capping at a max of 30 frames by default), saving up to **70% of decoding memory** with cooperative task cancellation support.
- **Zoom Limit & Rotation:** Maximum zoom magnification limited to a clean 3x to preserve downsampled image preview quality. Includes image rotation for quick orientation review.
- **Quick Filters:** Apply basic, non-destructive filters on the fly. Use `Cmd + B` for Black & White (Grayscale) and `Cmd + I` for Color Inversion.
- **Security-Scoped Resource Loading:** Full integration with security-scoped resource locks to guarantee continuous, warning-free access to network-mounted shares and external drives.

### 📁 Advanced File Management
- **Favorites & RAW Workflow:**
  - **Quick Favorites (`Cmd + M`):** While in Full-Screen view, instantly copy the current image to a designated Favorites folder.
  - **Smart RAW Pairing:** When saving a favorite, the app automatically detects and copies any associated RAW file (e.g., `.cr2`, `.nef`, `.arw`) to keep your pairs intact.
  - **Global Settings:** Easily configure the destination path for your favorites via a sleek, native settings modal accessible from the sidebar.
- **Toggle Visibility of All File Types:** A toolbar button toggles showing or hiding non-image files in folder listings (listed and not previewed for speed), displaying a count badge of all hidden non-image items when filtered.
- **Safe Deletion (Recycle Bin Integration):** Deleting files (`Cmd + Backspace` or `Delete`) prompts for user confirmation and moves items to the native macOS Trash directory (recycling files) instead of permanent deletion.
- **File Operations Progress:** Dynamic state management and visual progress overlays during file movements and copies.
- **Bulk & Single Renaming:** Easily rename single files (by pressing `F2`) or batch-rename multiple images sequentially with custom prefixes via the context menu.
- **Native Drag & Drop:** Seamlessly drag and drop files to move them into other folders within the grid or directly into pinned sidebar locations. 
- **Intelligent Collision Handling:** File movements and favorites copying handle naming conflicts automatically (appending suffixes like `_1` to images and their paired RAWs) without disrupting your workflow.
- **Create & Move:** Create new folders and move items using standard system dialogs.
- **Clipboard Support:** Copy (`Cmd + C`) and Paste (`Cmd + V`) selected items smoothly across directories.
- **Undo / Redo History:** Safely revert or re-apply file operations (like move, rename, delete) with native user notifications and standard keyboard shortcuts (`Cmd + Z` / `Cmd + Shift + Z`).
- **Context Menus:** Comprehensive right-click context menus for lightning-fast access to all file operations and selections.

### 🪟 Dual Pane (Split View)
- **Side-by-Side Browsing:** Press `Cmd + S` or use the toolbar button to activate a dual-pane layout for simultaneous, independent browsing of two folders.
- **Quick Transfer:** Move files instantly between the active and inactive pane using `Option + Left/Right Arrow` shortcuts. The destination pane refreshes automatically.
- **Smart Focus:** Click anywhere or press `Tab` to seamlessly switch focus between the left and right panels.
- **Cross-Pane Comparison:** Select images and use the compare functionality to visually evaluate them side-by-side across active panes, perfect for culling similar shots.

### 🧭 Navigation & Organization
- **F3 Interactive Filter Bar:** Toggled via `F3`, providing a quick, powerful inline filter in the global toolbar.
  - **Independent Pane Filters:** Supports filtering files and folders (case-insensitive substring match) independently for the Left and Right panes.
  - **Persisted Query State:** The filter remains established and visible even when focus changes, files are selected, or the user clicks on files.
  - **Mutually Exclusive Focus Modes:**
    - *Writing State:* Focused text field bypasses global keyboard shortcuts so you can type and use text selection/editing keys normally.
    - *Reading State:* Pressing `Escape`, `Enter`, `Tab`, or clicking on the pane resigns focus from the filter text field, immediately returning the app to navigation mode (arrow keys, space bar, jump-to-char) on the filtered list.
  - **Reset Actions:** Pressing `F3` again or clicking the "X" button clears the query and resets the filter bar.
- **Smart Sidebar:**
  - **Sources:** Quick access to standard directories like Home, Downloads, and Pictures.
  - **Bookmarks:** Pin your favorite or frequently accessed folders for immediate access.
  - **Recents:** Automatically tracks and dynamically sorts recently visited folders based on frequency of use.
- **Flexible Sorting:** Sort folder contents by Name, Date, or Size.
- **History Navigation:** Back and forward support to instantly jump between previously visited directories.
- **Dynamic Window Titles:** The application window title updates automatically to reflect your current folder and context.
- **Deep Keyboard Integration:**
  - Navigate grids and menus instantly using **Arrow keys**.
  - Jump directly to the first or last image using `Cmd + Shift + Up Arrow` and `Cmd + Shift + Down Arrow`.
  - Go up a directory using `Cmd + Up Arrow`.
  - Open a specific folder via dialog with `Cmd + O`.
  - Create a new folder quickly with `Cmd + Shift + N`.
  - Delete items using `Cmd + Backspace` or `Delete`.
  - Return to grid view or close modals with `Esc`.

### 🔍 Detailed File Properties
- **Properties Panel:** View detailed metadata about selected files, including file dimensions, accurate file size, and creation/modification timestamps.

### 🎨 External Integration
- **Open with Krita:** Dedicated integration to send images directly to the Krita digital painting application for advanced editing.
- **Open with Lightroom:** Right-click an image to send its corresponding RAW file directly to Adobe Lightroom for professional color grading. Automatically handles temporary workspace staging.
- **Open with Compositor:** Press `F9` (grid or full-screen viewer) to send the selected images to Compositor.

## Market Positioning & Target Audience
xviewerSwift is uniquely positioned at the intersection of a **lightning-fast image viewer** and a **dual-pane file manager**. 
It is specifically designed for photographers, digital artists, and visual creators who need to cull and organize thousands of images (including RAW + JPEG pairs) rapidly using keyboard shortcuts, without the overhead of heavy asset managers like Adobe Bridge or Lightroom's Library module. 
It competes with fast viewers like ApolloOne and FastRawViewer, but differentiates itself by offering robust, native dual-pane file management.

## Keyboard Shortcuts

### Command Console
Press `:` (or `Cmd + Shift + P`) to focus the console at the bottom of the window. The grid filters while you type, and the line above the prompt says exactly what `Enter` will do.

```text
ext:png size:>5mb date:today | mv ~/Best
neon -draft | rename neon_{n:3}
type:image tag:red | trash
```

| Filter | Example |
|--------|---------|
| Name (accents and case ignored) | `neon`, `"neon city"`, `*.jpg`, `-draft` |
| `ext:` / `type:` / `tag:` | `ext:png,jpg` · `type:video` · `tag:red`, `tag:any`, `tag:none` |
| `size:` | `size:>5mb`, `size:1mb..5mb` |
| `date:` (creation date) | `date:today`, `date:<7d`, `date:2026-12`, `date:2026-12-01..2026-12-24` |

| Action | What it does |
|--------|--------------|
| `mv` / `cp` folder | Move or copy; `other` is the other pane |
| `tag` color | Set the Finder color, or `none` |
| `rename` template | `{name}`, `{n}`, `{n:3}`, `{date}`; the extension is kept |
| `trash` | Asks for a second `Enter` |
| `select`, `compare`, `open`, `sort` | Act on the grid |
| `cd`, `mkdir` | On their own, without a filter |

Without a filter, an action applies to the selection (`mv ~/Best`). With a filter, it applies to every matching file; folders only with `type:folder`. App commands such as `undo`, `split` or `reload` also work. `Tab` completes, `Up` / `Down` browse the history, `Esc` cancels. `Enter` on a filter alone keeps it and returns to the grid, where `Esc` clears it.

`Cmd + Z` undoes moves, copies, batch renames, tags and files sent to the Trash.

### Grid/Browser View
| Action | Shortcut |
|--------|----------|
| Select Folder | `Cmd + O` |
| Split View Toggle | `Cmd + S` |
| Select All Items | `Cmd + A` |
| Select All (Items & Folders) | `Cmd + Control + A` |
| Copy Item | `Cmd + C` |
| Paste Item | `Cmd + V` |
| Move Item | `Cmd + Option + V` or `Cmd + Shift + V` |
| Delete Item | `Backspace` / `Delete` / `Cmd + Backspace` |
| Undo Last Action | `Cmd + Z` |
| Context Menu | `Cmd + /` |
| Rename Item | `F2` |
| Filter (Toggle) | `F3` |
| Filter (Open / Focus) | `Cmd + F` |
| Duplicate Selection | `Cmd + D` |
| File Properties | `Cmd + I` |
| Copy Instead of Move | Hold `Option` while dropping |
| Create New Folder | `Cmd + Shift + N` |
| Mount SMB Server | `Cmd + K` |

### Navigation
| Action | Shortcut |
|--------|----------|
| Navigate Grid | `Arrow Keys` |
| Multi-Select | `Shift + Arrow Keys` |
| Open Selected Folder/Image | `Enter` / `Space` / `Cmd + Down` |
| Go to Path (opens the deepest existing folder) | `Cmd + Shift + G` |
| Navigate Up Folder | `Cmd + Up` |
| Navigate Back | `Cmd + [` or `Cmd + Left` (Grid view only) |
| Navigate Forward | `Cmd + ]` or `Cmd + Right` (Grid view only) |
| Jump to First Item | `Cmd + Shift + Up` |
| Jump to Last Item | `Cmd + Shift + Down` |
| Jump to Item (by Name) | Type the start of the name |

### Split View
| Action | Shortcut |
|--------|----------|
| Toggle Split View | `Cmd + S` |
| Switch Active Pane | `Tab` |
| Move Selection to Left Pane | `Option + Left` |
| Move Selection to Right Pane | `Option + Right` |
| Copy Selection to Left Pane | `Cmd + Option + Left` |
| Copy Selection to Right Pane | `Cmd + Option + Right` |
| Select Tabs for Split Merge | `Cmd + Click` on 2 tabs, then "Split" |

### Full-Screen Image Viewer
| Action | Shortcut |
|--------|----------|
| Close Viewer | `Esc` |
| Toggle UI | `Tab` |
| Previous/Next Image | `Arrow Keys` |
| Copy to Favorites | `Cmd + M` |
| Invert Colors | `Cmd + I` |
| Black & White | `Cmd + B` |
| Flip Horizontal | `Cmd + H` |
| Rotate Left | `Cmd + Left` |
| Rotate Right | `Cmd + Right` |
| Reset Rotation | `Delete` |
| Cycle Background Color | `Cmd + 1` |
| Crop & Straighten | `C` |

### Video (in the full-screen viewer)
Exported ranges and frames are saved next to the original, which is never modified. `Cmd + Z` in the grid moves them to the Trash. Image adjustments are not applied to exports.

| Action | Shortcut |
|--------|----------|
| Play / Pause | `Space` |
| Reverse / Pause / Forward (repeat J or L for more speed) | `J / K / L` |
| Mark In / Out | `I / O` |
| Clear Marks | `X` |
| Export Marked Range (Lossless) | `E` |
| Export Marked Range (Re-encoded) | `Shift + E` |
| Save Frame as PNG | `F` |
| Copy Frame | `Cmd + C` |
| Previous / Next Frame | `, / .` |
| Skip 2 Seconds | `Shift + Left / Right` |
| Speed / Mute / Image Adjustments | `S / M / A` |

### Crop Editor (press `C` in the full-screen viewer)
Drag the 8 handles to set the crop, use the slider (or the arrow keys) to straighten the image, and press `Enter` to **overwrite the original**. The original is backed up automatically, so `Cmd + Z` in the grid restores it. Animated GIFs are not supported.

| Action | Shortcut |
|--------|----------|
| Apply (overwrites the original) | `Enter` |
| Cancel | `Esc` |
| Fine Rotation ±0.1° | `Left` / `Right` |
| Fine Rotation ±1° | `Shift + Left` / `Right` |
| Rotate 90° | `Cmd + Left` / `Cmd + Right` |
| Reset Crop & Rotation | `R` |
| Aspect Ratio Presets | `1`…`6` (Free, Original, 1:1, 4:3, 16:9, 3:2) |
| Undo the Edit (from the grid) | `Cmd + Z` |

> **Tip:** Access all shortcuts anytime in **Settings > Shortcuts**.

## Requirements
- macOS 13.0+ (Ventura) or later.
- Xcode 15.0+ (for building and development).

## Architecture
Built entirely with Swift and SwiftUI, focusing on concurrency (`async`/`await`) for non-blocking file I/O and thumbnail generation. Security-scoped URL handling ensures safe access to system directories chosen by the user.

### 3-Layer Clean Architecture

The app is structured to strictly separate UI from business logic and data:

1. **Models:** Pure data structures (`FileItem`, `SidebarFolderItem`, Thumbnail cache) with no business logic.
2. **Core Services:** The intelligence of the app, built as `@MainActor ObservableObjects`.
   - **`BrowserSession`** ⭐: The core engine handling folder contents, active selection, and all file operations (copy, move, delete, rename). Two instances exist independently for the left and right panes.
   - **`SidebarManager`**: Manages sources, bookmarks, and recently visited folders, persisting state to `UserDefaults`.
   - **`ThumbnailLoader`**: A concurrency semaphore that manages image loading (8 local slots, 2 remote).
3. **View Layer:** Pure UI that observes the core services.
   - `ContentView` routes keyboard actions and manages the dual-pane layout.
   - `BrowserSession` strictly handles file operations and does not know about the UI; `ContentView` does not know about `FileManager`. Each layer has a single, distinct responsibility.

```mermaid
flowchart TB
    classDef model fill:#fff3e0,stroke:#e65100,stroke-width:2px,color:#e65100
    classDef core fill:#e3f2fd,stroke:#1565c0,stroke-width:2px,color:#1565c0
    classDef view fill:#e8f5e9,stroke:#2e7d32,stroke-width:2px,color:#2e7d32
    classDef external fill:#eceff1,stroke:#607d8b,stroke-width:2px,color:#37474f

    subgraph Layer_View ["🖼️ View Layer (UI Pura)"]
        direction TB
        ContentView["ContentView"]:::view
        PaneBrowserView["PaneBrowserView"]:::view
        SecondaryViews["Sidebar & Fullscreen"]:::view
        ContentView --> PaneBrowserView
        ContentView --> SecondaryViews
    end

    subgraph Layer_Core ["🧠 Core Services (@MainActor)"]
        direction TB
        BrowserSession["⭐ BrowserSession (x2)"]:::core
        SidebarManager["SidebarManager"]:::core
        ThumbnailLoader["ThumbnailLoader"]:::core
    end

    subgraph Layer_Models ["📦 Models (Datos)"]
        direction TB
        FileItem["FileItem"]:::model
        SidebarFolderItem["SidebarFolderItem"]:::model
    end
    
    FileManager((🗂️ FileManager)):::external
    User((👤 Usuario)):::external

    User == "Interactúa" ==> ContentView
    ContentView -- "Obtiene session activa\ny llama métodos" --> BrowserSession
    BrowserSession -. "@Published actualiza" .-> Layer_View
    BrowserSession -- "Operaciones de archivos\n(security-scoped URLs)" --> FileManager
    FileManager -- "Actualiza modelo" --> FileItem
```

---
*Developed with a focus on speed, utility, and native macOS aesthetics.*
