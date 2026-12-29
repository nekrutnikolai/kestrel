import KestrelCore
import KestrelUI
import SwiftUI

/// Main macOS SwiftUI entry point for Kestrel.
///
/// Exposes standard macOS Menu Bar commands and single-key triage shortcuts
/// aligned with Apple's Human Interface Guidelines
/// (https://developer.apple.com/design/human-interface-guidelines).
@main
struct KestrelApp: App {
    private let appState = KestrelAppState()

    var body: some Scene {
        WindowGroup("Kestrel") {
            KestrelRootView(state: appState)
                .frame(minWidth: 960, minHeight: 620)
        }
        .defaultSize(width: 1320, height: 840)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Shoot Folder…") {
                    appState.promptOpenFolder()
                }
                .keyboardShortcut("o", modifiers: [.command])

                Button("Connect Apple Photos Library") {
                    Task { await appState.connectPhotosLibrary() }
                }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            }

            CommandMenu("Photo") {
                Button("Pick") {
                    appState.setPickState(.picked, advance: true)
                }
                .keyboardShortcut("p", modifiers: [])

                Button("Reject") {
                    appState.setPickState(.rejected, advance: true)
                }
                .keyboardShortcut("x", modifiers: [])

                Button("Clear Flag") {
                    appState.setPickState(.undecided)
                }
                .keyboardShortcut("u", modifiers: [])

                Divider()

                Button("Previous Photo") {
                    appState.selectAdjacentAsset(offset: -1)
                }
                .keyboardShortcut(.leftArrow, modifiers: [])

                Button("Next Photo") {
                    appState.selectAdjacentAsset(offset: 1)
                }
                .keyboardShortcut(.rightArrow, modifiers: [])
            }

            CommandMenu("Canvas") {
                Button("Toggle Focus Peaking") {
                    appState.showFocusPeaking.toggle()
                }
                .keyboardShortcut("f", modifiers: [])

                Button("Toggle Zoom (Fit / 100%)") {
                    appState.toggleZoom100()
                }
                .keyboardShortcut("z", modifiers: [])

                Button("Reset View") {
                    appState.resetViewportTransform()
                    appState.exposureEV = 0
                }
                .keyboardShortcut("0", modifiers: [.command])
            }
        }
    }
}
