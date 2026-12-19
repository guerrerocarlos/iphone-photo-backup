import SwiftUI

private let ink = Color(red:0.28,green:0.36,blue:0.96)
private let mint = Color(red:0.02,green:0.64,blue:0.47)

private struct Eyebrow: View {
    let text: String
    init(_ text:String) { self.text = text }
    var body: some View {
        Text(text.uppercased()).font(.system(size:10,weight:.bold)).tracking(1.2).foregroundStyle(.secondary)
    }
}

struct Interface: View {
    @ObservedObject var model: Model
    @ObservedObject var devices: Devices
    @Environment(\.colorScheme) var scheme
    @State private var keyboardNavigation = false
    @State private var keyMonitor: Any?
    var card: Color { scheme == .dark ? Color(white:0.16) : .white }
    var background: Color { scheme == .dark ? Color(white:0.105) : Color(red:0.96,green:0.97,blue:0.99) }

    func deviceRow(_ device: Device) -> some View {
        let selected = device.id == model.source?.id
        return Button { model.select(device) } label: {
            HStack(spacing:10) {
                Image(systemName:device.icon).frame(width:20).font(.system(size:17,weight:.medium))
                Text(device.name).lineLimit(1).font(.system(size:13,weight:.medium))
                Spacer()
                if selected { Image(systemName:"checkmark").font(.caption.bold()) }
            }.padding(.horizontal,10).frame(height:42).contentShape(Rectangle())
                .foregroundStyle(selected ? Color.white : Color.primary)
                .background(selected ? ink : Color.clear,in:RoundedRectangle(cornerRadius:9))
        }.buttonStyle(.plain).disabled(model.running && !selected).help(device.url?.path ?? device.name)
    }

