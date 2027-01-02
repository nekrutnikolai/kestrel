import AppKit
import Darwin
import Foundation
import KestrelCore
import SwiftUI

// MARK: - Privacy-Safe Diagnostics Report Builder

/// Builds concise, privacy-redacted Markdown diagnostics reports suitable for clipboard copy
/// or attaching to a GitHub bug report.
///
/// Automatically redacts the user's home directory (`~`) and omits all photo filenames,
/// album/folder names, GPS coordinates, and API keys.
public enum KestrelDiagnosticsReportBuilder {
    private static let softMemoryThresholdMiB: Double = 1_638.0
    private static let criticalMemoryThresholdMiB: Double = 2_252.0

    /// Generates a concise, privacy-safe Markdown diagnostics summary for the current session.
    ///
    /// Args:
    ///   state: Shared `@MainActor` `KestrelAppState` coordinator.
    ///
    /// Returns:
    ///   Redacted Markdown text covering app version, OS/hardware, GPU & memory telemetry,
    ///   model pack status, and anonymized workspace counts.
    @MainActor
    public static func buildMarkdown(state: KestrelAppState) -> String {
        let info = Bundle.main.infoDictionary
        let rawVersion = (info?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let appVersion = (rawVersion?.isEmpty == false) ? rawVersion! : "0.2.0"

        let rawBuild = (info?["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let appBuild = (rawBuild?.isEmpty == false) ? rawBuild! : "dev"

        let macOSVersion = ProcessInfo.processInfo.operatingSystemVersionString
        let cpuArch = currentArchitecture()
        let ramGB = formattedRAM(bytes: ProcessInfo.processInfo.physicalMemory)
        let hwModel = hardwareModelIdentifier()

        let diag = state.services.imageRenderer.renderDiagnostics()
        let usedTextureMiB = Double(diag.textureCacheBytes) / 1_048_576.0
        let maxTextureMiB = max(1.0, Double(diag.textureCacheMaxBytes) / 1_048_576.0)
        let footprintMiB = Double(UnifiedMemoryWatchdog.currentPhysicalFootprintBytes()) / 1_048_576.0
        let pressureLabel: String = {
            if footprintMiB >= criticalMemoryThresholdMiB {
                return "Critical"
            } else if footprintMiB >= softMemoryThresholdMiB {
                return "Elevated"
            } else {
                return "Healthy"
            }
        }()

        let modelLine: String = {
            switch state.modelPackStatus {
            case .notInstalled:
                return "Not Installed"
            case let .installing(stage, progress):
                let pct = Int((min(1.0, max(0.0, progress)) * 100.0).rounded())
                return "Installing — \(redactSensitiveDiagnosticsText(stage)) (\(pct)%)"
            case let .ready(version, aneOpFraction, storagePath):
                let anePct = Int((min(1.0, max(0.0, aneOpFraction)) * 100.0).rounded())
                let safeLocation: String
                if KestrelReleaseDefaults.isManagedModelPath(storagePath) {
                    safeLocation = "~/Library/Application Support/Kestrel/Models/\(URL(fileURLWithPath: storagePath).lastPathComponent)"
                } else if KestrelReleaseDefaults.isEmbeddedOrSystemModelPath(storagePath) {
                    safeLocation = storagePath.contains(".app/Contents/Resources/ModelPack")
                        ? "<Bundled in Kestrel.app>"
                        : "/Library/Application Support/Kestrel/Models"
                } else {
                    safeLocation = "<External Linked Folder>"
                }
                return "Ready — \(version) (\(anePct)% ANE, `\(safeLocation)`)"
            case let .failed(reason):
                return "Failed — \(redactSensitiveDiagnosticsText(reason))"
            }
        }()

        let sourceKind: String = {
            switch state.activeSource {
            case .photosAlbum:
                return "Apple Photos"
            case .localFolder:
                return "Folder"
            case nil:
                return "None"
            }
        }()

        return """
        ### Kestrel Diagnostics
        - **App:** Kestrel \(appVersion) (\(appBuild))
        - **System:** macOS \(macOSVersion) · \(cpuArch) · \(hwModel) · \(ramGB) RAM
        - **GPU:** \(diag.gpuDeviceName) (\(diag.isHardwareAccelerated ? "Hardware Accelerated" : "CPU Fallback"))
        - **Texture Cache:** \(String(format: "%.1f", usedTextureMiB)) / \(String(format: "%.0f", maxTextureMiB)) MiB (\(diag.textureCacheEntryCount) textures)
        - **Memory Footprint:** \(String(format: "%.0f", footprintMiB)) MiB (`\(pressureLabel)`)
        - **Model Pack:** \(modelLine)
        - **Workspace:** Source `\(sourceKind)` · \(state.assets.count) photos · \(state.groups.count) groups · \(state.stagedPhotoDeletionCount) staged trash · \(state.savedFeedbackCount) saved feedback

        *(Redacted automatically: no photo filenames, album names, GPS coordinates, or API keys are included.)*
        """
    }

    /// Copies the privacy-redacted Markdown diagnostics report to the general macOS pasteboard.
    ///
    /// Args:
    ///   state: Shared `@MainActor` `KestrelAppState` coordinator.
    @MainActor
    public static func copyToPasteboard(state: KestrelAppState) {
        let markdown = buildMarkdown(state: state)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(markdown, forType: .string)
    }

    /// Copies redacted diagnostics to the clipboard, opens the GitHub issue chooser, and shows a transient HUD note.
    ///
    /// Args:
    ///   state: Shared `@MainActor` `KestrelAppState` coordinator.
    @MainActor
    public static func openGitHubIssue(state: KestrelAppState) {
        copyToPasteboard(state: state)
        NSWorkspace.shared.open(KestrelReleaseDefaults.githubIssuesNewURL)
        state.showTransientHUD("Diagnostics copied — paste into your GitHub report")
    }

    private static func currentArchitecture() -> String {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "unknown"
        #endif
    }

    private static func formattedRAM(bytes: UInt64) -> String {
        let gb = Double(bytes) / 1_073_741_824.0
        if abs(gb.rounded() - gb) < 0.05 {
            return String(format: "%.0f GB", gb.rounded())
        }
        return String(format: "%.1f GB", gb)
    }

    private static func hardwareModelIdentifier() -> String {
        var size: Int = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else {
            return "Unknown"
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buffer, &size, nil, 0) == 0 else {
            return "Unknown"
        }
        let value = buffer.withUnsafeBufferPointer { ptr -> String in
            guard let base = ptr.baseAddress else { return "" }
            return String(cString: base)
        }.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? "Unknown" : value
    }

    private static func redactSensitiveDiagnosticsText(_ text: String) -> String {
        var result = text
        let home = NSHomeDirectory()
        let trimmedHome = home.hasSuffix("/") ? String(home.dropLast()) : home
        let resolvedHome = URL(fileURLWithPath: home).resolvingSymlinksInPath().standardizedFileURL.path
        for candidate in [trimmedHome, resolvedHome, "/System/Volumes/Data\(trimmedHome)"] where !candidate.isEmpty && candidate != "/" {
            result = result.replacingOccurrences(of: candidate, with: "~")
        }
        let userName = NSUserName()
        if !userName.isEmpty {
            result = result.replacingOccurrences(of: "/Users/\(userName)", with: "~")
        }
        // Strip any URL query string parameters (`?token=...`) that might appear in custom manifest errors.
        if let regex = try? NSRegularExpression(pattern: #"(https?://[^\s)?]+)\?[^\s)]+"#, options: [.caseInsensitive]) {
            let range = NSRange(result.startIndex..., in: result)
            result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: "$1?<redacted>")
        }
        return result
    }
}

// MARK: - Live Diagnostics Refresh Controller

/// Lightweight `@MainActor` observable trigger allowing the `System & Memory Diagnostics`
/// pane inside `Kestrel Help` to refresh instantaneously after a 1-click cache reset
/// without relying on local view state macros.
@MainActor
@Observable
private final class KestrelHelpDiagnosticsController {
    static let shared = KestrelHelpDiagnosticsController()

    var refreshRevision: UInt64 = 0
    var copiedDiagnostics: Bool = false
    private var copiedResetTask: Task<Void, Never>?

    private init() {}

    func requestImmediateRefresh() {
        refreshRevision &+= 1
    }

    func markCopiedDiagnostics() {
        copiedDiagnostics = true
        copiedResetTask?.cancel()
        copiedResetTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2.5))
            guard !Task.isCancelled else { return }
            self?.copiedDiagnostics = false
        }
    }
}

