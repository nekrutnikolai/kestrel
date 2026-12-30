import AppKit
import KestrelCore
import KestrelUI
import SwiftUI

/// Application delegate supporting folder and RAW file drag-and-drop onto Kestrel's macOS Dock icon.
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
}

/// Main macOS SwiftUI entry point for Kestrel.
///
/// Exposes standard macOS Menu Bar commands (`File`, `View`, `Photo`, and `Settings` `⌘,`)
/// aligned with Apple's Human Interface Guidelines
/// (https://developer.apple.com/design/human-interface-guidelines).
/// Unmodified single-key culling shortcuts (`P`, `X`, `U`, `F`, `Z`, `I`, `Space`, arrows)
/// are handled by `KestrelAppState`'s window-level non-text key monitor so they work reliably
/// across sidebar/filmstrip/canvas clicks while never hijacking text fields.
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
            }

            CommandGroup(after: .toolbar) {
                Button(appState.showInspector ? "Hide Info Inspector" : "Show Info Inspector") {
                    appState.showInspector.toggle()
                }
                .keyboardShortcut("i", modifiers: [.command, .option])

                Button("Actual Size (1:1)") {
                    appState.toggleZoom100()
                }
                .keyboardShortcut("1", modifiers: [.command])

                Button("Zoom to Fit") {
                    appState.resetViewportTransform()
                }
                .keyboardShortcut("0", modifiers: [.command])

                Button("Toggle Focus Peaking") {
                    appState.showFocusPeaking.toggle()
                }
                .keyboardShortcut("f", modifiers: [.command, .control])
            }

            CommandMenu("Photo") {
                Button("Mark as Pick") {
                    appState.setPickState(.picked, advance: true)
                }
                .keyboardShortcut("p", modifiers: [.command, .option])

                Button("Mark as Reject") {
                    appState.setPickState(.rejected, advance: true)
                }
                .keyboardShortcut("x", modifiers: [.command, .option])

                Button("Clear Flag") {
                    appState.setPickState(.undecided)
                }
                .keyboardShortcut("u", modifiers: [.command, .option])

                Divider()

                Button("Previous Photo") {
                    appState.selectAdjacentAsset(offset: -1)
                }
                .keyboardShortcut("[", modifiers: [.command])

                Button("Next Photo") {
                    appState.selectAdjacentAsset(offset: 1)
                }
                .keyboardShortcut("]", modifiers: [.command])
            }
        }

        Settings {
            KestrelSettingsView(state: appState)
        }
    }
}
