import AppKit
import KestrelCore
import KestrelUI
import SwiftUI

/// Application delegate supporting folder and RAW file drag-and-drop onto Kestrel's macOS Dock icon
/// and quit confirmation for staged Apple Photos deletions per Apple's Human Interface Guidelines
/// (https://developer.apple.com/design/human-interface-guidelines).
@MainActor
final class KestrelAppDelegate: NSObject, NSApplicationDelegate {
    var appState: KestrelAppState?

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let first = urls.first, let appState else { return }
        var isDir: ObjCBool = false
        if FileManager.default.fileExists(atPath: first.path, isDirectory: &isDir) {
            let folder = isDir.boolValue ? first : first.deletingLastPathComponent()
            appState.openFolder(folder)
        }
    }

    /// Prompts before quitting when staged Apple Photos deletions are pending, offering a single
    /// macOS Photos confirmation commit, deferral to the next session, or cancel per Apple's Human
    /// Interface Guidelines (https://developer.apple.com/design/human-interface-guidelines).
    ///
    /// Args:
    ///   sender: Terminating `NSApplication` instance.
    ///
    /// Returns:
    ///   `.terminateNow` when no staged deletions remain or the user keeps them staged,
    ///   `.terminateLater` while committing staged deletions asynchronously, or `.terminateCancel`.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let appState, appState.stagedPhotoDeletionCount > 0 else {
            return .terminateNow
        }

        let count = appState.stagedPhotoDeletionCount
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Delete \(count) Staged \(count == 1 ? "Photo" : "Photos") Before Quitting?"
        alert.informativeText = "You have \(count) staged Apple Photos \(count == 1 ? "deletion" : "deletions"). Commit them now in a single Apple Photos confirmation, or keep them staged for your next session."
        alert.addButton(withTitle: "Delete from Photos & Quit")
        alert.addButton(withTitle: "Keep Staged & Quit")
        alert.addButton(withTitle: "Cancel")

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            Task { @MainActor in
                let deletedCount = await appState.commitStagedPhotoDeletions()
                let shouldTerminate = deletedCount > 0 || appState.stagedPhotoDeletionCount == 0
                sender.reply(toApplicationShouldTerminate: shouldTerminate)
            }
            return .terminateLater
        case .alertSecondButtonReturn:
            return .terminateNow
        default:
            return .terminateCancel
        }
    }
}

/// Main macOS SwiftUI entry point for Kestrel.
///
/// Exposes standard macOS Menu Bar commands (`File`, `Edit` Undo/Redo, `View` Gallery/Loupe/Insights,
/// `Photo`, and `Settings` `⌘,`) aligned with Apple's Human Interface Guidelines
/// (https://developer.apple.com/design/human-interface-guidelines).
@main
struct KestrelApp: App {
    @NSApplicationDelegateAdaptor(KestrelAppDelegate.self) private var appDelegate
    private let appState = KestrelAppState(bootstrapFactory: {
        await LiveServicesFactory.buildAsync()
    })

    init() {
        appDelegate.appState = appState
    }

