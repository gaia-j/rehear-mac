import SwiftUI

@main
struct AudioReplayApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuContentView()
                .environment(appDelegate.model)
        } label: {
            MenuBarLabel(model: appDelegate.model)
        }
        .menuBarExtraStyle(.window)

        Settings {
            SettingsView()
                .environment(appDelegate.model)
        }
    }
}

private struct MenuBarLabel: View {
    let model: AppModel

    var body: some View {
        let text = model.menuBarText
        HStack(spacing: 4) {
            if let symbol = model.menuBarSymbol {
                Image(systemName: symbol)
            } else {
                // "Sound Recall" symbol (wave inside a return loop) as a monochrome template;
                // macOS tints it for the menu bar.
                Image("RehearMenu16")
                    .renderingMode(.template)
            }
            if !text.isEmpty {
                Text(text).monospacedDigit()
            }
        }
        .accessibilityLabel(Brand.name)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = AppModel()

    func applicationDidFinishLaunching(_ notification: Notification) {
        // LSUIElement keeps the app out of the Dock; enforce accessory policy as well.
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationWillTerminate(_ notification: Notification) {
        model.shutdown()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