// MARK: - Native macOS Help Window Manager

/// Manages Kestrel's reusable native macOS `Kestrel Help` utility window (`Help → Kestrel Help` / `⌘?`).
///
/// Follows Apple's Human Interface Guidelines for offering searchable, non-modal macOS help
/// alongside the main document workspace (https://developer.apple.com/design/human-interface-guidelines/offering-help).
@MainActor
public final class KestrelHelpWindowManager: NSObject, NSWindowDelegate {
    /// Shared singleton coordinator managing the single `Kestrel Help` window instance.
    public static let shared = KestrelHelpWindowManager()

    private var window: NSWindow?
    private weak var trackedState: KestrelAppState?
    private var hostingView: NSHostingView<KestrelHelpView>?

    private override init() {
        super.init()
    }

    /// Presents or raises the `Kestrel Help` window bound to the given `KestrelAppState`.
    ///
    /// Args:
    ///   state: Shared `@MainActor` application state driving topic selection, search, and live diagnostics.
    public func present(state: KestrelAppState) {
        let shouldReuseHosting = (trackedState === state) && hostingView != nil
        trackedState = state
        state.isHelpWindowPresented = true

        if let existingWindow = window {
            if !shouldReuseHosting {
                let updatedHost = NSHostingView(rootView: KestrelHelpView(state: state))
                existingWindow.contentView = updatedHost
                hostingView = updatedHost
            }
            existingWindow.makeKeyAndOrderFront(nil)
            NSApp?.activate()
            return
        }

        _ = NSApplication.shared

        let defaultRect = NSRect(x: 0, y: 0, width: 920, height: 640)
        let helpWindow = NSWindow(
            contentRect: defaultRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        helpWindow.title = "Kestrel Help"
        helpWindow.identifier = NSUserInterfaceItemIdentifier("kestrel-help")
        helpWindow.minSize = NSSize(width: 780, height: 520)
        helpWindow.isReleasedWhenClosed = false
        helpWindow.toolbarStyle = .unified
        helpWindow.delegate = self

        let host = NSHostingView(rootView: KestrelHelpView(state: state))
        helpWindow.contentView = host
        hostingView = host

        helpWindow.center()
        _ = helpWindow.setFrameAutosaveName("KestrelHelpWindow")

        window = helpWindow
        helpWindow.makeKeyAndOrderFront(nil)
        NSApp?.activate()
    }

    /// Closes and hides the `Kestrel Help` window cleanly without deallocating it.
    public func close() {
        trackedState?.isHelpWindowPresented = false
        window?.orderOut(nil)
    }

    /// Synchronizes `KestrelAppState.isHelpWindowPresented` when the user closes the Help window.
    ///
    /// Args:
    ///   notification: AppKit `NSWindow.willCloseNotification`.
    public func windowWillClose(_ notification: Notification) {
        _ = notification
        trackedState?.isHelpWindowPresented = false
    }
}

// MARK: - Structured Help Content Catalog

private struct HelpFeatureCardModel: Identifiable, Sendable {
    let id: String
    let icon: String
    let accent: HelpAccentTone
    let title: String
    let badge: String?
    let summary: String
    let bullets: [String]
    let shortcuts: [String]

    var searchableText: String {
        ([title, badge ?? "", summary] + bullets + shortcuts).joined(separator: " ")
    }
}

private struct HelpCalloutModel: Identifiable, Sendable {
    let id: String
    let icon: String
    let accent: HelpAccentTone
    let title: String
    let body: String

    var searchableText: String {
        "\(title) \(body)"
    }
}

private struct HelpShortcutRowModel: Identifiable, Sendable {
    let id: String
    let keys: [String]
    let title: String
    let detail: String?

    var searchableText: String {
        ([title, detail ?? ""] + keys).joined(separator: " ")
    }
}

private struct HelpShortcutGroupModel: Identifiable, Sendable {
    let id: String
    let title: String
    let icon: String
    let relevantModes: Set<WorkspaceMode>
    let rows: [HelpShortcutRowModel]

    var searchableText: String {
        ([title] + rows.map(\.searchableText)).joined(separator: " ")
    }
}

private enum HelpAccentTone: Sendable {
    case accent
    case green
    case orange
    case purple
    case teal
    case red

    var color: Color {
        switch self {
        case .accent: return .accentColor
        case .green: return .green
        case .orange: return .orange
        case .purple: return .purple
        case .teal: return .teal
        case .red: return .red
        }
    }
}

private enum KestrelHelpCatalog {
    static func topicBadge(for topic: KestrelHelpTopic) -> (label: String, tone: HelpAccentTone)? {
        switch topic {
        case .quickTriage:
            return ("Zero-Popup Triage", .green)
        case .loupeAndCompare:
            return ("Display P3 GPU", .accent)
        case .focusStacking:
            return ("16-Bit Fusion", .purple)
        case .panoramaStitching:
            return ("Up to 65,536 px", .teal)
        case .wildlifeSpeciesID:
            return ("100% Offline ANE", .green)
        case .storageAndMasters:
            return ("Non-Destructive", .orange)
        case .keyboardShortcuts:
            return ("macOS Native", .accent)
        case .systemDiagnostics:
            return ("Live Telemetry", .teal)
        }
    }

