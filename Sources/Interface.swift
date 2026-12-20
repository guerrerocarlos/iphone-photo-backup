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
    let releases: ReleaseCheck
    let homebrew: Bool
    @Environment(\.colorScheme) var scheme
    @State private var keyboardNavigation = false
    @State private var keyMonitor: Any?
    var card: Color { scheme == .dark ? Color(white:0.16) : .white }
    var background: Color { scheme == .dark ? Color(white:0.105) : Color(red:0.96,green:0.97,blue:0.99) }

    func deviceRow(_ device: Device) -> some View {
        let selected = device.id == model.source?.id
        return Button { if !selected || !model.paused { model.select(device) } } label: {
            HStack(spacing:10) {
                Image(systemName:device.icon).frame(width:20).font(.system(size:17,weight:.medium))
                Text(device.name).lineLimit(1).font(.system(size:13,weight:.medium))
                Spacer()
                if selected, let transport = model.transport {
                    Text(transport.rawValue).font(.caption.bold())
                        .help(transport == .afc ? "Apple File Conduit over USB" : "Image Capture")
                } else if selected { Image(systemName:"checkmark").font(.caption.bold()) }
            }.padding(.horizontal,10).frame(height:42).contentShape(Rectangle())
                .foregroundStyle(selected ? Color.white : Color.primary)
                .background(selected ? ink : Color.clear,in:RoundedRectangle(cornerRadius:9))
        }.buttonStyle(.plain).disabled(model.running && !selected).help(device.url?.path ?? device.name)
        .contextMenu {
            if device.preferredAFC != nil {
                Button("Use Image Capture (PTP)") { model.select(device,usePTP:true) }
                    .disabled(model.running)
            }
        }
    }

    var sidebar: some View {
        let guide = model.guidance
        return VStack(alignment:.leading,spacing:16) {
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
                Image(systemName:guide.icon).font(.title2).foregroundStyle(.secondary).accessibilityHidden(true)
                Text(guide.heading).font(.system(size:12,weight:.semibold)).fixedSize(horizontal:false,vertical:true)
                Text(guide.detail)
                    .font(.system(size:12)).foregroundStyle(.secondary).lineSpacing(3).fixedSize(horizontal:false,vertical:true)
            }.padding(10).accessibilityElement(children:.combine)
            VersionFooter(releases:releases,homebrew:homebrew).padding(.horizontal,8)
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

    func speedMetric(_ title: String, _ value: SpeedSample?, testing: Bool) -> some View {
        VStack(alignment:.leading,spacing:4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            if testing {
                HStack(spacing:6) {
                    ProgressView().controlSize(.small)
                    Text("Testing…").font(.callout)
                }.frame(height:20)
            } else {
                Text(value?.label ?? "—")
                    .font(.system(size:16,weight:.semibold,design:.rounded)).monospacedDigit()
                    .foregroundStyle(!model.running && (value?.slow == true || (value != nil && value?.rate == nil)) ? Color.orange : .primary)
                    .frame(height:20)
            }
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    private var currentRead: SpeedSample? {
        if case .writing(let read) = model.speedPhase { return read }
        return model.speeds.read
    }

    private var testingWrite: Bool {
        if case .writing = model.speedPhase { return true }
        return false
    }

    var driveSpeed: some View {
        VStack(alignment:.leading,spacing:9) {
            HStack(spacing:12) {
                VStack(alignment:.leading,spacing:6) {
                    Label("Drive Speed",systemImage:"speedometer").font(.headline).foregroundStyle(.primary,ink)
                    if model.running {
                        HStack(spacing:5) {
                            Circle().fill(mint).frame(width:6,height:6)
                            Text("Live · 5 s average").font(.caption).foregroundStyle(.secondary)
                        }
                    } else if model.testing {
                        Button("Cancel Test") { model.cancelSpeedTest() }
                    } else {
                        Button("Test Both") { model.testSpeed() }.disabled(!model.canTestBoth)
                            .help("Measure both speeds without starting a backup.")
                    }
                }
                Divider().frame(height:38)
                speedMetric("Source read", model.running ? model.liveSpeeds.read : currentRead, testing:model.speedPhase == .reading)
                if !model.running {
                    Button("Test Read") { model.testSpeed(.read) }.disabled(!model.canTestRead)
                        .help("Read a sample from a source photo or video. No destination needed.")
                }
                Divider().frame(height:38)
                speedMetric("Destination write", model.running ? model.liveSpeeds.write : model.speeds.write, testing:testingWrite)
                if !model.running {
                    Button("Test Write") { model.testSpeed(.write) }.disabled(!model.canTestWrite)
                        .help("Write a temporary sample in the backup folder. No source needed.")
                }
            }
            if !model.testing && !model.running {
                if let error = model.speedError {
                    Label(error,systemImage:"exclamationmark.triangle").foregroundStyle(.orange).font(.callout)
                } else if let warning = model.speeds.warning {
                    let advice = model.speeds.read == .unavailable && model.speeds.write?.slow != true
                        ? "This source may not support sample reads."
                        : "Check the cables, try a direct USB port and test again."
                    Label(warning + ". " + advice,systemImage:"exclamationmark.triangle.fill")
                        .font(.callout).foregroundStyle(.orange)
                } else if model.speeds.read?.small == true || model.speeds.write?.small == true {
                    Text("Small sample. Speeds may vary with larger files.").font(.caption).foregroundStyle(.secondary)
                }
            }
        }.padding(.horizontal,18).padding(.vertical,13)
            .background(card,in:RoundedRectangle(cornerRadius:14))
            .help(model.running
                ? "Average MB/s over the last five seconds. Camera rates use download progress and file growth. Verification and skipped files add no bytes."
                : "Pre-backup estimates in MB/s. Samples of at least 1 MiB are flagged below 10 MB/s.")
    }

    var progress: some View {
        VStack(alignment:.leading,spacing:15) {
            HStack(spacing:10) {
                if model.scanning { ProgressView().controlSize(.small) }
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
            HStack {
                if model.attempted { Text(model.summary).font(.callout).foregroundStyle(.secondary) }
                else { Text("Original files stay on the source.").foregroundStyle(.secondary) }
                Spacer()
                if !model.issues.isEmpty {
                    Button("Issues (\(model.issues.count))") { model.showIssues = true }
                }
                if model.running {
                    Button { model.stop() } label: {
                        Label(model.stopping ? "Stopping…" : "Stop",systemImage:"stop.fill")
                    }
                    .controlSize(.large).buttonStyle(.borderedProminent).tint(.red).disabled(model.stopping)
                    .help("Keep completed files and resume later from the interrupted file.")
                } else {
                    Button { model.run() } label: {
                        if model.paused { Label("Resume Backup",systemImage:"play.fill") }
                        else { Text(model.attempted ? "Back Up Again" : "Start Backup") }
                    }
                    .controlSize(.large).buttonStyle(.borderedProminent).tint(ink).disabled(!model.canStart)
                }
            }
        }.padding(19).background(card,in:RoundedRectangle(cornerRadius:14))
    }

    func fileRow(_ row: Activity) -> some View {
        let active = model.active?.id == row.id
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
            }.padding(.horizontal,3)
            if model.rows.isEmpty {
                VStack(spacing:7) {
                    Image(systemName:"photo.on.rectangle.angled").font(.system(size:25,weight:.light)).foregroundStyle(ink)
                    if model.recovered {
                        Text(model.nextFile == nil ? "No files left to copy" : "Up next").font(.headline)
                        Text(model.nextFile ?? "Click Resume Backup to finish.")
                            .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                    } else {
                        Text("Photos and videos will appear here").font(.headline)
                        Text("You’ll see the progress of each file as it’s checked or copied.")
                            .foregroundStyle(.secondary).multilineTextAlignment(.center)
                    }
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
            VStack(alignment:.leading,spacing:14) {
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
                driveSpeed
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
                    HStack {
                        if let file = model.failureReport {
                            Button("Show Failed Files Report in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([file])
                            }
                        }
                        Spacer()
                        Button("Done") { model.showIssues = false }.keyboardShortcut(.defaultAction)
                    }
                }.padding(24).frame(width:540,height:360)
            }
    }
}

private struct VersionFooter: View {
    @ObservedObject var releases: ReleaseCheck
    let homebrew: Bool

    var body: some View {
        VStack(spacing:12) {
            Divider()
            Button {
                releases.showingDetails = true
            } label: {
                HStack(spacing:6) {
                    Text("v" + releases.version).monospacedDigit().foregroundStyle(.secondary)
                    Spacer(minLength:0)
                    if let tag = releases.update {
                        Label(tag + " available",systemImage:"arrow.up.circle.fill")
                            .fontWeight(.semibold).foregroundStyle(ink)
                            .padding(.horizontal,7).padding(.vertical,4)
                            .background(ink.opacity(0.11),in:Capsule())
                    } else {
                        Image(systemName:"info.circle").foregroundStyle(.secondary)
                    }
                }.font(.caption).frame(minHeight:24).contentShape(Rectangle())
            }.buttonStyle(.plain)
                .help("Installed version " + releases.version + ". View GitHub releases or check for updates.")
                .popover(isPresented:$releases.showingDetails,arrowEdge:.bottom) { details }
        }
    }

    private var details: some View {
        VStack(alignment:.leading,spacing:12) {
            Text("iPhone Photos Backup").font(.headline)
            Text("Installed version " + releases.version).foregroundStyle(.secondary)
            if let tag = releases.update {
                Label(tag + " is available",systemImage:"arrow.up.circle.fill")
                    .font(.headline).foregroundStyle(ink)
                if homebrew {
                    Text("After your backup finishes, quit the app and run this command in Terminal.")
                    Text("brew upgrade guerrerocarlos/tap/iphone-photo-backup")
                        .font(.system(.caption,design:.monospaced)).textSelection(.enabled)
                }
            }
            switch releases.status {
            case .checking:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Checking GitHub Releases…")
                }
            case .unavailable:
                Text("Couldn’t check GitHub Releases. Try again later.").foregroundStyle(.secondary)
            case .checked where releases.update == nil:
                Label("You’re up to date",systemImage:"checkmark.circle")
            default: EmptyView()
            }
            Divider()
            HStack {
                Link("View on GitHub",destination:releases.releaseURL)
                Spacer()
                Button("Check Again") { Task { await releases.check() } }
                    .disabled(releases.status == .checking)
            }
        }.fixedSize(horizontal:false,vertical:true).padding(18).frame(width:310)
    }
}
