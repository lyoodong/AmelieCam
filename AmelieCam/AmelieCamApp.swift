import SwiftUI

@main
struct AmelieCamApp: App {
    var body: some Scene {
        WindowGroup {
            CameraScreen()
                .preferredColorScheme(.dark)
                .statusBarHidden()
        }
    }
}