    static func cards(for topic: KestrelHelpTopic) -> [HelpFeatureCardModel] {
        switch topic {
        case .quickTriage:
            return [
                HelpFeatureCardModel(
                    id: "triage.culling",
                    icon: "heart.fill",
                    accent: .green,
                    title: "Favorites & Instant Culling",
                    badge: "Apple Photos Sync",
                    summary: "Mark standout frames as Favorites (♥) and move unwanted shots to Staged Trash without popup interruptions.",
                    bullets: [
                        "F or . (⌥⌘.) — Toggle Favorite (♥), synced 1:1 with Apple Photos Favorites.",
                        "⌫ — Move selected photo(s) or group(s) to Staged Trash (instant, zero popup interruption).",
                        "⌘Z / ⌃Z — Undo any Favorite toggle or Staged Trash deletion immediately."
                    ],
                    shortcuts: ["F", ".", "⌥⌘.", "⌫", "⌘Z"]
                ),
                HelpFeatureCardModel(
                    id: "triage.multiselect",
                    icon: "checklist",
                    accent: .accent,
                    title: "Multi-Select in Gallery & Filmstrip",
                    badge: "Batch Delete",
                    summary: "Select multiple groups in Gallery or frames in the Loupe Filmstrip for batch delete or comparison.",
                    bullets: [
                        "⌘-Click — Toggle individual groups or frames.",
                        "⇧-Click — Select a contiguous range from the anchor.",
                        "⌘A — Select all visible groups or frames for batch delete."
                    ],
                    shortcuts: ["⌘-Click", "⇧-Click", "⌘A"]
                ),
                HelpFeatureCardModel(
                    id: "triage.keepOnlyThis",
                    icon: "square.stack.3d.up.fill",
                    accent: .orange,
                    title: "Burst Winner Pruning",
                    badge: "⌥⌫ Keep Only This",
                    summary: "Keep the winning frame in a burst or 2-Up Compare and sweep away the rest in one keystroke.",
                    bullets: [
                        "Keeps the active winning frame in your burst or 2-Up Compare.",
                        "Moves all other burst frames to Staged Trash / Trash.",
                        "100% undoable with ⌘Z or ⌃Z at any point."
                    ],
                    shortcuts: ["⌥⌫", "⌘Z", "⌃Z"]
                ),
                HelpFeatureCardModel(
                    id: "triage.stagedTrash",
                    icon: "trash",
                    accent: .red,
                    title: "Staged Apple Photos Trash",
                    badge: "Single System Prompt",
                    summary: "Press ⌫ to move selected photo(s) or group(s) to Staged Trash locally with zero dialog interruption.",
                    bullets: [
                        "Instant removal from your active workspace with O(k) Undo/Redo (⌘Z / ⌃Z).",
                        "Review staged frames anytime in Sidebar Trash before committing.",
                        "Empty Staged Trash (⇧⌘⌫) in a single Apple Photos confirmation."
                    ],
                    shortcuts: ["⌫", "⇧⌘⌫", "⌘Z"]
                )
            ]

        case .loupeAndCompare:
            return [
                HelpFeatureCardModel(
                    id: "loupe.pipeline",
                    icon: "bolt.fill",
                    accent: .accent,
                    title: "Progressive 3-Stage GPU Pipeline",
                    badge: "< 20 ms Scrub",
                    summary: "Instant arrow-key scrubbing smoothly refines into full-sensor RAW without black flashes or stalls.",
                    bullets: [
                        "Stage 1: < 20 ms embedded-RAW-JPEG scrub & 3840 px pinch-zoom bridge.",
                        "Stage 2: 10-bit Display P3 4K mipmapped working texture.",
                        "Stage 3: Un-mipmapped 1:1 Full-Sensor RAW via CIRAWFilter."
                    ],
                    shortcuts: ["←", "→"]
                ),
                HelpFeatureCardModel(
                    id: "loupe.zoom",
                    icon: "plus.magnifyingglass",
                    accent: .teal,
                    title: "Direct Manipulation & Zoom",
                    badge: "Cursor-Anchored",
                    summary: "Zoom right into a bird's eye or macro facet with zero viewport drift.",
                    bullets: [
                        "Trackpad pinch or ⌥ / ⌘ + scroll wheel zooms anchored to your cursor.",
                        "Double-click or press Space, Z, or ⌥⌘1 to toggle crisp 1:1 pixel inspection.",
                        "Press ⌘0 to return to Fit; pan with two-finger trackpad scroll or click-drag."
                    ],
                    shortcuts: ["Space", "Z", "⌥⌘1", "⌘0", "⌘+", "⌘-"]
                ),
                HelpFeatureCardModel(
                    id: "loupe.peaking",
                    icon: "scope",
                    accent: .purple,
                    title: "Sobel Focus Peaking",
                    badge: "⌥⌘F",
                    summary: "Overlay real-time edge-gradient highlights directly on the GPU canvas to verify critical focus.",
                    bullets: [
                        "Toggle Focus Peaking instantly with ⌥⌘F.",
                        "Highlights peak micro-contrast planes across eyes, feathers, and macro edges.",
                        "Runs live on the GPU without modifying your image."
                    ],
                    shortcuts: ["⌥⌘F"]
                ),
                HelpFeatureCardModel(
                    id: "loupe.compare",
                    icon: "rectangle.split.2x1",
                    accent: .orange,
                    title: "Locked 2-Up Compare",
                    badge: "C / ⌥⌘C",
                    summary: "Inspect two burst frames side by side with synchronized zoom and pan.",
                    bullets: [
                        "Left pane holds your Pinned Anchor; Right pane steps through Candidates.",
                        "Zooming or panning either frame moves both in lockstep.",
                        "Press F or . (⌥⌘.) to toggle Favorite (♥), or ⌥⌫ (Keep Only This) to trash other burst frames."
                    ],
                    shortcuts: ["C", "⌥⌘C", "⌥⌫", "Esc"]
                )
            ]

        case .focusStacking:
            return [
                HelpFeatureCardModel(
                    id: "stack.modes",
                    icon: "slider.horizontal.3",
                    accent: .purple,
                    title: "Natural vs. Detailed Fusion",
                    badge: "2 Metal Engines",
                    summary: "Choose the fusion algorithm tailored to your macro subject and background texture.",
                    bullets: [
                        "Natural (Guided-Filter Depth Surface): best for clean macro subjects against smooth bokeh with zero background noise buildup.",
                        "Detailed (Multi-Scale Linear Pyramid): sharpest choice for intersecting bristles, legs, feathers, or twigs."
                    ],
                    shortcuts: []
                ),
                HelpFeatureCardModel(
                    id: "stack.slices",
                    icon: "checkmark.square",
                    accent: .accent,
                    title: "Include Slice Checkmarks",
                    badge: "Filmstrip Control",
                    summary: "Exclude imperfect frames before fusing to eliminate ghosting and wind movement.",
                    bullets: [
                        "Uncheck wind-blurred or ghosted frames right in the Loupe filmstrip.",
                        "Click Merge or Re-Merge to compute using only checked slices.",
                        "Excluded slices stay preserved in the sidecar catalog."
                    ],
                    shortcuts: []
                ),
                HelpFeatureCardModel(
                    id: "stack.inspect",
                    icon: "square.split.2x1",
                    accent: .teal,
                    title: "Result, Split & Source Map",
                    badge: "3 Inspection Views",
                    summary: "Verify depth-of-field continuity and slice transitions before exporting.",
                    bullets: [
                        "Result: full fused high-resolution preview.",
                        "Split: interactive Before/After wipe against the anchor slice.",
                        "Source Coverage Map: Turbo-palette map showing which slice contributed each sharp region."
                    ],
                    shortcuts: []
                ),
                HelpFeatureCardModel(
                    id: "stack.background",
                    icon: "sparkles",
                    accent: .green,
                    title: "Background Queue & Auto-Save",
                    badge: "Kestrel Masters",
                    summary: "Keep culling while Apple Silicon finishes your 16-bit focus stack in the background.",
                    bullets: [
                        "Exit or browse other photos anytime while merging continues.",
                        "Track live progress in the top-bar Activity Ring (✨).",
                        "Completed 16-bit masters automatically save to \"Kestrel Masters\"."
                    ],
                    shortcuts: []
                )
            ]

        case .panoramaStitching:
            return [
                HelpFeatureCardModel(
                    id: "pano.streaming",
                    icon: "pano.fill",
                    accent: .teal,
                    title: "Two-Pass Full-Sensor Column Streaming",
                    badge: "Up to 220 MP",
                    summary: "Stitch expansive multi-row and telephoto sweeps without running out of Unified Memory.",
                    bullets: [
                        "Pass 1: 1024 px feature alignment, 3D bundle adjustment, and Graph-Cut seam placement.",
                        "Pass 2: Column-by-column full-sensor 16-bit multi-band blending.",
                        "Supports panoramas up to 65,536 px wide / 220 MP under 500 MB transient RAM."
                    ],
                    shortcuts: []
                ),
                HelpFeatureCardModel(
                    id: "pano.adjust",
                    icon: "perspective",
                    accent: .accent,
                    title: "Projection, Horizon & Boundary Warp",
                    badge: "Adjust Controls",
                    summary: "Fine-tune geometry and preserve edge detail without sacrificing sky or foreground.",
                    bullets: [
                        "Projection: Auto (Planar ≤ 3 frames, Cylindrical ≥ 4 frames), Planar, Cylindrical, or Spherical.",
                        "Horizon tilt (-10°…+10°), aspect-preserving Boundary Warp (0–100%), and height-preserving Auto-Crop."
                    ],
                    shortcuts: []
                ),
                HelpFeatureCardModel(
                    id: "pano.alignment",
                    icon: "point.3.connected.trianglepath.dotted",
                    accent: .purple,
                    title: "Alignment & Seams Viewer",
                    badge: "Diagnostic Overlay",
                    summary: "Inspect registration geometry directly on the stitched canvas.",
                    bullets: [
                        "Switch from Result to Alignment to view seam placement and keypoints.",
                        "Cyan lines highlight Graph-Cut seam paths avoiding moving subjects.",
                        "Yellow markers show matched RANSAC inlier features across overlaps."
                    ],
                    shortcuts: []
                ),
                HelpFeatureCardModel(
                    id: "pano.notapano",
                    icon: "arrow.uturn.backward.circle",
                    accent: .orange,
                    title: "Reclassify False Positives",
                    badge: "Not a Pano",
                    summary: "Panning telephoto wildlife bursts can occasionally look like a horizontal sweep.",
                    bullets: [
                        "Click Not a Pano to reclassify the group back to Burst instantly.",
                        "Your override persists permanently in Kestrel's SQLite sidecar catalog."
                    ],
                    shortcuts: []
                )
            ]

        case .wildlifeSpeciesID:
            return [
                HelpFeatureCardModel(
                    id: "species.offline",
                    icon: "cpu",
                    accent: .green,
                    title: "100% Offline Apple Neural Engine",
                    badge: "BioCLIP 2.5",
                    summary: "Identify wildlife and flora locally on Apple Silicon with complete privacy.",
                    bullets: [
                        "4-part split BioCLIP 2.5 pack runs on ANE at ~3.5 photos/sec.",
                        "Classifies birds, mammals, insects, reptiles, and plants with zero cloud uploads.",
                        "Optional online verification remains strictly opt-in with your own key."
                    ],
                    shortcuts: []
                ),
                HelpFeatureCardModel(
                    id: "species.rollup",
                    icon: "chart.bar.doc.horizontal",
                    accent: .orange,
                    title: "Honest 70% Taxonomic Roll-Up",
                    badge: "Calibrated Confidence",
                    summary: "Never guesses a look-alike species when diagnostic field marks aren't clear.",
                    bullets: [
                        "Rolls uncertain species predictions up to Genus, Family (e.g. Falconidae), or Order.",
                        "Preserves accurate higher-level biology when plumage or distance limits species certainty."
                    ],
                    shortcuts: []
                ),
                HelpFeatureCardModel(
                    id: "species.bbox",
                    icon: "viewfinder",
                    accent: .purple,
                    title: "Subject Bounding Box Highlight",
                    badge: "Info Inspector (I)",
                    summary: "Verify exactly which animal or plant the model analyzed inside the frame.",
                    bullets: [
                        "Open the Info Inspector (I) while viewing a photo in Loupe.",
                        "Click the identified species card to highlight the detected animal/plant bounding box directly on the photo."
                    ],
                    shortcuts: ["I", "⌥⌘I"]
                ),
                HelpFeatureCardModel(
                    id: "species.search",
                    icon: "magnifyingglass",
                    accent: .accent,
                    title: "Biological & Optical Search",
                    badge: "⌘F",
                    summary: "Combine taxonomy, coarse Vision scene tags, and optical EXIF metadata in one query.",
                    bullets: [
                        "Try \"bird 600mm\", \"plant\", \"Falconidae\", or \"f/2.8\".",
                        "Works across common names, scientific names, families, camera, lens, and focal length."
                    ],
                    shortcuts: ["⌘F"]
                )
            ]

        case .storageAndMasters:
            return [
                HelpFeatureCardModel(
                    id: "storage.nondestructive",
                    icon: "lock.shield",
                    accent: .green,
                    title: "100% Non-Destructive Guarantee",
                    badge: "Read-Only Originals",
                    summary: "Your original RAW and HEIF files remain completely untouched at all times.",
                    bullets: [
                        "Original files in Apple Photos or local SD card folders are never modified or overwritten.",
                        "Deletions only use reversible Apple Photos Recently Deleted or macOS Finder Trash."
                    ],
                    shortcuts: []
                ),
                HelpFeatureCardModel(
                    id: "storage.catalog",
                    icon: "cylinder.split.1x2",
                    accent: .accent,
                    title: "Sidecar WAL SQLite Catalog",
                    badge: "Fast Local Persistence",
                    summary: "All triage decisions and analysis stay synchronized locally without polluting source folders.",
                    bullets: [
                        "Stored at ~/Library/Application Support/Kestrel/catalog.sqlite.",
                        "Persists Favorites sync state, group overrides, Staged Trash, optical EXIF, and species predictions."
                    ],
                    shortcuts: []
                ),
                HelpFeatureCardModel(
                    id: "storage.masters",
                    icon: "photo.stack",
                    accent: .purple,
                    title: "Automatic \"Kestrel Masters\" Saving",
                    badge: "HEIC & 16-Bit TIFF",
                    summary: "Every completed Focus Stack and Panorama saves automatically at full master quality.",
                    bullets: [
                        "Saves 10-bit Display P3 HEIC up to 16,384 px longest edge.",
                        "Automatically upgrades to lossless 16-bit Display P3 LZW TIFF above 16,384 px.",
                        "Keeps up to 16 lightweight merged previews ready for instant viewing in Loupe."
                    ],
                    shortcuts: ["⇧⌘E"]
                )
            ]

        case .keyboardShortcuts, .systemDiagnostics:
            return []
        }
    }

