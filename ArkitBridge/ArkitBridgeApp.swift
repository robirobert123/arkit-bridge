import SwiftUI

@main
struct ArkitBridgeApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            ContentView().environmentObject(model)
                // Keep the screen on while the app is in front: iOS suspends it on auto-lock and the USB stream stops.
                // Set again on every activation, since the call in init can come before the scene exists.
                .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
                    UIApplication.shared.isIdleTimerDisabled = true
                }
        }
    }
}

final class AppModel: ObservableObject {
    static let port: UInt16 = 8765

    @Published var status = "Starting…"
    @Published var client = false
    @Published var fps = 0
    @Published var body = false

    let server = BridgeServer(port: AppModel.port)
    lazy var sensors = SensorSession(server: server)

    init() {
        server.onClientChange = { [weak self] v in DispatchQueue.main.async { self?.client = v } }
        server.onConnect = { [weak self] in
            guard let self else { return }
            self.server.send(self.sensors.helloMessage(), text: true) {}
        }
        server.onMessage = { [weak self] data in
            guard let self, self.sensors.handleCommand(data) else { return }
            DispatchQueue.main.async { self.announceMode() }
        }
        sensors.onStatus = { [weak self] s in DispatchQueue.main.async { self?.status = s } }
        sensors.onFPS = { [weak self] f, b in DispatchQueue.main.async { self?.fps = f; self?.body = b } }
        do { try server.start() } catch { status = "Server error: \(error.localizedDescription)" }
        sensors.start()
        UIApplication.shared.isIdleTimerDisabled = true
    }

    @Published var mode = SensorSession.Mode.body

    func setMode(_ m: SensorSession.Mode) {
        sensors.setMode(m)
        announceMode()
    }

    /// Runs on main after a mode change: updates the picker and tells the computer what is available now.
    func announceMode() {
        mode = sensors.mode
        server.send(sensors.helloMessage(), text: true) {}
    }
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        VStack(spacing: 18) {
            Text("ARKit Bridge").font(.largeTitle.bold())
            Text(model.status).multilineTextAlignment(.center).foregroundStyle(.secondary)
            Label(model.client ? "Computer connected" : "Waiting for a computer on USB", systemImage: model.client ? "cable.connector" : "cable.connector.slash")
                .foregroundStyle(model.client ? .green : .orange)
            Picker("Mode", selection: Binding(get: { model.mode }, set: { model.setMode($0) })) {
                Text("Body 3D").tag(SensorSession.Mode.body)
                Text("LiDAR").tag(SensorSession.Mode.lidar)
            }
            .pickerStyle(.segmented)
            if model.client {
                Text("\(model.fps) fps · body \(model.body ? "tracked" : "not found")").monospacedDigit()
            }
            Text("Point the back camera at a person.\nOn the computer: a USB tunnel to port \(AppModel.port) (iproxy or usbmuxd)")
                .font(.footnote).multilineTextAlignment(.center).foregroundStyle(.secondary)
        }
        .padding(28)
    }
}
