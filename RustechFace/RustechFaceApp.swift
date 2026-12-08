import SwiftUI

@main
struct RustechFaceApp: App {
    @StateObject private var robot = RobotController()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(robot)
                .environmentObject(robot.settings)
                .environmentObject(robot.commands)
                .environmentObject(robot.camera)
                .statusBar(hidden: true)
                .onAppear {
                    UIApplication.shared.isIdleTimerDisabled = true
                    robot.start()
                }
                .onChange(of: scenePhase) { phase in
                    // Pagbalik mula background: i-activate ulit ang audio at mic.
                    if phase == .active { robot.sceneBecameActive() }
                }
        }
    }
}