    static func callouts(for topic: KestrelHelpTopic) -> [HelpCalloutModel] {
        switch topic {
        case .quickTriage:
            return [
                HelpCalloutModel(
                    id: "triage.callout.staged",
                    icon: "lightbulb.fill",
                    accent: .orange,
                    title: "Why Staged Apple Photos Trash Exists",
                    body: "macOS PhotoKit requires a system confirmation sheet for every delete request. By staging ⌫ deletions in Kestrel's Sidebar Trash first, you cull hundreds of frames uninterrupted with instant ⌘Z undo and confirm Apple Photos' system dialog just once when clicking Empty… (⇧⌘⌫) or quitting Kestrel."
                )
            ]
        case .loupeAndCompare:
            return [
                HelpCalloutModel(
                    id: "loupe.callout.raw",
                    icon: "sparkles",
                    accent: .accent,
                    title: "Zero-Stall 1:1 RAW Upgrades",
                    body: "Interactive zoom prioritizes the foreground photo ahead of background neighbor prefetches, promoting from the 3840 px bridge to full un-mipmapped CIRAWFilter sensor pixels as soon as you zoom past Fit."
                )
            ]
        case .focusStacking:
            return [
                HelpCalloutModel(
                    id: "stack.callout.tip",
                    icon: "wand.and.stars",
                    accent: .purple,
                    title: "Choosing Between Natural & Detailed",
                    body: "Start with Natural when shooting wildflowers, mushrooms, or frogs with creamy bokeh backgrounds. Switch to Detailed for intricate insects, spider legs, plumage, or overlapping twigs where fine overlapping edges cross multiple depth planes."
                )
            ]
        case .panoramaStitching:
            return [
                HelpCalloutModel(
                    id: "pano.callout.tip",
                    icon: "pano",
                    accent: .teal,
                    title: "Ultra-Wide Masters & Memory Safety",
                    body: "Ultra-wide stitches exceeding 16,384 px automatically save as lossless 16-bit Display P3 LZW TIFF into \"Kestrel Masters\" while keeping a GPU-safe preview on canvas so WindowServer stays fluid."
                )
            ]
        case .wildlifeSpeciesID:
            return [
                HelpCalloutModel(
                    id: "species.callout.tip",
                    icon: "leaf.fill",
                    accent: .green,
                    title: "Fast Whole-Library Search Before Full Scan",
                    body: "Even before running a full BioCLIP 2.5 pass, Kestrel's fast ~2 ms coarse Vision tagger and header-only EXIF reader let you search by broad subjects like \"bird\" or \"plant\" paired with lens focal length."
                )
            ]
        case .storageAndMasters:
            return [
                HelpCalloutModel(
                    id: "storage.callout.tip",
                    icon: "externaldrive.badge.checkmark",
                    accent: .green,
                    title: "Safe Across Apple Photos & SD Cards",
                    body: "Switch freely between Apple Photos albums and local card folders. Kestrel clears transient source caches on switch and automatically compacts saved 16-bit master export buffers down to lightweight previews."
                )
            ]
        case .keyboardShortcuts, .systemDiagnostics:
            return []
        }
    }