    var sidebar: some View {
        VStack(alignment:.leading,spacing:16) {
            HStack {
                Eyebrow("Sources")
                Spacer()
                Button {
                    devices.listVolumes()
                    if let current = model.source { model.select(current) }
                } label: { Image(systemName:"arrow.clockwise") }.buttonStyle(.plain)
                    .help("Refresh devices and media").disabled(model.running)
            }.padding(.horizontal,8)
            ScrollView {
                VStack(alignment:.leading,spacing:4) {
                    ForEach(devices.cameras + devices.volumes) { device in deviceRow(device) }
                    if model.source?.id == "folder", let source = model.source { deviceRow(source) }
                    if devices.cameras.isEmpty && devices.volumes.isEmpty && model.source == nil {
                        Text("No devices connected").font(.callout).foregroundStyle(.secondary).padding(8)
                    }
                    Button { model.choose(input:true) } label: {
                        Label("Choose folder…",systemImage:"folder.badge.plus").frame(height:32)
                    }.padding(.leading,10).buttonStyle(.plain).foregroundStyle(.secondary).disabled(model.running)
                }
            }
            VStack(alignment:.leading,spacing:11) {
                Image(systemName:"cable.connector").font(.title2).foregroundStyle(.secondary)
                Text("Connecting an iPhone").font(.system(size:12,weight:.semibold))
                Text("Connect with a cable, unlock your iPhone and tap Trust if prompted. Keep it unlocked during backup.")
                    .font(.system(size:12)).foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal:false,vertical:true)
            }.padding(10)
        }.padding(.horizontal,14).padding(.vertical,22).frame(width:225).background(card)
    }

    var destination: some View {
        HStack(spacing:14) {
            Image(systemName:"externaldrive.fill").font(.title2).foregroundStyle(ink)
                .frame(width:44,height:44).background(ink.opacity(0.1),in:RoundedRectangle(cornerRadius:12))
            VStack(alignment:.leading,spacing:5) {
                Eyebrow("Back up to")
                Text(model.output?.path ?? "Choose a destination folder").truncationMode(.middle)
                    .lineLimit(1).font(.system(size:14,weight:.semibold))
                    .help(model.output?.path ?? "Choose a folder on a backup drive")
            }
            Spacer()
            if let available = model.space {
                Text(sizeText(available)+" free").font(.caption)
                    .foregroundStyle(available < model.catalog.bytes-model.bytes ? Color.orange : .secondary)
            }
            if let url = model.output {
                Button { NSWorkspace.shared.open(url) } label: { Image(systemName:"folder") }.help("Show in Finder")
            }
            Button(model.output == nil ? "Choose…" : "Change…") { model.choose(input:false) }.disabled(model.running)
        }.padding(16).background(card,in:RoundedRectangle(cornerRadius:14))
    }

    func speedLabel(_ title: String, _ sample: SpeedSample, icon: String) -> some View {
        HStack(spacing:6) {
            Label(title, systemImage:icon).foregroundStyle(.secondary)
            Text(sample.label).fontWeight(.semibold).monospacedDigit()
                .foregroundStyle(sample.slow || sample.rate == nil ? Color.orange : Color.primary)
        }.fixedSize()
    }

    var progress: some View {
        VStack(alignment:.leading,spacing:15) {
            HStack(spacing:10) {
                if model.scanning || model.speedPhase == .reading || model.speedPhase == .writing { ProgressView().controlSize(.small) }
                Text(model.status).font(.system(size:18,weight:.semibold)).lineLimit(2)
                Spacer()
                if model.total > 0 {
                    Text("\(model.done.formatted()) / \(model.total.formatted())").monospacedDigit().foregroundStyle(.secondary)
                    Text("\(Int(100*model.fraction))%").font(.system(size:22,weight:.bold,design:.rounded)).monospacedDigit()
                }
            }
            GeometryReader { proxy in
                ZStack(alignment:.leading) {
                    Capsule().fill(Color.secondary.opacity(0.14))
                    Capsule().fill(LinearGradient(colors:[ink,Color(red:0.17,green:0.68,blue:0.97)],startPoint:.leading,endPoint:.trailing))
                        .frame(width:proxy.size.width*model.fraction)
                }
            }.frame(height:9)
            if let speeds = model.speeds {
                HStack(spacing:22) {
                    speedLabel("Source read", speeds.read, icon:"arrow.up.circle")
                    speedLabel("Destination write", speeds.write, icon:"arrow.down.circle")
                    if speeds.read.small { Text("Small sample").foregroundStyle(.secondary) }
                }.font(.callout).help("Short speed estimates before backup. Rates below 10 MB/s are flagged for samples of at least 1 MiB.")
            }
            HStack {
                if model.attempted { Text(model.summary).font(.callout).foregroundStyle(.secondary) }
                else { Text("Original files stay on the source.").foregroundStyle(.secondary) }
                Spacer()
                if !model.issues.isEmpty {
                    Button("Issues (\(model.issues.count))") { model.showIssues = true }
                }
                Picker("Workers",selection:$model.workers) {
                    ForEach(1...8,id:\.self) { Text("\($0)").tag($0) }
                }.fixedSize().disabled(model.running).help("Simultaneous transfers. Try one if the device is busy.")
                if model.running {
                    Button("Stop",role:.destructive) { model.stop() }.controlSize(.large).disabled(model.stopping)
                } else {
                    Button(model.attempted ? "Back Up Again" : "Start Backup") { model.run() }
                        .controlSize(.large).buttonStyle(.borderedProminent).tint(ink).disabled(!model.canStart)
                }
            }
        }.padding(19).background(card,in:RoundedRectangle(cornerRadius:14))
    }

    func fileRow(_ row: Activity) -> some View {
        let active = model.active[row.id] != nil
        let tint = row.kind == .photo ? ink : Color.purple
        return HStack(spacing:12) {
            Image(systemName:row.kind.icon).foregroundStyle(tint).frame(width:32,height:32)
                .background(tint.opacity(0.1),in:RoundedRectangle(cornerRadius:8))
            Text(row.name).font(.system(size:13,weight:.medium)).lineLimit(1).truncationMode(.middle).help(row.name)
            Spacer()
            Text(sizeText(row.size)).font(.caption).monospacedDigit().foregroundStyle(.secondary)
            HStack {
                if active {
                    if row.size > 0 && row.status == "Copying" {
                        ProgressView(value:min(1,Double(row.bytes)/Double(row.size))).frame(width:66).tint(ink)
                    } else { ProgressView().controlSize(.small) }
                } else { Image(systemName:row.problem ? "exclamationmark.circle" : "checkmark.circle.fill") }
                Text(row.status).font(.caption.weight(.medium))
            }.frame(width:145,alignment:.trailing).foregroundStyle(active ? ink : row.problem ? Color.orange : mint)
        }.padding(.horizontal,18).frame(height:48)
    }

    var activity: some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Eyebrow("Transfer activity")
                Spacer()
                if model.running && model.speedPhase == .idle { Text("\(model.active.count) active").font(.caption).foregroundStyle(.secondary) }
            }.padding(.horizontal,3)
            if model.speedPhase != .idle {
                VStack(spacing:10) {
                    if model.speedPhase == .review, let warning = model.speeds?.warning {
                        Label(warning, systemImage:"exclamationmark.triangle.fill").font(.headline).foregroundStyle(.orange)
                        if model.speeds?.read == .unavailable, model.speeds?.write.slow == false {
                            Text("The source may not support sample reads. Check the connection or continue with full files.")
                                .foregroundStyle(.secondary)
                        } else {
                            Text("Check the cables and try a direct USB port, then run the check again.").foregroundStyle(.secondary)
                        }
                        HStack {
                            Button("Continue Anyway") { model.answerSpeedCheck(retry:false) }
                            Button("Check Again") { model.answerSpeedCheck(retry:true) }.buttonStyle(.borderedProminent).tint(ink)
                        }.disabled(model.stopping)
                    } else {
                        Label("Speed check", systemImage:"speedometer").font(.headline)
                        Text("Backup will start automatically if speeds look good.").foregroundStyle(.secondary)
                    }
                }.multilineTextAlignment(.center).padding(10)
                    .frame(maxWidth:.infinity,maxHeight:.infinity).background(card,in:RoundedRectangle(cornerRadius:14))
            } else if model.rows.isEmpty {
                VStack(spacing:12) {
                    Image(systemName:"photo.on.rectangle.angled").font(.system(size:32,weight:.light)).foregroundStyle(ink)
                    Text("Photos and videos will appear here").font(.headline)
                    Text("Select a source, choose a folder, then start your backup.").foregroundStyle(.secondary)
                }.frame(maxWidth:.infinity,maxHeight:.infinity).background(card,in:RoundedRectangle(cornerRadius:14))
            } else {
                ScrollView {
                    LazyVStack(spacing:0) {
                        ForEach(model.rows) { row in
                            fileRow(row)
                            Divider().padding(.leading,62)
                        }
                    }
                }.background(card,in:RoundedRectangle(cornerRadius:14)).clipShape(RoundedRectangle(cornerRadius:14))
            }
        }
    }

    var body: some View {
        HStack(spacing:0) {
            sidebar
            Divider()
            VStack(alignment:.leading,spacing:18) {
                HStack {
                    VStack(alignment:.leading,spacing:6) {
                        Text(model.source?.name ?? "iPhone Photos Backup").font(.system(size:25,weight:.bold)).lineLimit(1)
                        if model.total > 0 {
                            HStack(spacing:16) {
                                Label("\((model.total-model.catalog.videos).formatted()) photos",systemImage:"photo")
                                Label("\(model.catalog.videos.formatted()) videos",systemImage:"film")
                            }.foregroundStyle(.secondary)
                        } else { Text("Back up original photos and videos to a drive.").foregroundStyle(.secondary) }
                    }
                    Spacer()
                    if model.total > 0 { Text(sizeText(model.catalog.bytes)).font(.system(size:21,weight:.medium,design:.rounded)) }
                }
                destination
                progress
                activity
            }.padding(24).frame(maxWidth:.infinity,maxHeight:.infinity).background(background)
        }.frame(minWidth:930,minHeight:585)
            .focusEffectDisabled(!keyboardNavigation)
            .onAppear {
                guard keyMonitor == nil else { return }
                // Observe Tab without consuming it or removing any control from
                // the key-view loop. A folder picker has its own focus behavior.
                keyMonitor = NSEvent.addLocalMonitorForEvents(matching:.keyDown) { event in
                    if event.keyCode == 48, !(event.window is NSPanel),
                       event.modifierFlags.intersection([.command,.control,.option]).isEmpty {
                        keyboardNavigation = true
                    }
                    return event
                }
            }
            .onDisappear {
                if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
                keyMonitor = nil
            }
            .sheet(isPresented:$model.showIssues) {
                VStack(alignment:.leading,spacing:14) {
                    Text("Backup issues").font(.title2.bold())
                    Text("Completed files are safe. Check the source and destination, then run the backup again.")
                    ScrollView { Text(model.issues.joined(separator:"\n\n")).textSelection(.enabled).frame(maxWidth:.infinity,alignment:.leading) }
                    HStack { Spacer(); Button("Done") { model.showIssues = false }.keyboardShortcut(.defaultAction) }
                }.padding(24).frame(width:540,height:360)
            }
    }
}
