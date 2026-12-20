import SwiftUI

// Separate executable and bundle identifier. The Homebrew app, its camera
// session and its resume log are independent of this experimental reader.
@main struct AFCApp: App {
    @StateObject private var model = Model()
    @StateObject private var releases = ReleaseCheck()
    @State private var started = false
    private let phone = Device(id:"afc",name:"iPhone or iPad · AFC",icon:"iphone",load:{ try AFCReader().scan() })

    var body: some Scene {
        Window("iPhone Photos Backup · AFC",id:"afc") {
            Interface(model:model,devices:model.devices,releases:releases,homebrew:false)
                .task { await launch() }
                .task { await monitor() }
                .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)) { _ in
                    model.stop()
                }
        }.defaultSize(width:1010,height:680).windowResizability(.contentMinSize)
    }

    @MainActor private func launch() async {
        guard !started else { return }
        started = true
        model.start(alternate:phone)
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of:"--afc-backup"), i+2 < args.count,
              args[i+2].hasPrefix("/") else { return }
        let destination = URL(fileURLWithPath:args[i+2],isDirectory:true)
        let expected = "afc:" + args[i+1]
        model.select(phone)
        while model.scanning || model.testing {
            guard model.output == nil, model.source?.id == phone.id else { return }
            do { try await Task.sleep(for:.milliseconds(200)) } catch { return }
        }
        guard model.catalog.sourceID == expected, model.total > 0, !model.attempted, model.output == nil,
              !Task.isCancelled, NSRunningApplication.runningApplications(withBundleIdentifier:
                "com.carlosguerrero.iphone-photo-backup").isEmpty else { return }
        await model.startAfterSpeedCheck(in:destination,requireCheckpoint:false)
    }

    // Local aggregate progress only. Keep filenames and device identifiers out.
    @MainActor private func monitor() async {
        let dir = URL.applicationSupportDirectory.appending(path:"iPhone Photos Backup")
        try? FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        while !Task.isCancelled {
            let row: [String:Any] = [
                "observed":Date().ISO8601Format(), "pid":ProcessInfo.processInfo.processIdentifier,
                "scanning":model.scanning,"testing":model.testing,"phase":String(describing:model.phase),
                "total":model.total,"saved":model.done,"copied":model.copied,"existing":model.existing,
                "failed":model.failed,"issues":model.issues.count,"bytes":model.bytes
            ]
            if let data = try? JSONSerialization.data(withJSONObject:row,options:.sortedKeys) {
                try? data.write(to:dir.appending(path:"afc-status.json"),options:.atomic)
            }
            do { try await Task.sleep(for:.seconds(10)) } catch { return }
        }
    }
}