    /// Full categorized shortcut groups displayed in `Kestrel Help → Keyboard Shortcuts`.
    static let fullShortcutGroups: [HelpShortcutGroupModel] = [
        HelpShortcutGroupModel(
            id: "nav",
            title: "Navigation & Modes",
            icon: "square.grid.3x3",
            relevantModes: [.gallery, .loupe, .insights],
            rows: [
                HelpShortcutRowModel(id: "nav.gallery", keys: ["⌘", "1"], title: "Gallery Mode (G toggles Gallery ↔ Loupe)", detail: "Browse groups and burst stacks"),
                HelpShortcutRowModel(id: "nav.loupe", keys: ["⌘", "2"], title: "Loupe Mode (or Return)", detail: "Inspect active photo at full resolution"),
                HelpShortcutRowModel(id: "nav.insights", keys: ["⌘", "3"], title: "Insights Mode", detail: "View optical EXIF, lens, and species charts"),
                HelpShortcutRowModel(id: "nav.arrows", keys: ["←", "→"], title: "Previous / Next Photo", detail: "Sub-20 ms scrub across frames and groups"),
                HelpShortcutRowModel(id: "nav.inspector", keys: ["I"], title: "Toggle Info Inspector (or ⌥⌘I)", detail: "EXIF optics, species ID, and bounding box")
            ]
        ),
        HelpShortcutGroupModel(
            id: "culling",
            title: "Favorites & Staged Trash",
            icon: "heart.circle",
            relevantModes: [.gallery, .loupe],
            rows: [
                HelpShortcutRowModel(id: "cull.fav", keys: ["F", "."], title: "Toggle Favorite (♥) (or ⌥⌘.)", detail: "Synced 1:1 with Apple Photos Favorites"),
                HelpShortcutRowModel(id: "cull.delete", keys: ["⌫"], title: "Move to Staged Trash", detail: "Instant, zero popup interruption"),
                HelpShortcutRowModel(id: "cull.keep", keys: ["⌥", "⌫"], title: "Keep Only This", detail: "Keep winner & move other burst frames to Staged Trash"),
                HelpShortcutRowModel(id: "cull.empty", keys: ["⇧", "⌘", "⌫"], title: "Empty Staged Trash", detail: "Single Apple Photos confirmation"),
                HelpShortcutRowModel(id: "cull.selectall", keys: ["⌘", "A"], title: "Select All (⌘-Click / ⇧-Click)", detail: "Multi-select photos or groups for batch delete"),
                HelpShortcutRowModel(id: "cull.undo", keys: ["⌘", "Z"], title: "Undo / Redo (⌃Z / ⇧⌘Z)", detail: "Instant undo for Favorites & Staged Trash")
            ]
        ),
        HelpShortcutGroupModel(
            id: "zoom",
            title: "Zoom & 2-Up Compare",
            icon: "plus.magnifyingglass",
            relevantModes: [.loupe],
            rows: [
                HelpShortcutRowModel(id: "zoom.100", keys: ["Space", "Z"], title: "Toggle Fit ↔ 1:1 RAW (or ⌥⌘1)", detail: "Or double-click canvas at cursor"),
                HelpShortcutRowModel(id: "zoom.fit", keys: ["⌘", "0"], title: "Zoom to Fit", detail: "Reset zoom and pan offset"),
                HelpShortcutRowModel(id: "zoom.step", keys: ["⌘+", "⌘-"], title: "Zoom In / Out", detail: "Also trackpad pinch or ⌥/⌘ + scroll"),
                HelpShortcutRowModel(id: "zoom.compare", keys: ["C"], title: "Toggle Locked 2-Up Compare (or ⌥⌘C)", detail: "Synced zoom & pan across Anchor & Candidate"),
                HelpShortcutRowModel(id: "zoom.peaking", keys: ["⌥", "⌘", "F"], title: "Toggle Sobel Focus Peaking", detail: "Real-time GPU sharpness overlay"),
                HelpShortcutRowModel(id: "zoom.esc", keys: ["Esc"], title: "Exit Compare / Return to Gallery", detail: "Clears compare mode or modal overlays")
            ]
        ),
        HelpShortcutGroupModel(
            id: "workflows",
            title: "Workflows, Search & Help",
            icon: "sparkles",
            relevantModes: [.gallery, .loupe, .insights],
            rows: [
                HelpShortcutRowModel(id: "wf.search", keys: ["⌘", "F"], title: "Focus Search Field", detail: "Search species, coarse tags, camera, or focal length"),
                HelpShortcutRowModel(id: "wf.export", keys: ["⇧", "⌘", "E"], title: "Export Favorites & Merged Masters", detail: "Send to Apple Photos or local folder"),
                HelpShortcutRowModel(id: "wf.shortcuts", keys: ["?"], title: "Keyboard Shortcuts Cheat Sheet (or ⌘/)", detail: "Compact two-column overlay"),
                HelpShortcutRowModel(id: "wf.help", keys: ["⌘", "?"], title: "Open Kestrel Help", detail: "Searchable workflow guide & live diagnostics")
            ]
        )
    ]

    /// Compact two-column sections used in `KestrelKeyboardShortcutsSheetView`.
    static let compactLeftGroups: [HelpShortcutGroupModel] = [
        HelpShortcutGroupModel(
            id: "compact.nav",
            title: "Navigation & Views",
            icon: "square.grid.3x3",
            relevantModes: [.gallery, .loupe, .insights],
            rows: [
                HelpShortcutRowModel(id: "cn.1", keys: ["⌘", "1"], title: "Gallery View (G: Gallery ↔ Loupe)", detail: nil),
                HelpShortcutRowModel(id: "cn.2", keys: ["⌘", "2"], title: "Loupe View (or Return)", detail: nil),
                HelpShortcutRowModel(id: "cn.3", keys: ["⌘", "3"], title: "Insights View", detail: nil),
                HelpShortcutRowModel(id: "cn.lr", keys: ["←", "→"], title: "Previous / Next Frame", detail: nil),
                HelpShortcutRowModel(id: "cn.i", keys: ["I"], title: "Info Inspector (⌥⌘I)", detail: nil)
            ]
        ),
        HelpShortcutGroupModel(
            id: "compact.triage",
            title: "Favorites & Staged Trash",
            icon: "heart.circle",
            relevantModes: [.gallery, .loupe],
            rows: [
                HelpShortcutRowModel(id: "ct.fav", keys: ["F", "."], title: "Toggle Favorite (♥) (⌥⌘.)", detail: nil),
                HelpShortcutRowModel(id: "ct.del", keys: ["⌫"], title: "Move to Staged Trash", detail: nil),
                HelpShortcutRowModel(id: "ct.keep", keys: ["⌥", "⌫"], title: "Keep Only This (Burst)", detail: nil),
                HelpShortcutRowModel(id: "ct.empty", keys: ["⇧", "⌘", "⌫"], title: "Empty Staged Trash", detail: nil),
                HelpShortcutRowModel(id: "ct.sel", keys: ["⌘", "A"], title: "Select All · ⌘/⇧-Click Multi", detail: nil),
                HelpShortcutRowModel(id: "ct.undo", keys: ["⌘", "Z"], title: "Undo (⌃Z) · ⇧⌘Z Redo", detail: nil)
            ]
        )
    ]

    static let compactRightGroups: [HelpShortcutGroupModel] = [
        HelpShortcutGroupModel(
            id: "compact.loupe",
            title: "Loupe Zoom & Compare",
            icon: "plus.magnifyingglass",
            relevantModes: [.loupe],
            rows: [
                HelpShortcutRowModel(id: "cl.11", keys: ["Space", "Z"], title: "Fit ↔ 1:1 RAW (⌥⌘1 / Double-Click)", detail: nil),
                HelpShortcutRowModel(id: "cl.fit", keys: ["⌘", "0"], title: "Zoom to Fit", detail: nil),
                HelpShortcutRowModel(id: "cl.pm", keys: ["⌘+", "⌘-"], title: "Zoom In / Out · Pinch", detail: nil),
                HelpShortcutRowModel(id: "cl.cmp", keys: ["C"], title: "Locked 2-Up Compare (⌥⌘C)", detail: nil),
                HelpShortcutRowModel(id: "cl.fp", keys: ["⌥", "⌘", "F"], title: "Sobel Focus Peaking", detail: nil),
                HelpShortcutRowModel(id: "cl.esc", keys: ["Esc"], title: "Exit Compare / Close Overlay", detail: nil)
            ]
        ),
        HelpShortcutGroupModel(
            id: "compact.search",
            title: "Search, Species ID & Help",
            icon: "sparkles",
            relevantModes: [.gallery, .loupe, .insights],
            rows: [
                HelpShortcutRowModel(id: "cs.f", keys: ["⌘", "F"], title: "Biological & EXIF Search", detail: nil),
                HelpShortcutRowModel(id: "cs.exp", keys: ["⇧", "⌘", "E"], title: "Export Favorites & Masters", detail: nil),
                HelpShortcutRowModel(id: "cs.q", keys: ["?"], title: "Shortcuts Sheet (or ⌘/)", detail: nil),
                HelpShortcutRowModel(id: "cs.h", keys: ["⌘", "?"], title: "Open Kestrel Help Window", detail: nil)
            ]
        )
    ]

