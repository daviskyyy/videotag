import SwiftUI

@main
struct VideotagApp: App {
    var body: some Scene {
        WindowGroup("Videotag") { LibraryView() }.defaultSize(width: 1260, height: 820)
    }
}
