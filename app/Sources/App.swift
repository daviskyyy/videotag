import SwiftUI

@main
struct VideotagApp: App {
    var body: some Scene {
        WindowGroup("Videotag") { LibraryView() }
            .windowStyle(.titleBar)
            .windowToolbarStyle(.unified(showsTitle: false))
            .defaultSize(width: 1260, height: 820)
            .commands { AppCommands() }
        Settings { AppSettingsView() }
        Window("关于 Videotag", id: "about") { AboutView() }.windowResizability(.contentSize)
        Window("Videotag 使用帮助", id: "help") { AppHelpView() }.windowResizability(.contentSize)
    }
}