    static let diagnosticsSearchableText: String = [
        "Metal GPU & Texture Cache",
        "Unified Memory Watchdog",
        "phys_footprint",
        "1,638 MiB soft",
        "2,252 MiB critical",
        "Healthy Elevated Critical",
        "384 MiB ceiling",
        "Apple Neural Engine Pack",
        "Active Library Session",
        "Reset Preview & GPU Caches",
        "Copy Diagnostics",
        "Report a Bug",
        "GitHub",
        "Keyboard Shortcuts Cheat Sheet"
    ].joined(separator: " ")

    static func searchableCorpus(for topic: KestrelHelpTopic) -> String {
        var chunks: [String] = [
            topic.rawValue,
            topic.subtitle,
            topic.searchKeywords.joined(separator: " ")
        ]
        chunks.append(contentsOf: cards(for: topic).map(\.searchableText))
        chunks.append(contentsOf: callouts(for: topic).map(\.searchableText))
        if topic == .keyboardShortcuts {
            chunks.append(contentsOf: fullShortcutGroups.map(\.searchableText))
        } else if topic == .systemDiagnostics {
            chunks.append(diagnosticsSearchableText)
        }
        return chunks.joined(separator: " ").lowercased()
    }
}

// MARK: - Searchable Kestrel Help View

/// Native macOS searchable workflow guide, keyboard reference, and live system diagnostics view
/// hosted inside the `Kestrel Help` window.
///
/// Designed in the spirit of Apple Photos Help and Pixelmator Pro, adhering to Apple's Human
/// Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines/offering-help).
public struct KestrelHelpView: View {
    @Bindable var state: KestrelAppState

    /// Creates the searchable `Kestrel Help` window content view.
    ///
    /// Args:
    ///   state: Shared `@MainActor` `KestrelAppState` coordinator.
    public init(state: KestrelAppState) {
        self.state = state
    }

    /// Deterministically filters `KestrelHelpTopic` entries matching every whitespace-separated token in `query`.
    ///
    /// Matches case-insensitively against `topic.rawValue`, `topic.subtitle`, `topic.searchKeywords`,
    /// and every structured article card title, body, callout, and shortcut entry for that topic.
    ///
    /// Args:
    ///   query: Raw user search text from the Help sidebar search field.
    ///
    /// Returns:
    ///   Matching `KestrelHelpTopic` values in canonical sidebar order, or `KestrelHelpTopic.allCases`
    ///   when the trimmed query is empty.
    public static func matchingTopics(for query: String) -> [KestrelHelpTopic] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return KestrelHelpTopic.allCases
        }
        let tokens = trimmed
            .lowercased()
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
        guard !tokens.isEmpty else {
            return KestrelHelpTopic.allCases
        }
        return KestrelHelpTopic.allCases.filter { topic in
            let corpus = KestrelHelpCatalog.searchableCorpus(for: topic)
            return tokens.allSatisfy { corpus.contains($0) }
        }
    }

    private var filteredTopics: [KestrelHelpTopic] {
        Self.matchingTopics(for: state.helpSearchQuery)
    }

    private var displayedTopic: KestrelHelpTopic? {
        if filteredTopics.contains(state.activeHelpTopic) {
            return state.activeHelpTopic
        }
        return filteredTopics.first
    }

    public var body: some View {
        HStack(spacing: 0) {
            sidebarPane
                .frame(width: 248)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.65))

            Divider()

            detailPane
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color(nsColor: .windowBackgroundColor))
        }
        .frame(minWidth: 780, minHeight: 520)
    }

    // MARK: Sidebar

    private var sidebarPane: some View {
        VStack(spacing: 0) {
            sidebarSearchField
                .padding(.horizontal, 12)
                .padding(.top, 14)
                .padding(.bottom, 10)

            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 3) {
                    if filteredTopics.isEmpty {
                        VStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .font(.title3)
                                .foregroundStyle(.tertiary)
                            Text("No Matching Topics")
                                .font(.callout.weight(.medium))
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 32)
                    } else {
                        ForEach(filteredTopics) { topic in
                            sidebarTopicRow(topic, isSelected: displayedTopic == topic)
                        }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 10)
            }

            Divider()

            HStack(spacing: 6) {
                Image(systemName: "apple.logo")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text("100% On-Device · Apple Silicon")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
        }
    }

    private var sidebarSearchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.secondary)

            TextField("Search Kestrel Help…", text: $state.helpSearchQuery)
                .textFieldStyle(.plain)
                .font(.system(size: 12.5))

            if !state.helpSearchQuery.isEmpty {
                Button {
                    state.helpSearchQuery = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Clear Help Search")
                .accessibilityLabel("Clear Help Search")
            }
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: .textBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
        )
    }

    private func sidebarTopicRow(_ topic: KestrelHelpTopic, isSelected: Bool) -> some View {
        Button {
            state.activeHelpTopic = topic
        } label: {
            HStack(spacing: 9) {
                Image(systemName: topic.systemImage)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .frame(width: 18, alignment: .center)

                Text(topic.rawValue)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.85))
                    .lineLimit(1)

                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
            )
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    // MARK: Detail Pane

    @ViewBuilder
    private var detailPane: some View {
        if let topic = displayedTopic {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    topicHeader(for: topic)

                    switch topic {
                    case .keyboardShortcuts:
                        keyboardShortcutsDetailSection
                    case .systemDiagnostics:
                        KestrelSystemDiagnosticsPane(state: state)
                    default:
                        standardTopicDetailSection(for: topic)
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 22)
            }
            .id(topic.id)
        } else {
            emptySearchStateView
        }
    }

    private var emptySearchStateView: some View {
        VStack(spacing: 12) {
            Image(systemName: "magnifyingglass.circle")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)

            Text("No Matching Help Topics")
                .font(.title3.weight(.semibold))

            Text("No workflow guides or shortcuts matched \"\(state.helpSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines))\".")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)

            Button("Clear Search") {
                state.helpSearchQuery = ""
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(32)
    }

    private func topicHeader(for topic: KestrelHelpTopic) -> some View {
        HStack(alignment: .top, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color.accentColor.opacity(0.12))
                    .frame(width: 42, height: 42)
                Image(systemName: topic.systemImage)
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(topic.rawValue)
                        .font(.title2.weight(.semibold))

                    if let badge = KestrelHelpCatalog.topicBadge(for: topic) {
                        HelpPillBadge(text: badge.label, tone: badge.tone.color)
                    }
                }

                Text(topic.subtitle)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
    }

    private func standardTopicDetailSection(for topic: KestrelHelpTopic) -> some View {
        let cards = KestrelHelpCatalog.cards(for: topic)
        let callouts = KestrelHelpCatalog.callouts(for: topic)
        let gridColumns = [
            GridItem(.flexible(minimum: 220), spacing: 14, alignment: .top),
            GridItem(.flexible(minimum: 220), spacing: 14, alignment: .top)
        ]

        return VStack(alignment: .leading, spacing: 16) {
            LazyVGrid(columns: gridColumns, alignment: .leading, spacing: 14) {
                ForEach(cards) { card in
                    HelpFeatureCardView(card: card)
                }
            }

            ForEach(callouts) { callout in
                HelpCalloutCardView(callout: callout)
            }
        }
    }

    private var keyboardShortcutsDetailSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                HelpPillBadge(
                    text: "Active Workspace: \(state.workspaceMode.rawValue)",
                    tone: .accentColor
                )
                Text("Sections relevant to your current workspace are highlighted below.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    state.showKeyboardShortcutsSheet = true
                } label: {
                    Label("Open Quick Cheat Sheet", systemImage: "keyboard")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            let columns = [
                GridItem(.flexible(minimum: 240), spacing: 14, alignment: .top),
                GridItem(.flexible(minimum: 240), spacing: 14, alignment: .top)
            ]

            LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
                ForEach(KestrelHelpCatalog.fullShortcutGroups) { group in
                    HelpShortcutSectionCard(
                        group: group,
                        isHighlighted: group.relevantModes.contains(state.workspaceMode),
                        activeModeLabel: state.workspaceMode.rawValue,
                        compact: false
                    )
                }
            }
        }
    }
}

