import SwiftUI
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        application.isIdleTimerDisabled = true
        return true
    }

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        return .landscape
    }
}

@main
struct RustechApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var robot = RobotController()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(robot)
                .preferredColorScheme(.dark)
                .statusBarHidden(true)
                .onAppear { robot.start() }
                .onChange(of: scenePhase) { phase in
                    if phase == .active {
                        UIApplication.shared.isIdleTimerDisabled = true
                        robot.mic.restart(reason: "app active")
                    }
                }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var robot: RobotController
    @ObservedObject private var settings = SettingsStore.shared
    @State private var showMenu = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if settings.showEyes {
                RoboEyesView(engine: robot.eyes)
                    .ignoresSafeArea()
            } else {
                CameraPreview(session: robot.camera.session)
                    .ignoresSafeArea()
            }

            // Status chip sa taas
            VStack {
                HStack(spacing: 8) {
                    Circle()
                        .fill(robot.esp32Connected ? Color.green : Color.red)
                        .frame(width: 10, height: 10)
                    Text(robot.status)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white)
                        .lineLimit(1)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 7)
                .background(Capsule().fill(Color.black.opacity(0.55)))
                .overlay(Capsule().stroke(Color(red: 0, green: 0.9, blue: 0.78).opacity(0.5), lineWidth: 1))
                .padding(.top, 10)
                Spacer()
            }

            // Menu button
            VStack {
                Spacer()
                HStack {
                    Spacer()
                    Button(action: { showMenu = true }) {
                        Text("☰")
                            .font(.system(size: 22, weight: .bold))
                            .foregroundColor(.black)
                            .frame(width: 52, height: 52)
                            .background(Circle().fill(Color(red: 0, green: 0.9, blue: 0.78)))
                    }
                    .padding(.trailing, 20)
                    .padding(.bottom, 16)
                }
            }

            if let img = robot.photoPreview {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFit()
                    .padding(30)
                    .background(Color.black.opacity(0.85))
                    .ignoresSafeArea()
            }
        }
        .persistentSystemOverlays(.hidden)
        .sheet(isPresented: $showMenu) {
            MenuView()
                .environmentObject(robot)
        }
    }
}
