import SwiftUI

@main struct PhoneBackupApp: App {
    @StateObject private var model = Model()
    var body: some Scene {
        Window("iPhone Photos Backup", id:"backup") {
            Interface(model:model,devices:model.devices).onAppear { model.start() }
                .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)) { _ in
                    model.stop()
                    model.devices.open(nil)
                }
        }.defaultSize(width:1010,height:680).windowResizability(.contentMinSize)
    }
}