// MARK: - Live System & Memory Diagnostics Pane

private struct KestrelSystemDiagnosticsPane: View {
    @Bindable var state: KestrelAppState

    private let softMemoryThresholdMiB: Double = 1_638.0
    private let criticalMemoryThresholdMiB: Double = 2_252.0

    var body: some View {
        let _ = KestrelHelpDiagnosticsController.shared.refreshRevision
        let _ = state.helpWindowPresentationTrigger

        TimelineView(.periodic(from: .now, by: 1.5)) { _ in
            let diagnostics = state.services.imageRenderer.renderDiagnostics()
            let footprintBytes = UnifiedMemoryWatchdog.currentPhysicalFootprintBytes()
            let footprintMiB = Double(footprintBytes) / 1_048_576.0

            VStack(alignment: .leading, spacing: 16) {
                let columns = [
                    GridItem(.flexible(minimum: 240), spacing: 14, alignment: .top),
                    GridItem(.flexible(minimum: 240), spacing: 14, alignment: .top)
                ]

                LazyVGrid(columns: columns, alignment: .leading, spacing: 14) {
                    gpuAndTextureCacheCard(diagnostics)
                    unifiedMemoryWatchdogCard(footprintMiB: footprintMiB)
                    neuralEnginePackCard
                    activeSessionCard
                }

                diagnosticsActionBar
            }
        }
    }

    private func gpuAndTextureCacheCard(_ diag: KestrelRenderDiagnostics) -> some View {
        let usedMiB = Double(diag.textureCacheBytes) / 1_048_576.0
        let ceilingMiB = max(1.0, Double(diag.textureCacheMaxBytes) / 1_048_576.0)
        let fraction = min(1.0, max(0.0, usedMiB / ceilingMiB))
        let tone: Color = fraction > 0.85 ? .orange : .accentColor

        return HelpSurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "bolt.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text("Metal GPU & Texture Cache")
                        .font(.headline)
                    Spacer()
                    HelpPillBadge(
                        text: diag.isHardwareAccelerated ? "Hardware Accelerated" : "CPU Fallback",
                        tone: diag.isHardwareAccelerated ? .green : .orange
                    )
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(diag.gpuDeviceName)
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Text("\(diag.textureCacheEntryCount) textures")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }

                    ProgressView(value: fraction)
                        .tint(tone)