    var body: some Scene {
        WindowGroup("Kestrel") {
            KestrelRootView(state: appState)
                .frame(minWidth: 980, minHeight: 620)
        }
        .defaultSize(width: 1360, height: 860)
        .commands {
            CommandGroup(after: .newItem) {
                Button("Open Shoot Folder…") {
                    appState.promptOpenFolder()
                }
                .keyboardShortcut("o", modifiers: [.command])

                Button("Connect Apple Photos Library") {
                    Task { await appState.connectPhotosLibrary() }
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])

                Divider()

                Button("Export Favorites & Masters…") {
                    appState.showExportPopover = true
                }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(appState.assets.isEmpty)
            }

            CommandGroup(replacing: .undoRedo) {
                Button("Undo") {
                    appState.undoManager.undo()
                }
                .keyboardShortcut("z", modifiers: [.command])
                .disabled(!appState.undoManager.canUndo)

                Button("Redo") {
                    appState.undoManager.redo()
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .disabled(!appState.undoManager.canRedo)
            }

            CommandGroup(after: .textEditing) {
                Button("Find Photos…") {
                    appState.focusSearchField()
                }
                .keyboardShortcut("f", modifiers: [.command])
                .disabled(appState.assets.isEmpty)
            }

            CommandGroup(after: .toolbar) {
                Button("Gallery") {
                    appState.workspaceMode = .gallery
                }
                .keyboardShortcut("1", modifiers: [.command])
                .disabled(appState.assets.isEmpty)

                Button("Loupe") {
                    appState.workspaceMode = .loupe
                }
                .keyboardShortcut("2", modifiers: [.command])
                .disabled(appState.assets.isEmpty)

                Button("Insights & Map") {
                    appState.workspaceMode = .insights
                }
                .keyboardShortcut("3", modifiers: [.command])
                .disabled(appState.assets.isEmpty)

                Divider()

                Button(appState.showInspector ? "Hide Info Inspector" : "Show Info Inspector") {
                    appState.showInspector.toggle()
                }
                .keyboardShortcut("i", modifiers: [.command, .option])

                Button(appState.isCompareModeActive ? "Exit 2-Up Compare" : "2-Up Compare") {
                    appState.isCompareModeActive.toggle()
                    if appState.isCompareModeActive {
                        appState.workspaceMode = .loupe
                    }
                }
                .keyboardShortcut("c", modifiers: [.command, .option])
                .disabled((appState.selectedGroup?.count ?? 0) < 2)

                Button("Actual Size (1:1)") {
                    appState.toggleZoom100()
                }
                .keyboardShortcut("1", modifiers: [.command, .option])

                Button("Zoom In") {
                    let current = max(appState.zoomScale, 1.0)
                    let maxZoom = max(16.0, appState.true100PercentZoomScale() * 2.0)
                    let next = min(maxZoom, max(1.0, current * 1.25))
                    appState.zoomScale = next
                    if next > 1.05 {
                        appState.upgradeToFullSensorIfNeeded()
                    }
                }
                .keyboardShortcut("=", modifiers: [.command])
                .disabled(appState.assets.isEmpty || appState.workspaceMode != .loupe)

                Button("Zoom Out") {
                    let current = max(appState.zoomScale, 1.0)
                    let next = max(1.0, current / 1.25)
                    appState.zoomScale = next
                    if next <= 1.005 {
                        appState.panOffset = .zero
                    } else {
                        let maxPan = max(0.0, next - 1.0)
                        appState.panOffset = SIMD2<Float>(
                            max(-maxPan, min(maxPan, appState.panOffset.x)),
                            max(-maxPan, min(maxPan, appState.panOffset.y))
                        )
                    }
                }
                .keyboardShortcut("-", modifiers: [.command])
                .disabled(appState.assets.isEmpty || appState.workspaceMode != .loupe)

                Button("Zoom to Fit") {
                    appState.resetViewportTransform()
                }
                .keyboardShortcut("0", modifiers: [.command])

                Button("Toggle Focus Peaking") {
                    appState.showFocusPeaking.toggle()
                }
                .keyboardShortcut("f", modifiers: [.command, .option])
            }

            CommandMenu("Photos") {
                Button(appState.selectedAsset?.isFavorite == true ? "Unfavorite" : "Toggle Favorite") {
                    appState.toggleFavorite()
                }
                .keyboardShortcut(".", modifiers: [.command, .option])
                .disabled(appState.assets.isEmpty || appState.isAnyModalPopoverOpen)

                Divider()

                Button("Identify Wildlife in Current Photo") {
                    appState.identifyWildlifeInSelectedPhoto()
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])
                .disabled(appState.selectedAsset == nil)

                Button("Identify Wildlife in Current View") {
                    appState.scanUnscannedWildlife(automaticBackground: false)
                }
                .keyboardShortcut("i", modifiers: [.command, .option, .shift])
                .disabled(appState.groups.isEmpty || appState.isScanningWildlife)

                Divider()

                Button("Previous Photo") {
                    appState.selectAdjacentAsset(offset: -1)
                }
                .keyboardShortcut("[", modifiers: [.command])
                .disabled(appState.assets.isEmpty)

                Button("Next Photo") {
                    appState.selectAdjacentAsset(offset: 1)
                }
                .keyboardShortcut("]", modifiers: [.command])
                .disabled(appState.assets.isEmpty)

                Divider()

                Button("Keep Only Current Frame") {
                    if appState.isCompareModeActive {
                        LoupeCompareController.shared(for: appState).keepWinnerAndDeleteRest(
                            state: appState,
                            confirmLocalTrash: appState.confirmLocalTrashWithDialog
                        )
                    } else {
                        appState.triggerKeepOnlySelectedInGroup(confirmLocalTrash: appState.confirmLocalTrashWithDialog)
                    }
                }
                .keyboardShortcut(.delete, modifiers: [.option])
                .disabled(
                    appState.workspaceMode != .loupe
                        || (appState.selectedGroup?.count ?? 0) < 2
                        || appState.isAnyModalPopoverOpen
                        || appState.isSearchFieldFocused
                )

                Button(appState.workspaceMode == .gallery ? "Delete Group…" : "Delete Photo…") {
                    appState.deleteSelectedPhotoOrGroup(confirmLocalTrash: appState.confirmLocalTrashWithDialog)
                }
                .disabled(
                    appState.assets.isEmpty
                        || appState.isAnyModalPopoverOpen
                        || appState.isSearchFieldFocused
                        || (appState.workspaceMode == .gallery && appState.selectedGroup == nil)
                        || (appState.workspaceMode != .gallery && appState.selectedAsset == nil)
                )

                Divider()

                Button("Empty Staged Trash (\(appState.stagedPhotoDeletionCount))…") {
                    appState.triggerCommitStagedPhotoDeletions()
                }
                .keyboardShortcut(.delete, modifiers: [.command, .shift])
                .disabled(
                    appState.stagedPhotoDeletionCount == 0
                        || appState.isCommittingStagedDeletions
                )

                Button("Restore Staged Trash") {
                    appState.restoreStagedPhotoDeletions()
                }
                .disabled(
                    appState.stagedPhotoDeletionCount == 0
                        || appState.isCommittingStagedDeletions
                )
            }

            CommandGroup(replacing: .help) {
                Button("Kestrel Help") {
                    appState.openHelp(topic: nil)
                }
                .keyboardShortcut("?", modifiers: [.command])

                Button("Keyboard Shortcuts") {
                    appState.toggleKeyboardShortcutsSheet()
                }
                .keyboardShortcut("/", modifiers: [.command])

                Divider()

                Button("Quick Triage & Staged Trash Guide") {
                    appState.openHelp(topic: .quickTriage)
                }

                Button("Focus Stacking Guide") {
                    appState.openHelp(topic: .focusStacking)
                }

                Button("Panorama Stitching Guide") {
                    appState.openHelp(topic: .panoramaStitching)
                }

                Button("Wildlife & Plant ID Guide") {
                    appState.openHelp(topic: .wildlifeSpeciesID)
                }

                Divider()

                Button("System & Memory Diagnostics…") {
                    appState.openHelp(topic: .systemDiagnostics)
                }

                Button("Copy Diagnostics") {
                    KestrelDiagnosticsReportBuilder.copyToPasteboard(state: appState)
                    appState.showTransientHUD("Copied redacted diagnostics to clipboard")
                }

                Button("Report a Bug on GitHub…") {
                    KestrelDiagnosticsReportBuilder.openGitHubIssue(state: appState)
                }
            }
        }

        Settings {
            KestrelSettingsView(state: appState)
        }
    }
}
