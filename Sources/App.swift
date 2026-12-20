import SwiftUI

@main struct PhoneBackupApp: App {
    @StateObject private var model = Model()
    @StateObject private var releases = ReleaseCheck()
    private let shortcut = ApplicationsShortcut()

    var body: some Scene {
        Window("iPhone Photos Backup", id:"backup") {
            Interface(model:model,devices:model.devices,releases:releases,homebrew:shortcut != nil).onAppear {
                model.start()
                if let shortcut { Task.detached { try? shortcut.install(automatic:true) } }
            }
                .task { await model.resumeCameraIfRequested() }
                .task { await releases.monitor() }
                .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)) { _ in
                    model.stop()
                    model.devices.open(nil)
                }
        }.defaultSize(width:1010,height:680).windowResizability(.contentMinSize)
        .commands {
            CommandGroup(after:.appInfo) {
                Button("Check for Updates…") {
                    releases.showingDetails = true
                    Task { await releases.check() }
                }
                if let shortcut {
                    Button("Add to Applications") {
                        do { try shortcut.install(automatic:false) }
                        catch { NSAlert(error:error).runModal() }
                    }
                }
            }
        }
    }
}