                    HStack {
                        Text(String(format: "%.1f MiB used", usedMiB))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.primary)
                        Spacer()
                        Text(String(format: "%.0f MiB ceiling", ceilingMiB))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func unifiedMemoryWatchdogCard(footprintMiB: Double) -> some View {
        let health: (label: String, color: Color) = {
            if footprintMiB >= criticalMemoryThresholdMiB {
                return ("Critical", .red)
            } else if footprintMiB >= softMemoryThresholdMiB {
                return ("Elevated", .orange)
            } else {
                return ("Healthy", .green)
            }
        }()

        let fraction = min(1.0, max(0.0, footprintMiB / criticalMemoryThresholdMiB))

        return HelpSurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "memorychip")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(health.color)
                    Text("Unified Memory Watchdog")
                        .font(.headline)
                    Spacer()
                    HelpPillBadge(text: health.label, tone: health.color)
                }

                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(String(format: "%.0f MiB", footprintMiB))
                            .font(.title3.weight(.semibold).monospacedDigit())
                        Text("process phys_footprint")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                    }

                    ProgressView(value: fraction)
                        .tint(health.color)

                    HStack {
                        Text("Soft: 1,638 MiB")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("Critical: 2,252 MiB")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var neuralEnginePackCard: some View {
        let statusInfo: (badge: String, color: Color, primary: String, detail: String) = {
            switch state.modelPackStatus {
            case .notInstalled:
                return (
                    "Not Installed",
                    .secondary,
                    "BioCLIP 2.5 Offline Pack",
                    "Install the 4-part split Core ML pack from Inspector or Settings to enable local species ID."
                )
            case let .installing(stage, progress):
                let pct = Int((min(1.0, max(0.0, progress)) * 100.0).rounded())
                return (
                    "Installing · \(pct)%",
                    .accentColor,
                    stage,
                    "Preparing Apple Neural Engine compiled models locally."
                )
            case let .ready(version, aneOpFraction, storagePath):
                let anePercent = Int((min(1.0, max(0.0, aneOpFraction)) * 100.0).rounded())
                let compactPath = (storagePath as NSString).abbreviatingWithTildeInPath
                return (
                    "Ready · \(anePercent)% ANE",
                    .green,
                    "BioCLIP 2.5 (\(version))",
                    "Loaded from \(compactPath). Runs 100% offline with zero cloud uploads."
                )
            case let .failed(reason):
                return (
                    "Unavailable",
                    .red,
                    "Model Pack Error",
                    reason
                )
            }
        }()

        return HelpSurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "cpu")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(statusInfo.color)
                    Text("Apple Neural Engine Pack")
                        .font(.headline)
                    Spacer()
                    HelpPillBadge(text: statusInfo.badge, tone: statusInfo.color)
                }

                Text(statusInfo.primary)
                    .font(.subheadline.weight(.medium))

                Text(statusInfo.detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var activeSessionCard: some View {
        let retainedPreviewCount = state.focusStackResults.count + state.panoramaResults.count

        return HelpSurfaceCard {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.teal)
                    Text("Active Library Session")
                        .font(.headline)
                    Spacer()
                    HelpPillBadge(text: state.workspaceMode.rawValue, tone: .teal)
                }

                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 8),
                        GridItem(.flexible(), spacing: 8)
                    ],
                    spacing: 8
                ) {
                    sessionMetricTile(label: "Loaded Photos", value: "\(state.assets.count)")
                    sessionMetricTile(label: "Detected Groups", value: "\(state.groups.count)")
                    sessionMetricTile(label: "Merged Previews", value: "\(retainedPreviewCount)")
                    sessionMetricTile(label: "Staged Deletions", value: "\(state.stagedPhotoDeletionCount)")
                }
            }
        }
    }

    private func sessionMetricTile(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(.system(size: 16, weight: .semibold).monospacedDigit())
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.04))
        )
    }

    private var diagnosticsActionBar: some View {
        let controller = KestrelHelpDiagnosticsController.shared
        return HelpSurfaceCard {
            VStack(alignment: .leading, spacing: 11) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Cache & Troubleshooting Controls")
                        .font(.subheadline.weight(.semibold))
                    Text("Releases GPU textures, temporary RAW proxies, and cached thumbnails without touching your originals or catalog. Diagnostics exclude filenames, album names, GPS coordinates, and API keys.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 8) {
                    Button {
                        KestrelDiagnosticsReportBuilder.copyToPasteboard(state: state)
                        controller.markCopiedDiagnostics()
                        state.showTransientHUD("Copied redacted diagnostics to clipboard")
                    } label: {
                        Label(
                            controller.copiedDiagnostics ? "Copied Diagnostics" : "Copy Diagnostics",
                            systemImage: controller.copiedDiagnostics ? "checkmark" : "doc.on.doc"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)

                    Button {
                        KestrelDiagnosticsReportBuilder.openGitHubIssue(state: state)
                    } label: {
                        Label("Report a Bug…", systemImage: "ladybug")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)

                    Spacer(minLength: 4)

                    Button {
                        state.resetPreviewAndGPUCaches()
                        controller.requestImmediateRefresh()
                    } label: {
                        Label("Reset Caches", systemImage: "arrow.counterclockwise")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .help("Reset Preview & GPU Caches")

                    Button {
                        state.showKeyboardShortcutsSheet = true
                    } label: {
                        Label("Shortcuts", systemImage: "keyboard")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .help("Keyboard Shortcuts Cheat Sheet")
                }
            }
        }
    }
}

// MARK: - Keyboard Shortcuts Cheat Sheet (`?` / `⌘/`)

/// Compact, two-column macOS keyboard shortcuts cheat sheet triggered by `?` or `⌘/`.
///
/// Highlights shortcuts relevant to the currently active `WorkspaceMode` and offers 1-click access
/// to the full searchable `Kestrel Help` window per Apple's Human Interface Guidelines
/// (https://developer.apple.com/design/human-interface-guidelines/offering-help).
public struct KestrelKeyboardShortcutsSheetView: View {
    @Bindable var state: KestrelAppState

    /// Creates the compact keyboard shortcuts overlay sheet.
    ///
    /// Args:
    ///   state: Shared `@MainActor` `KestrelAppState` coordinator.
    public init(state: KestrelAppState) {
        self.state = state
    }

    public var body: some View {
        VStack(spacing: 0) {
            headerBar
                .padding(.horizontal, 20)
                .padding(.vertical, 14)

            Divider()

            HStack(alignment: .top, spacing: 14) {
                VStack(spacing: 12) {
                    ForEach(KestrelHelpCatalog.compactLeftGroups) { group in
                        HelpShortcutSectionCard(
                            group: group,
                            isHighlighted: group.relevantModes.contains(state.workspaceMode),
                            activeModeLabel: state.workspaceMode.rawValue,
                            compact: true
                        )
                    }
                }
                .frame(maxWidth: .infinity)

                VStack(spacing: 12) {
                    ForEach(KestrelHelpCatalog.compactRightGroups) { group in
                        HelpShortcutSectionCard(
                            group: group,
                            isHighlighted: group.relevantModes.contains(state.workspaceMode),
                            activeModeLabel: state.workspaceMode.rawValue,
                            compact: true
                        )
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .frame(width: 680, height: 490)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: "command.square.fill")
                .font(.title2)
                .foregroundStyle(Color.accentColor)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text("Keyboard Shortcuts")
                        .font(.headline)
                    HelpPillBadge(text: "Active: \(state.workspaceMode.rawValue)", tone: .accentColor)
                }
                Text("Press ? or ⌘/ anytime to toggle this quick reference.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Button("Open Full Help…") {
                state.showKeyboardShortcutsSheet = false
                state.openHelp(topic: nil)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)

            Button("Done") {
                state.showKeyboardShortcutsSheet = false
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.regular)
            .keyboardShortcut(.cancelAction)
        }
    }
}

// MARK: - Reusable Contextual Help Button

/// Subtle native macOS contextual `?` help button linking a specific workflow control or popover
/// directly to its corresponding `KestrelHelpTopic` inside `Kestrel Help`.
///
/// Follows Apple's Human Interface Guidelines for contextual help buttons
/// (https://developer.apple.com/design/human-interface-guidelines/offering-help).
public struct KestrelContextualHelpButton: View {
    let topic: KestrelHelpTopic
    @Bindable var state: KestrelAppState
    let tooltip: String?
    let onBeforeOpen: (() -> Void)?

    /// Creates a subtle contextual help icon button targeting a specific `KestrelHelpTopic`.
    ///
    /// Args:
    ///   topic: Destination `KestrelHelpTopic` opened in `Kestrel Help`.
    ///   state: Shared `@MainActor` `KestrelAppState` coordinator.
    ///   tooltip: Optional custom hover tooltip (defaults to `"Learn about <topic>"`).
    ///   onBeforeOpen: Optional callback executed right before presenting Help (e.g. dismissing a popover).
    public init(
        topic: KestrelHelpTopic,
        state: KestrelAppState,
        tooltip: String? = nil,
        onBeforeOpen: (() -> Void)? = nil
    ) {
        self.topic = topic
        self.state = state
        self.tooltip = tooltip
        self.onBeforeOpen = onBeforeOpen
    }

    public var body: some View {
        Button {
            onBeforeOpen?()
            state.openHelp(topic: topic)
        } label: {
            Image(systemName: "questionmark.circle")
                .font(.system(size: 13.5, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(tooltip ?? "Learn about \(topic.rawValue)")
        .accessibilityLabel("Help: \(topic.rawValue)")
    }
}

// MARK: - Reusable Visual Building Blocks

private struct HelpSurfaceCard<Content: View>: View {
    let highlighted: Bool
    @ViewBuilder let content: () -> Content

    init(highlighted: Bool = false, @ViewBuilder content: @escaping () -> Content) {
        self.highlighted = highlighted
        self.content = content
    }

    var body: some View {
        content()
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(Color(nsColor: .controlBackgroundColor).opacity(highlighted ? 0.92 : 0.72))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(
                        highlighted ? Color.accentColor.opacity(0.35) : Color.primary.opacity(0.08),
                        lineWidth: highlighted ? 1.25 : 1
                    )
            )
    }
}

private struct HelpFeatureCardView: View {
    let card: HelpFeatureCardModel

    var body: some View {
        HelpSurfaceCard {
            VStack(alignment: .leading, spacing: 9) {
                HStack(alignment: .center, spacing: 8) {
                    Image(systemName: card.icon)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(card.accent.color)
                        .frame(width: 22, height: 22)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(card.accent.color.opacity(0.14))
                        )

                    Text(card.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(2)

                    Spacer(minLength: 4)

                    if let badge = card.badge {
                        HelpPillBadge(text: badge, tone: card.accent.color)
                    }
                }

                Text(card.summary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                VStack(alignment: .leading, spacing: 5) {
                    ForEach(card.bullets, id: \.self) { bullet in
                        HStack(alignment: .top, spacing: 6) {
                            Circle()
                                .fill(card.accent.color.opacity(0.75))
                                .frame(width: 4.5, height: 4.5)
                                .padding(.top, 5)
                            Text(bullet)
                                .font(.system(size: 12))
                                .foregroundStyle(.primary.opacity(0.92))
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }

                if !card.shortcuts.isEmpty {
                    HStack(spacing: 5) {
                        ForEach(card.shortcuts, id: \.self) { key in
                            KeycapBadge(label: key)
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
    }
}

private struct HelpCalloutCardView: View {
    let callout: HelpCalloutModel

    var body: some View {
        HStack(alignment: .top, spacing: 11) {
            Image(systemName: callout.icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(callout.accent.color)
                .padding(.top, 1)

            VStack(alignment: .leading, spacing: 3) {
                Text(callout.title)
                    .font(.system(size: 13, weight: .semibold))
                Text(callout.body)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(13)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(callout.accent.color.opacity(0.08))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(callout.accent.color.opacity(0.22), lineWidth: 1)
        )
    }
}

private struct HelpShortcutSectionCard: View {
    let group: HelpShortcutGroupModel
    let isHighlighted: Bool
    let activeModeLabel: String
    let compact: Bool

    var body: some View {
        HelpSurfaceCard(highlighted: isHighlighted) {
            VStack(alignment: .leading, spacing: compact ? 7 : 9) {
                HStack(spacing: 7) {
                    Image(systemName: group.icon)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(isHighlighted ? Color.accentColor : Color.secondary)

                    Text(group.title)
                        .font(.system(size: compact ? 12.5 : 13.5, weight: .semibold))

                    Spacer(minLength: 4)

                    if isHighlighted {
                        HelpPillBadge(text: activeModeLabel, tone: .accentColor)
                    }
                }

                VStack(alignment: .leading, spacing: compact ? 5 : 7) {
                    ForEach(group.rows) { row in
                        HStack(alignment: .center, spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(row.title)
                                    .font(.system(size: compact ? 11.5 : 12, weight: .medium))
                                    .lineLimit(1)
                                if !compact, let detail = row.detail {
                                    Text(detail)
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(2)
                                }
                            }

                            Spacer(minLength: 6)

                            HStack(spacing: 3) {
                                ForEach(Array(row.keys.enumerated()), id: \.offset) { _, key in
                                    KeycapBadge(label: key)
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

private struct HelpPillBadge: View {
    let text: String
    let tone: Color

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(tone)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(
                Capsule(style: .continuous)
                    .fill(tone.opacity(0.13))
            )
    }
}

private struct KeycapBadge: View {
    let label: String

    var body: some View {
        Text(label)
            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
            .foregroundStyle(.primary)
            .padding(.horizontal, 5.5)
            .padding(.vertical, 2.5)
            .background(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .fill(Color(nsColor: .textBackgroundColor))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.9)
            )
            .shadow(color: Color.black.opacity(0.06), radius: 0.5, y: 0.75)
    }
}
