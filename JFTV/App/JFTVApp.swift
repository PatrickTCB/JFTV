import SwiftUI

@main
struct JFTVApp: App {
    // The service graph belongs to ``AppServices``, the process-wide owner,
    // and the scene hands its instances to the environment.
    private let services = AppServices.shared

    var body: some Scene {
        WindowGroup {
            RootContainerView()
                .environment(services.session)
                .environment(services.managedPlaylists)
        }
    }
}
