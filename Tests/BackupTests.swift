import Foundation
import ImageIO
import AVFoundation
import UniformTypeIdentifiers

@main struct Tests {
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at:work) }
        let root = work.appendingPathComponent("Card")
        let folder = root.appendingPathComponent("DCIM")
        let target = work.appendingPathComponent("Backup")
        for dir in [folder,target] { try fm.createDirectory(at:dir,withIntermediateDirectories:true) }
        try await verifyReleaseChecks()
        verifyGuidance(work)
        try verifyShortcut(work)
        try await verifyDatedFolders(work)
        try await verifyStopResume(work)
        try await verifyDurableResume(work)
        try await verifyRetryReport(work)
        try await verifyTransferStart(work)
        try await verifyCameraCancellation(work)
        try await verifyChunkReader(work)
        try await verifyMigration(work)
        try await verifyFullDestination(work)
        try await verifyAFCSelection(work)
        verifyLiveRates()
        try Data([1,2]).write(to:root.appendingPathComponent("IMG_01.HEIC"))
        try Data([2,3]).write(to:folder.appendingPathComponent("IMG_01.HEIC"))
        try Data(repeating:77,count:8_400_000).write(to:folder.appendingPathComponent("IMG_01.MOV"))
        try Data([0]).write(to:folder.appendingPathComponent("IMG_01.AAE"))
        try fm.createSymbolicLink(at:root.appendingPathComponent("fake.JPG"),withDestinationURL:folder.appendingPathComponent("IMG_01.HEIC"))
        let catalog = try Catalog.disk(root)
        precondition(catalog.items.count == 3 && catalog.videos == 1)
        precondition(Kind.detect("../x.mov") == nil && Kind.detect("frame.RAF") == .photo)
        do { _ = try Destination(folder,source:root); fatalError("Recursive backup") } catch {}
        let dest = try Destination(target,source:root)
        try await verifySpeedCheck(catalog, dest:dest, source:root)
        for pass in 0...1 {
            var created = 0, found = 0
            try await Backup(catalog:catalog,destination:dest) { event in
                switch event {
                case .finished(_,let added): if added { created += 1 } else { found += 1 }
                case .failed(_,let e,_): fatalError(e)
                default: break
                }
            }.run()
            precondition(created == (pass == 0 ? 3 : 0) && found == 3-created)
        }
        let day = CaptureDay.timestamp(catalog.items[0].date)!
        let photos = try day.folder(under:target,name:"IMG_01.HEIC",create:false)!
        let movies = try day.folder(under:target,name:"IMG_01.MOV",create:false)!
        let names = try fm.contentsOfDirectory(atPath:photos.path)
        precondition(Set(names) == ["IMG_01.HEIC","IMG_01__2.HEIC"])
        precondition(fm.contentsEqual(atPath:folder.appendingPathComponent("IMG_01.MOV").path,andPath:movies.appendingPathComponent("IMG_01.MOV").path))
        print("Photo and video discovery, duplicate names, byte verification and repeat backup passed")

        let state = work.appendingPathComponent("state")
        var reads = 0
        let camera = Media(id:9,name:"Camera.JPG",kind:.photo,bytes:2,date:nil,input:.custom { file, transfer in
            reads += 1
            try Data([9,8]).write(to:file)
            transfer.finish(.success(nil))
        },receipt:"test-object")
        for pass in 0...2 {
            let vault = try Destination(target,source:nil,receiptRoot:state)
            if pass == 2 { try Data([1,0]).write(to:target.appendingPathComponent("0000/000000_JPG/Camera.JPG")) }
            let created = try await vault.copy(camera,timeout:.seconds(1)) { _,_ in }
            precondition(created == (pass != 1))
        }
        precondition(reads == 2)
        let restored = try Data(contentsOf:target.appendingPathComponent("0000/000000_JPG/Camera__2.JPG"))
        precondition(restored == Data([9,8]))
        let moving = Media(id:10,name:"Long.MOV",kind:.video,bytes:8,date:nil,input:.custom { file, transfer in
            for i in 1...8 {
                try Data(repeating:1,count:i).write(to:file)
                Thread.sleep(forTimeInterval:0.06)
            }
            transfer.finish(.success(nil))
        })
        let meter = TransferMeter(now:0)
        let moved = try await dest.copy(moving,timeout:.milliseconds(200),meter:meter) { _,_ in }
        precondition(moved)
        let measured = meter.sample(now:1)
        precondition(measured.read == .measured(bytes:8,seconds:1) && measured.write == measured.read)
        try await verifyLiveBackup(target)
        print("Verified receipts skip a repeat download, changed copies recover, completed video bytes counted once")

        var plan = Catalog()
        let lock = NSLock()
        var attempts = [Int:Int]()
        var pending: Transfer?
        for i in 0..<8 {
            plan.add(Media(id:i,name:"Test-\(i).mov",kind:.video,bytes:2,date:nil,input:.custom { file, transfer in
                let attempt = lock.withLock { attempts[i,default:0] += 1; return attempts[i]! }
                if i == 0 { lock.withLock { pending = transfer }; return }
                if i == 3 && attempt < 3 { throw Problem("Needs both retries") }
                if i == 1 && attempt == 1 { throw Problem("Transient failure") }
                try Data(i == 2 ? [1] : [3,4]).write(to:file)
                transfer.finish(.success(nil))
                transfer.finish(.failure(Problem("Duplicate completion")))
            }))
        }
        var order = [Int]()
        var reportURL: URL?
        var finished = 0, errors = 0, live = 0, peak = 0
        try await Backup(catalog:plan,destination:dest,timeout:.milliseconds(120)) { event in
            switch event {
            case .began(let item,_): order.append(item.id); live += 1; peak = max(peak,live)
            case .finished: live -= 1; finished += 1
            case .failed(_,_,let final): live -= 1; if final { errors += 1 }
            case .failureReport(let result):
                precondition(live == 0 && errors == 2 && reportURL == nil)
                reportURL = try! result.get()
            default: break
            }
        }.run()
        pending?.finish(.success(nil))
        precondition(order == Array(0..<8) + [0,1,2,3] + [0,2,3])
        precondition(peak == 1 && live == 0 && finished == 6 && errors == 2)
        precondition(attempts[0] == 3 && attempts[1] == 2 && attempts[2] == 3 && attempts[3] == 3)
        let report = try String(contentsOf:reportURL!,encoding:.utf8)
        precondition(report.contains("Test-0.mov — No data received before timeout.") && report.contains("Test-2.mov — Incomplete transfer."))
        precondition(!report.contains("Test-1.mov") && !report.contains("Test-3.mov"))
        var hung = Catalog()
        hung.add(plan.items[0])
        let task = Task { try await Backup(catalog:hung,destination:dest) { _ in }.run() }
        try await Task.sleep(for:.milliseconds(40))
        task.cancel()
        do { try await task.value; fatalError("Cancellation ignored") } catch is CancellationError {}
        let files = try fm.subpathsOfDirectory(atPath:target.path)
        precondition(!files.contains { $0.hasPrefix(".ipb-") || $0.hasSuffix("/Test-0.mov") || $0.hasSuffix("/Test-2.mov") })
        precondition(files.filter { $0.hasSuffix(".txt") } == [reportURL!.lastPathComponent])
        print("Sequential transfers, timeout, two retry passes, failed files report, short download, double callback, cancellation and partial cleanup passed")
    }
}

extension Tests {
    @MainActor static func verifySpeedCheck(_ catalog: Catalog, dest: Destination, source: URL) async throws {
        let fm = FileManager.default
        let folder = try BackupFolder(dest.root, source:source)
        let report = SpeedReport(read:try await SpeedCheck.read(catalog),
                                 write:try await SpeedCheck.write(catalog,destination:folder))
        guard case .measured(let n, _) = report.read, case .measured(let m, _) = report.write else {
            fatalError("Expected two measurements: \(report)")
        }
        precondition(n == SpeedCheck.limit && m == n)
        let remaining = try fm.contentsOfDirectory(atPath:dest.root.path)
        precondition(remaining.isEmpty)
        print("Measured \(n) bytes each way: read \(report.read!.label), write \(report.write!.label), scratch cleaned up")

        let fast = SpeedSample.measured(bytes:2_000_000, seconds:0.2)
        let slow = SpeedSample.measured(bytes:2_000_000, seconds:1)
        let tiny = SpeedSample.measured(bytes:123, seconds:0.01)
        precondition(!fast.slow && slow.slow && !tiny.slow && tiny.small)
        precondition(SpeedReport(read:fast,write:slow).warning != nil)
        precondition(SpeedReport(read:fast,write:fast).warning == nil)
        let stalled = try await SpeedCheck.sample(timeout:.milliseconds(40)) { finish in
            DispatchQueue.global().asyncAfter(deadline:.now()+0.1) { finish(fast) }
        }
        precondition(stalled == .timedOut)
        let canceled = Task { try await SpeedCheck.sample { _ in } }
        try await Task.sleep(for:.milliseconds(20))
        canceled.cancel()
        do { _ = try await canceled.value; fatalError("Ignored Stop") } catch is CancellationError {}

        let model = Model()
        model.catalog = catalog
        model.source = Device(id:"test",name:"Test",icon:"folder",url:source)
        let output = dest.root.deletingLastPathComponent().appendingPathComponent("Second")
        try fm.createDirectory(at:output,withIntermediateDirectories:false)
        func waitFor(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(3)
            while !condition() {
                precondition(ContinuousClock.now < deadline, "Stuck at \(model.status)")
                try await Task.sleep(for:.milliseconds(10))
            }
        }
        precondition(model.canTestRead && !model.canTestWrite && !model.canTestBoth)
        model.testSpeed(.write)
        precondition(!model.testing)
        model.testSpeed(.read)
        precondition(model.guidance.heading == "Testing the source")
        try await waitFor { !model.testing }
        precondition(model.status == "Choose a backup folder")
        let sourceOnly = model.speeds.read
        precondition(sourceOnly?.rate != nil && model.speeds.write == nil && !model.canStart)
        precondition(SpeedReport(read:fast).warning == nil && SpeedReport(write:slow).warning != nil)

        model.setDestination(output)
        precondition(model.testing && !model.canStart && model.guidance.heading == "Testing the destination")
        model.run()
        precondition(!model.running)
        try await waitFor { !model.testing }
        precondition(model.canStart && !model.attempted && model.speeds.read == sourceOnly)
        precondition(model.status == "Ready to back up")
        let firstWrite = model.speeds.write
        model.testSpeed(.read)
        try await waitFor { !model.testing }
        precondition(model.speeds.write == firstWrite && model.canStart)
        let lastRead = model.speeds.read
        model.testSpeed(.write)
        model.cancelSpeedTest()
        precondition(model.canStart && model.speeds.write == firstWrite)
        model.testSpeed(.write)
        try await waitFor { !model.testing }
        precondition(model.speeds.read == lastRead && model.canStart)
        model.testSpeed()
        try await waitFor { !model.testing }
        let before = try fm.contentsOfDirectory(atPath:output.path)
        precondition(before.isEmpty && !model.attempted && model.canStart)

        model.run()
        precondition(model.running && !model.canTestRead && !model.canTestWrite && !model.canTestBoth)
        model.testSpeed(.read)
        precondition(!model.testing)
        try await waitFor { !model.running }
        precondition(model.copied == 3 && model.issues.isEmpty && model.speeds.read != nil)
        model.testSpeed(.write)
        try await waitFor { !model.testing }
        precondition(model.canStart && model.copied == 3 && model.rows.count == 3)
        model.run()
        try await waitFor { !model.running }
        precondition(model.existing == 3 && model.copied == 0 && model.issues.isEmpty)

        let retained = model.speeds.read
        model.setDestination(source)
        precondition(model.speeds.read == retained && model.speeds.write == nil)
        try await waitFor { !model.testing }
        precondition(model.speedError != nil && !model.canStart && model.status == "Check the destination")
        model.testSpeed(.read)
        try await waitFor { !model.testing }
        precondition(model.speedError != nil && !model.canStart && model.status == "Check the destination")

        let other = Model()
        precondition(!other.canTestRead && !other.canTestWrite)
        other.setDestination(output)
        precondition(!other.testing && other.canTestWrite && !other.canTestRead)
        other.testSpeed(.write)
        try await waitFor { !other.testing }
        let destinationOnly = other.speeds.write
        guard case .measured(let count, _) = destinationOnly else { fatalError("No standalone write") }
        precondition(count == SpeedCheck.limit && other.speeds.read == nil && !other.canStart)
        let after = try fm.contentsOfDirectory(atPath:output.path)
        let saved = try Catalog.disk(output)
        precondition(saved.items.count == 3 && !after.contains { $0.hasPrefix(".ipb-") })
        other.select(Device(id:"test",name:"Test",icon:"folder",url:source))
        try await waitFor { !other.scanning && !other.testing }
        precondition(other.canStart && !other.attempted && other.speeds.write == destinationOnly)
        other.select(Device(id:"nested",name:"Parent",icon:"folder",url:output.deletingLastPathComponent()))
        try await waitFor { !other.scanning && !other.testing }
        precondition(!other.canStart && other.speedError != nil)
        print("Standalone read and write, automatic pairing, invalid destinations, retest, cancel and backup history passed")
    }
}

extension Tests {
    static func verifyShortcut(_ work: URL) throws {
        let fm = FileManager.default
        let prefix = work.resolvingSymlinksInPath()
        let keg = prefix.appending(path:"Cellar/iphone-photo-backup/1.0.1")
        let name = "iPhone Photos Backup.app"
        let app = keg.appending(path:name)
        let shared = prefix.appending(path:"Applications")
        let personal = prefix.appending(path:"User/Applications")
        let opt = prefix.appending(path:"opt/iphone-photo-backup")
        for folder in [app,shared,prefix.appending(path:"opt"),prefix.appending(path:"bin")] {
            try fm.createDirectory(at:folder,withIntermediateDirectories:true)
        }
        try fm.createSymbolicLink(at:prefix.appending(path:"bin/brew"),withDestinationURL:URL(filePath:"/usr/bin/true"))
        try fm.createSymbolicLink(at:opt,withDestinationURL:keg)
        precondition(ApplicationsShortcut(app:app) == nil)
        let receipt = #"{"source":{"tap":"guerrerocarlos/tap","spec":"stable"}}"#
        try Data(receipt.utf8).write(to:keg.appending(path:"INSTALL_RECEIPT.json"))
        guard let shortcut = ApplicationsShortcut(app:app) else { fatalError("Unrecognized keg") }
        let suite = UUID().uuidString
        let defaults = UserDefaults(suiteName:suite)!
        defer { defaults.removePersistentDomain(forName:suite) }
        func install(_ automatic: Bool, in folder: URL) throws {
            try shortcut.install(automatic:automatic,system:folder,personal:personal,defaults:defaults)
        }
        let link = shared.appending(path:name)
        try install(true,in:shared)
        let path = try fm.destinationOfSymbolicLink(atPath:link.path)
        precondition(path == opt.appending(path:name).path)
        try fm.removeItem(at:link)
        try install(true,in:shared)
        precondition(!fm.fileExists(atPath:link.path))
        try install(false,in:shared)
        precondition(link.resolvingSymlinksInPath().path == app.path)
        try fm.removeItem(at:link)
        try Data([7]).write(to:link)
        do { try install(false,in:shared); fatalError("Replaced existing app") }
        catch let e as POSIXError { precondition(e.code == .EEXIST) }
        try install(false,in:prefix.appending(path:"Missing"))
        precondition(personal.appending(path:name).resolvingSymlinksInPath().path == app.path)
        print("Homebrew receipt, opt shortcut, restore, conflict and personal fallback passed")
    }
}

extension Tests {
    static func verifyLiveRates() {
        let meter = TransferMeter(now:0)
        meter.add(read:1_000_000, written:500_000)
        let first = meter.sample(now:0.5)
        precondition(first.read?.rate == 2 && first.write?.rate == 1)
        meter.add(read:2_000_000, written:2_500_000)
        let combined = meter.sample(now:1)
        precondition(combined.read?.rate == 3 && combined.write?.rate == 3)
        let tail = meter.sample(now:5.5)
        precondition(tail.read?.rate == 0.4 && tail.write?.rate == 0.5)
        let stalled = meter.sample(now:6)
        precondition(stalled.read?.rate == 0 && stalled.write?.rate == 0)
    }

    @MainActor static func verifyLiveBackup(_ target: URL) async throws {
        let model = Model()
        model.source = Device(id:"device",name:"Phone",icon:"iphone")
        model.output = target
        let baseline = SpeedSample.measured(bytes:1_000_000,seconds:0.01)
        model.speeds = SpeedReport(read:baseline, write:baseline)
        model.catalog.add(Media(id:0,name:"Growing.mov",kind:.video,bytes:2_000_000,date:nil,input:.custom { file, transfer in
            try Data(repeating:1,count:1_000_000).write(to:file)
            Thread.sleep(forTimeInterval:1.3)
            try Data(repeating:1,count:2_000_000).write(to:file)
            transfer.finish(.success(nil))
        }))
        model.run()
        var sawLive = false
        let deadline = ContinuousClock.now + .seconds(5)
        while model.running {
            precondition(ContinuousClock.now < deadline)
            if model.active != nil, let rate = model.liveSpeeds.read?.rate, rate > 0 {
                precondition(model.liveSpeeds.write?.rate == rate && rate < 10)
                sawLive = true
            }
            try await Task.sleep(for:.milliseconds(30))
        }
        precondition(sawLive && model.copied == 1 && model.liveSpeeds.read == nil && model.speeds.read == baseline)
        let file = target.appendingPathComponent("0000/000000_MOV/Growing.mov")
        let meter = TransferMeter(now:0)
        let copied = Media(id:1,name:"Stream.mov",kind:.video,bytes:2_000_000,date:nil,input:.file(file))
        let stream = try Destination(target,source:nil)
        let wrote = try await stream.copy(copied,timeout:.seconds(2),meter:meter) { _,_ in }
        let rates = meter.sample(now:1)
        precondition(wrote && rates.read?.rate == 2 && rates.write?.rate == 2)
        let skipMeter = TransferMeter(now:0)
        let item = Media(id:0,name:file.lastPathComponent,kind:.video,bytes:2_000_000,date:nil,input:.file(file))
        let destination = try Destination(target,source:nil)
        let created = try await destination.copy(item,timeout:.seconds(2),meter:skipMeter) { _,_ in }
        let skipped = skipMeter.sample(now:1)
        precondition(!created && skipped.read?.rate == 0 && skipped.write?.rate == 0)
        print("Live moving averages, partial video progress, verification skips, stall decay and test restoration passed")
    }
}

extension Tests {
    static func verifyDatedFolders(_ work: URL) async throws {
        let fm = FileManager.default
        let source = work.appending(path:"Originals")
        let root = work.appending(path:"Archive")
        let state = work.appending(path:"DatedReceipts")
        for url in [source,root] { try fm.createDirectory(at:url,withIntermediateDirectories:false) }
        let dest = try Destination(root,source:source,receiptRoot:state)
        precondition(CaptureDay.embedded("2023:02:29 15:34:00") == nil)
        precondition(CaptureDay.embedded("2024-02-29T23:55:00-11:00")?.digits == "20240229")
        precondition(CaptureDay(digits:"../12345") == nil)
        let original = source.appending(path:"Original.jpg")
        let context = CGContext(data:nil,width:2,height:2,bitsPerComponent:8,bytesPerRow:8,
                                space:CGColorSpaceCreateDeviceRGB(),bitmapInfo:CGImageAlphaInfo.noneSkipLast.rawValue)!
        let image = CGImageDestinationCreateWithURL(original as CFURL,UTType.jpeg.identifier as CFString,1,nil)!
        let exif = [kCGImagePropertyExifDateTimeOriginal:"2024:02:29 23:56:43",
                    kCGImagePropertyExifOffsetTimeOriginal:"-11:00"]
        CGImageDestinationAddImage(image,context.makeImage()!,[kCGImagePropertyExifDictionary:exif] as CFDictionary)
        precondition(CGImageDestinationFinalize(image))
        let data = try Data(contentsOf:original)
        let local = try Catalog.disk(source).items[0]
        let added = try await dest.copy(local,timeout:.seconds(2)) { _,_ in }
        let dated = root.appending(path:"2024/240229_JPG/Original.jpg")
        precondition(added && fm.contentsEqual(atPath:original.path,andPath:dated.path))
        let again = try await dest.copy(local,timeout:.seconds(2)) { _,_ in }
        precondition(!again)

        var reads = 0
        let camera = Media(id:5,name:"IMG_0001.JpG",kind:.photo,bytes:Int64(data.count),date:.now,input:.custom { file,transfer in
            reads += 1
            try data.write(to:file)
            transfer.finish(.success(nil))
        },receipt:"sample")
        let cameraSaved = try await dest.copy(camera,timeout:.seconds(2)) { _,_ in }
        let second = try Destination(root,source:nil,receiptRoot:state)
        let cameraAgain = try await second.copy(camera,timeout:.seconds(2)) { _,_ in }
        let matched = root.appending(path:"2024/240229_JPG/IMG_0001.JpG")
        precondition(cameraSaved && !cameraAgain && reads == 1 && fm.contentsEqual(atPath:matched.path,andPath:original.path))

        // Reopen a pre-1.0.4 receipt and its flat file without reading the camera again.
        let journals = state.appending(path:"iPhone Photos Backup/Receipts")
        let journal = try fm.contentsOfDirectory(at:journals,includingPropertiesForKeys:nil).first!
        var receipt = try JSONSerialization.jsonObject(with:Data(contentsOf:journal)) as! [String:Any]
        receipt.removeValue(forKey:"day")
        try (JSONSerialization.data(withJSONObject:receipt) + Data([10])).write(to:journal)
        try fm.moveItem(at:matched,to:root.appending(path:camera.name))
        let previous = try Destination(root,source:nil,receiptRoot:state)
        let redownloaded = try await previous.copy(camera,timeout:.seconds(2)) { _,_ in }
        precondition(!redownloaded && reads == 1 && !fm.fileExists(atPath:matched.path))

        let old = root.appending(path:"Legacy.jpg")
        try data.write(to:old)
        let legacy = Media(id:6,name:"Legacy.jpg",kind:.photo,bytes:Int64(data.count),date:.now,input:.file(original))
        let legacyCopied = try await dest.copy(legacy,timeout:.seconds(2)) { _,_ in }
        precondition(!legacyCopied && fm.fileExists(atPath:old.path) && !fm.fileExists(atPath:dated.deletingLastPathComponent().appending(path:legacy.name).path))

        let movie = source.appending(path:"NewYear.mov")
        try await makeMovie(at:movie)
        let video = try Catalog.disk(source).items.first { $0.kind == .video }!
        let movieSaved = try await dest.copy(video,timeout:.seconds(2)) { _,_ in }
        let midnight = root.appending(path:"2020/201231_MOV/NewYear.mov")
        precondition(movieSaved && fm.contentsEqual(atPath:movie.path,andPath:midnight.path))

        let outside = work.appending(path:"Outside")
        try fm.createDirectory(at:outside,withIntermediateDirectories:false)
        try fm.createSymbolicLink(at:root.appending(path:"2025"),withDestinationURL:outside)
        do {
            _ = try CaptureDay(digits:"20250101")!.folder(under:root,name:"x.mov",create:true)
            fatalError("Followed a year symlink")
        } catch is Problem {}
        let untouched = try fm.contentsOfDirectory(atPath:outside.path)
        precondition(untouched.isEmpty)
        print("EXIF capture day, QuickTime local midnight, case preservation, nested receipts, flat backup compatibility and symlink guard passed")
    }
}

extension Tests {
    static func makeMovie(at url: URL) async throws {
        let writer = try AVAssetWriter(outputURL:url,fileType:.mov)
        let date = AVMutableMetadataItem()
        date.identifier = .quickTimeMetadataCreationDate
        date.dataType = kCMMetadataBaseDataType_UTF8 as String
        date.value = "2020-12-31T23:59:00-1100" as NSString
        writer.metadata = [date]
        let input = AVAssetWriterInput(mediaType:.video, outputSettings:[
            AVVideoCodecKey:AVVideoCodecType.h264,AVVideoWidthKey:64,AVVideoHeightKey:64
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput:input,
            sourcePixelBufferAttributes:[kCVPixelBufferPixelFormatTypeKey as String:kCVPixelFormatType_32BGRA,
                                         kCVPixelBufferWidthKey as String:64,kCVPixelBufferHeightKey as String:64])
        writer.add(input)
        precondition(writer.startWriting())
        writer.startSession(atSourceTime:.zero)
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil,adaptor.pixelBufferPool!,&buffer)
        precondition(adaptor.append(buffer!,withPresentationTime:.zero))
        input.markAsFinished()
        writer.endSession(atSourceTime:CMTime(value:1,timescale:24))
        await writer.finishWriting()
        precondition(writer.status == .completed)
    }
}

extension Tests {
    @MainActor static func verifyStopResume(_ work: URL) async throws {
        let fm = FileManager.default
        let target = work.appending(path:"StopResume")
        try fm.createDirectory(at:target,withIntermediateDirectories:false)
        let model = Model()
        model.source = Device(id:"phone",name:"Phone",icon:"iphone")
        model.output = target
        model.speeds = SpeedReport(read:.unavailable,write:.unavailable)
        let lock = NSLock()
        var order = [Int]()
        var delayed: Transfer?
        for id in 0..<4 {
            model.catalog.add(Media(id:id,name:"Image-\(id).jpg",kind:.photo,bytes:2,date:nil,input:.custom { file, transfer in
                let attempt = lock.withLock {
                    order.append(id)
                    return order.filter { $0 == id }.count
                }
                if id == 1 && attempt == 1 { throw Problem("Retry this photo") }
                if (id == 2 && attempt == 1) || (id == 1 && attempt == 2) {
                    try Data([1]).write(to:file)
                    lock.withLock { delayed = transfer }
                    return
                }
                try Data([1,2]).write(to:file)
                transfer.finish(.success(nil))
            }))
        }
        func waitFor(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(4)
            while !condition() {
                precondition(ContinuousClock.now < deadline,"Stuck at \(model.status)")
                try await Task.sleep(for:.milliseconds(10))
            }
        }
        // Stop before preparation has even started.
        model.run()
        model.stop()
        try await waitFor { !model.running }
        precondition(model.paused && model.canStart && model.done == 0)
        for completed in [1,3] {
            model.run()
            precondition(model.running && !model.paused && model.phase == .resuming)
            try await waitFor { lock.withLock { delayed != nil } }
            precondition(model.guidance.heading == (completed == 1 ? "Copying and checking" : "Retry 1 of 2"))
            precondition(model.done == completed && model.copied == completed)
            model.stop()
            precondition(model.stopping && !model.canStart && model.status == "Stopping…")
            model.run() // Cannot overlap cancellation with another backup.
            try await waitFor { !model.running }
            precondition(model.paused && !model.stopping && model.canStart && model.active == nil)
            precondition(model.guidance.heading == "Resume when ready")
            precondition(model.done == completed && model.failed == 0 && model.issues.isEmpty)
            let late = lock.withLock { defer { delayed = nil }; return delayed }
            late?.finish(.success(nil))
            let files = try fm.subpathsOfDirectory(atPath:target.path)
            precondition(!files.contains { $0.hasPrefix(".ipb-") })
            precondition(files.filter { $0.hasSuffix(".jpg") }.count == completed)
        }
        model.run()
        try await waitFor { !model.running }
        precondition(!model.paused && model.done == 4 && model.copied == 4 && model.failed == 0)
        precondition(model.rows.count == 4 && model.status == "Backup complete")
        precondition(lock.withLock { order == [0,1,2,2,3,1,1] })
        model.run()
        model.stop()
        try await waitFor { !model.running }
        precondition(model.paused)
        model.setDestination(work)
        precondition(!model.paused && !model.attempted && model.done == 0)
        model.cancelSpeedTest()
        print("Stop during setup, mid-file and mid-retry, late callbacks, cleanup, exact resume order and destination reset passed")
    }
}

extension Tests {
    @MainActor static func verifyGuidance(_ work: URL) {
        let model = Model()
        let phone = Device(id:"test",name:"Phone",icon:"iphone")
        let folder = Device(id:"folder",name:"Card",icon:"folder",url:work)
        precondition(model.guidance.heading == "Connect a device")
        model.devices.cameras = [phone]
        precondition(model.guidance.heading == "Choose a source")
        model.source = phone
        model.sourceNotice(.locked)
        precondition(model.guidance.heading == "Unlock your device" && !model.canStart)
        model.sourceNotice(.reading)
        precondition(model.scanning && model.guidance.detail.contains("minutes"))
        model.source = folder
        precondition(model.guidance.heading == "Scanning folders")
        model.sourceNotice(.failed("Access denied"))
        precondition(model.status == "Access denied" && !model.scanning)
        model.sourceNotice(.idle)
        precondition(model.status == "No photos or videos found")
        model.sourceNotice(.newMedia)
        precondition(model.guidance.heading == "Refresh the library")
        model.sourceNotice(.idle)
        let item = Media(id:0,name:"test.jpg",kind:.photo,bytes:2,date:nil,input:.custom { _,_ in })
        model.catalog.add(item)
        model.output = work.appending(path:"Archive")
        precondition(model.guidance.heading == "Finish the speed test")
        model.speeds = SpeedReport(read:.timedOut,write:.unavailable)
        precondition(model.guidance.heading == "Review Drive Speed")
        model.phase = .preparing
        precondition(model.guidance.heading == "Checking the destination")
        model.phase = .copying
        precondition(!model.guidance.detail.contains("unlocked"))
        model.source = phone
        precondition(model.guidance.detail.contains("unlocked"))
        model.sourceNotice(.locked)
        precondition(model.status == "Waiting for access" && model.running)
        model.sourceNotice(.reading)
        precondition(model.status == "Backing up" && !model.scanning)
        model.event(.began(item,2))
        precondition(model.guidance.heading == "Retry 2 of 2")
        model.event(.failed(item,"Read error",true))
        model.phase = .complete
        precondition(model.guidance.heading == "Review the issues")
        model.deviceLost(model.output!.path)
        precondition(model.guidance.heading == "Reconnect the drive" && model.output == nil)
        model.deviceLost(phone.id)
        precondition(model.guidance.heading == "Reconnect the source" && model.source == nil)
        print("Sidebar guidance for device discovery, access, scans, speed warnings, backup, issues and disconnects passed")
    }
}

extension Tests {
    @MainActor static func verifyDurableResume(_ work: URL) async throws {
        let fm = FileManager.default
        let target = work.appending(path:"ResumeDestination")
        let state = work.appending(path:"ResumeState")
        let other = work.appending(path:"DifferentDestination")
        for dir in [target,other] { try fm.createDirectory(at:dir,withIntermediateDirectories:false) }
        let lock = NSLock()
        var attempts = [Int]()
        var blocked: Transfer?
        func phone(_ ids: [Int]) -> Model {
            let model = Model(stateRoot:state)
            model.source = Device(id:UUID().uuidString,name:"Phone",icon:"iphone")
            model.catalog = Catalog(sourceID:"camera:example")
            for (position,id) in ids.enumerated() {
                model.catalog.add(Media(id:position,name:"Photo-\(id).jpg",kind:.photo,bytes:4,date:nil,input:.custom { path, transfer in
                    let count = lock.withLock {
                        attempts.append(id)
                        return attempts.filter { $0 == id }.count
                    }
                    if id == 1 && count == 1 { throw Problem("Retry after the other files") }
                    if id == 3 && count == 1 || id == 1 && count == 2 {
                        try Data([1]).write(to:path)
                        lock.withLock { blocked = transfer }
                        return
                    }
                    try Data([1,2,3,4]).write(to:path)
                    transfer.finish(.success(nil))
                },receipt:"file-\(id)",resumeKey:"file-\(id)"))
            }
            return model
        }
        func wait(_ condition: () -> Bool) async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while !condition() {
                precondition(ContinuousClock.now < deadline, "Restore timed out")
                try await Task.sleep(for:.milliseconds(10))
            }
        }
        var first: Model? = phone([0,1,2,3,4])
        first!.setDestination(target)
        try await wait { !first!.testing }
        precondition(first!.canStart && !first!.recovered)
        first!.run()
        try await wait { lock.withLock { blocked != nil } }
        first!.stop()
        try await wait { !first!.running }
        precondition(first!.done == 2 && first!.issues.isEmpty)
        first!.setDestination(target)
        precondition(first!.paused && first!.done == 2 && !first!.testing)
        first!.deviceLost(first!.source!.id)
        first = nil
        lock.withLock { blocked = nil }

        let second = phone([4,0,5,3,1,2])
        second.setDestination(other)
        try await wait { !second.testing }
        precondition(second.done == 0 && !second.recovered)
        second.setDestination(target)
        try await wait { !second.testing }
        precondition(second.recovered && second.done == 2 && second.copied == 2 && second.bytes == 8)
        precondition(second.canStart && second.total == 6 && second.status == "Saved progress found")
        precondition(second.nextFile == "Photo-3.jpg")
        second.run()
        try await wait { lock.withLock { blocked != nil } }
        precondition(second.phase == .retrying && second.done == 5)
        precondition(second.rows.map(\.name) == ["Photo-1.jpg","Photo-5.jpg","Photo-4.jpg","Photo-3.jpg"])
        precondition(lock.withLock { attempts == [0,1,2,3,3,4,5,1] })
        second.deviceLost(target.path)
        try await wait { !second.running }
        lock.withLock { blocked = nil }

        let third = phone([5,4,3,2,1,0])
        let wrongPhone = phone([5,4,3,2,1,0])
        wrongPhone.catalog.sourceID = "camera:different"
        await wrongPhone.resumeSavedCameraBackup(in:target)
        precondition(!wrongPhone.attempted && !wrongPhone.running)
        await third.resumeSavedCameraBackup(in:target)
        precondition(third.phase == .resuming && third.done == 5)
        try await wait { !third.running }
        precondition(third.done == 6 && third.copied == 6 && third.issues.isEmpty && third.rows.count == 1)
        precondition(lock.withLock { attempts == [0,1,2,3,3,4,5,1,1] })
        let again = phone([0,1,2,3,4,5])
        await again.resumeSavedCameraBackup(in:target)
        precondition(!again.attempted && !again.recovered && again.done == 0)
        print("Restart, reordering, destination change, added photos, disconnection during retry and exact resumed queue passed")

        // A folder scan can change order. Only unchanged source/target pairs qualify.
        let source = work.appending(path:"ResumeCard")
        try fm.createDirectory(at:source,withIntermediateDirectories:false)
        for i in 0..<5 { try Data([1,2,3,4]).write(to:source.appending(path:"Card-\(i).jpg")) }
        let catalog = try Catalog.disk(source)
        let folder = try BackupFolder(other,source:source)
        let dest = try Destination(other,source:source,receiptRoot:state)
        var plan = try ResumePlan.load(catalog,folder:folder,state:state)!
        try plan.begin()
        var saved = [URL]()
        for item in catalog.items.prefix(4) {
            let copy = try await dest.copyResult(item,timeout:.seconds(1),meter:TransferMeter()) { _,_ in }
            try plan.record(item,result:copy)
            saved.append(copy.target)
        }
        let check = try ResumePlan.load(Catalog.disk(source),folder:folder,state:state)!
        precondition(check.copied == 4 && check.remaining.count == 1)
        try fm.removeItem(at:saved[0])
        try Data([4,3,2,1]).write(to:saved[1])
        try Data([8,8,8,8]).write(to:source.appending(path:catalog.items[2].name),options:.atomic)
        let restored = try ResumePlan.load(Catalog.disk(source),folder:folder,state:state)!
        precondition(restored.copied == 1 && restored.remaining.count == 4)
        precondition(restored.remaining.first?.name == catalog.items.last?.name)
        precondition(!restored.remaining.contains { $0.name == catalog.items[3].name })
        var duplicate = try Catalog.disk(source)
        duplicate.items.append(catalog.items[3])
        let ambiguous = try ResumePlan.load(duplicate,folder:folder,state:state)!
        precondition(ambiguous.copied == 0 && ambiguous.remaining.count == duplicate.items.count)
        try plan.missed(catalog.items[4],pass:2,reason:"Unreadable")
        let withFailure = try ResumePlan.load(Catalog.disk(source),folder:folder,state:state)!
        precondition(withFailure.remaining.count == 3 && withFailure.issues.count == 1 && withFailure.queues.dropFirst().allSatisfy { $0.isEmpty })
        try plan.finish()
        print("Missing destination, same-size edits, changed source, ambiguous identity and first pending file passed")
    }
}

extension Tests {
    @MainActor static func verifyReleaseChecks() async throws {
        let latest = try JSONDecoder().decode(GitHubRelease.self,from:Data(
            #"{"tag_name":"v1.0.10","draft":false,"prerelease":false}"#.utf8))
        let before = try latest.newerTag(than:"1.0.9")
        let same = try latest.newerTag(than:"1.0.10")
        let after = try latest.newerTag(than:"1.1.0")
        precondition(before == "v1.0.10" && same == nil && after == nil)
        for release in [
            GitHubRelease(tag_name:"v2.0.0",draft:true,prerelease:false),
            GitHubRelease(tag_name:"v2.0.0",draft:false,prerelease:true),
            GitHubRelease(tag_name:"v1.0.11-beta",draft:false,prerelease:false),
            GitHubRelease(tag_name:"v1.0.11/other",draft:false,prerelease:false)
        ] {
            do { _ = try release.newerTag(than:"1.0.8"); fatalError("Invalid release accepted") }
            catch is URLError {}
        }
        var calls = 0
        let checker = ReleaseCheck(version:"1.0.9") {
            calls += 1
            if calls == 1 { return latest }
            if calls == 2 { throw URLError(.notConnectedToInternet) }
            return GitHubRelease(tag_name:"v1.0.9",draft:false,prerelease:false)
        }
        await checker.check()
        precondition(checker.status == .checked && checker.update == "v1.0.10")
        precondition(checker.releaseURL.absoluteString == "https://github.com/guerrerocarlos/iphone-photo-backup/releases/tag/v1.0.10")
        await checker.check()
        precondition(checker.status == .unavailable && checker.update == "v1.0.10")
        await checker.check()
        precondition(checker.status == .checked && checker.update == nil && checker.releaseURL == GitHubRelease.releases)
        print("GitHub release parsing, numeric versions, draft and preview exclusion, offline recovery and release link passed")
    }
}

extension Tests {
    @MainActor static func verifyTransferStart(_ work: URL) async throws {
        let target = work.appending(path:"Deadline")
        try FileManager.default.createDirectory(at:target,withIntermediateDirectories:false)
        let dest = try Destination(target,source:nil)
        var attempts = 0
        let empty = Media(id:0,name:"Delayed.jpg",kind:.photo,bytes:1,date:nil,input:.custom { file,transfer in
            attempts += 1
            if attempts == 1 {
                try Data().write(to:file)
                return
            }
            try Data([1]).write(to:file)
            transfer.finish(.success(nil))
        })
        let slow = Media(id:1,name:"Slow.mov",kind:.video,bytes:2,date:nil,input:.custom { file,transfer in
            try Data([1]).write(to:file)
            Thread.sleep(forTimeInterval:3.3)
            try Data([1,2]).write(to:file)
            transfer.finish(.success(nil))
        })
        let fast = Media(id:2,name:"Fast.jpg",kind:.photo,bytes:1,date:nil,input:.custom { file,transfer in
            try Data([1]).write(to:file)
            transfer.finish(.success(nil))
        })
        let start = ContinuousClock.now
        var order = [Int]()
        var finished = [Int]()
        try await Backup(catalog:Catalog(items:[empty,slow,fast]),destination:dest) { event in
            switch event {
            case .began(let item,let pass):
                order.append(item.id)
                if pass > 0 { precondition(pass == 1 && item.id == 0 && finished == [1,2]) }
            case .failed(let item,let reason,let final):
                let elapsed = ContinuousClock.now - start
                precondition(elapsed >= .seconds(3) && elapsed < .seconds(4))
                precondition(item.id == 0 && !final && reason == "No data received before timeout.")
            case .finished(let item,_): finished.append(item.id)
            case .failureReport: fatalError("Reported a recovered transfer")
            default: break
            }
        }.run()
        precondition(order == [0,1,2,0] && finished == [1,2,0])
        let saved = try Data(contentsOf:target.appending(path:"0000/000000_MOV/Slow.mov"))
        precondition(saved == Data([1,2]))
        print("Zero bytes at three seconds defers a file until the last item. A started video survives a longer pause.")
    }

    @MainActor static func verifyRetryReport(_ work: URL) async throws {
        let target = work.appending(path:"RetryReport")
        let state = work.appending(path:"RetryState")
        try FileManager.default.createDirectory(at:target,withIntermediateDirectories:false)
        let dest = try Destination(target,source:nil,receiptRoot:state)
        var catalog = Catalog(sourceID:"camera:retries")
        var order = [Int]()
        for id in 0...2 {
            catalog.add(Media(id:id,name:"Photo-\(id).jpg",kind:.photo,bytes:4,date:nil,input:.custom { _,_ in
                order.append(id)
                throw Problem("Still unreadable")
            },resumeKey:"key-\(id)"))
        }
        var plan = try ResumePlan.load(catalog,folder:dest.validated,state:state)!
        try plan.begin()
        try plan.missed(catalog.items[0],pass:2,reason:"Earlier failure")
        try plan.missed(catalog.items[1],pass:1,reason:"First retry failed")
        try plan.missed(catalog.items[2],pass:0,reason:"Initial failure")
        let restored = try ResumePlan.load(catalog,folder:dest.validated,state:state)!
        precondition(restored.remaining.map(\.id) == [2,1] && restored.issues.count == 1)
        let model = Model(stateRoot:state)
        model.source = Device(id:"phone",name:"Phone",icon:"iphone")
        model.catalog = catalog
        model.setDestination(target)
        let deadline = ContinuousClock.now + .seconds(5)
        while model.testing {
            precondition(ContinuousClock.now < deadline)
            try await Task.sleep(for:.milliseconds(10))
        }
        precondition(model.nextFile == "Photo-2.jpg" && model.failed == 1 && model.failureReport == nil)
        model.run()
        while model.running {
            precondition(ContinuousClock.now < deadline)
            try await Task.sleep(for:.milliseconds(10))
        }
        precondition(model.phase == .complete && model.failed == 3 && model.issues.count == 3)
        precondition(order == [2,1,2])
        precondition(model.retryPass == 2 && model.guidance.heading == "Review the failed files")
        let report = try String(contentsOf:model.failureReport!,encoding:.utf8)
        precondition(report.split(separator:"\n").dropFirst().map(String.init) == [
            "Photo-0.jpg — Earlier failure", "Photo-1.jpg — Still unreadable", "Photo-2.jpg — Still unreadable"
        ])
        print("Resumed retry passes preserve earlier failures and include each file once in the report")
    }
}

extension Tests {
    @MainActor static func verifyCameraCancellation(_ work: URL) async throws {
        let fm = FileManager.default
        let target = work.appending(path:"CameraCancel")
        let state = work.appending(path:"CameraState")
        try fm.createDirectory(at:target,withIntermediateDirectories:false)
        let dest = try Destination(target,source:nil,receiptRoot:state)
        let downloads = CameraDownloads(recoveryLimit:.seconds(5))
        let lock = NSLock()
        let progress = Progress(totalUnitCount:2)
        var attempts = 0, cancelled = 0
        var late: ((Result<String?,Error>) -> Void)?
        let stalled = Media(id:0,name:"Stalled.jpg",kind:.photo,bytes:2,date:nil,input:.custom { file,transfer in
            transfer.requestCameraDownload(on:downloads,cancel:{
                lock.withLock { cancelled += 1 }
                // Acknowledgement can precede the actual USB release.
                late?(.failure(CancellationError()))
            }) { finish in
                attempts += 1
                if attempts == 1 {
                    late = finish
                    try! Data().write(to:file)
                    return progress
                }
                try! Data([3,4]).write(to:file)
                finish(.success(nil))
                return nil
            }
        })
        let next = Media(id:1,name:"Next.jpg",kind:.photo,bytes:2,date:nil,input:.custom { file,transfer in
            transfer.requestCameraDownload(on:downloads,cancel:{ fatalError("Cancelled a queued file") }) { finish in
                precondition(lock.withLock { cancelled == 1 } && progress.isCancelled)
                // Reproduce the 20 consecutive timeouts seen on the iPhone at 1/30 scale.
                let oldCallback = late
                DispatchQueue.global().asyncAfter(deadline:.now() + .seconds(2)) {
                    oldCallback?(.success(nil))
                    try! Data([1,2]).write(to:file)
                    finish(.success(nil))
                }
                return nil
            }
        })
        let model = Model(stateRoot:state)
        model.phase = .copying
        var order = [Int](), missed = [Int](), finished = [Int]()
        var sawWaiting = false
        try await Backup(catalog:Catalog(items:[stalled,next]),destination:dest,timeout:.milliseconds(100)) { event in
            model.event(event)
            switch event {
            case .began(let item,_): order.append(item.id)
            case .failed(let item,_,_): missed.append(item.id)
            case .finished(let item,_): finished.append(item.id)
            case .waitingForCamera(let id):
                precondition(id == 1 && model.status == "Waiting for camera")
                sawWaiting = true
            default: break
            }
        }.run()
        precondition(sawWaiting && order == [0,1,0] && missed == [0] && finished == [1,0])
        precondition(lock.withLock { cancelled == 1 })
        let copied = try Data(contentsOf:target.appending(path:"0000/000000_JPG/Next.jpg"))
        precondition(copied == Data([1,2]))

        // A second actual stall must still time out once its own file opens.
        // A driver that never accepts the third file must not consume it.
        let stuck = CameraDownloads(recoveryLimit:.milliseconds(550))
        var catalog = Catalog(sourceID:"camera:blocked")
        var nilHandleCancels = 0
        for id in 0..<3 {
            catalog.add(Media(id:id,name:"Item-\(id).jpg",kind:.photo,bytes:2,date:nil,input:.custom { file,transfer in
                transfer.requestCameraDownload(on:stuck,cancel:{ lock.withLock { nilHandleCancels += 1 } }) { _ in
                    if id < 2 { try! Data().write(to:file) }
                    return nil
                }
            },resumeKey:"item-\(id)"))
        }
        let plan = try ResumePlan.load(catalog,folder:dest.validated,state:state)!
        var failed = [Int]()
        let backup = Backup(catalog:catalog,destination:dest,timeout:.milliseconds(90),plan:plan) { event in
            if case .failed(let item,_,_) = event { failed.append(item.id) }
        }
        do { try await backup.run(); fatalError("Unresponsive camera consumed the queue") }
        catch is CameraDownloads.Unresponsive {}
        precondition(failed == [0,1] && lock.withLock { nilHandleCancels >= 2 })
        let restored = try ResumePlan.load(catalog,folder:dest.validated,state:state)!
        precondition(restored.queues[0].map(\.id) == [2] && restored.queues[1].map(\.id) == [0,1])

        // Stop must remain available even while waiting for the USB service.
        let stop = Task { try await backup.run() }
        try await Task.sleep(for:.milliseconds(170))
        stop.cancel()
        do { try await stop.value; fatalError("Stop ignored") } catch is CancellationError {}
        precondition(failed == [0,1])
        let names = try fm.contentsOfDirectory(atPath:target.path)
        precondition(!names.contains { $0.hasPrefix(".ipb-") })
        print("Camera and progress cancellation, delayed USB release, late callbacks, repeated stalls, Stop and preserved retries passed")
    }
}

// Simulate a USB source without linking the optional AFC library.
extension Tests {
    static func verifyChunkReader(_ work: URL) async throws {
        let root = work.appending(path:"ChunkReader")
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        let dest = try Destination(root,source:nil)
        for mode in ["ok","short","changed","corrupt"] {
            let item = Media(id:0,name:mode+".JPG",kind:.photo,bytes:4,date:nil,input:.custom { file,transfer in
                var chunks = [Data([1]),Data([2,3]),Data([4])].makeIterator()
                if mode == "short" { _ = chunks.next() }
                try transfer.stream(to:file,read:{ chunks.next() },validate:{
                    if mode == "changed" { throw Problem("Source changed.") }
                    if mode == "corrupt" { try Data([4,3,2,1]).write(to:file) }
                })
            })
            let meter = TransferMeter(now:0)
            do {
                let saved = try await dest.copyResult(item,timeout:.seconds(1),meter:meter) { _,_ in }
                let data = try Data(contentsOf:saved.target)
                precondition(mode == "ok" && data == Data([1,2,3,4]))
                let measured = meter.sample(now:1)
                precondition(measured.read == .measured(bytes:4,seconds:1) && measured.write == measured.read)
            } catch {
                let reasons = ["short":"Incomplete transfer.","changed":"Source changed.","corrupt":"File verification failed."]
                precondition(reasons[mode] == error.localizedDescription)
            }
        }
        let paths = try FileManager.default.subpathsOfDirectory(atPath:root.path)
        precondition(!paths.contains { $0.hasPrefix(".ipb-") })
        precondition(paths.filter { $0.hasSuffix(".JPG") }.count == 1)
        print("Chunked source accounting, short read, changed source, checksum mismatch and cleanup passed")
    }
}

extension Tests {
    @MainActor static func verifyMigration(_ work: URL) async throws {
        let root = work.appending(path:"Migration")
        let state = work.appending(path:"MigrationState")
        let dir = root.appending(path:"2025/251208_JPG")
        let fm = FileManager.default
        try fm.createDirectory(at:dir,withIntermediateDirectories:true)
        let old = dir.appending(path:"different__2.JPG")
        try Data([1,2]).write(to:old)
        try Data([2,1]).write(to:root.appending(path:"wrong.JPG"))
        try fm.createSymbolicLink(at:root.appending(path:"link.JPG"),withDestinationURL:old)
        var reads = 0
        let item = Media(id:0,name:"IMG_E1234.JPG",kind:.photo,bytes:2,date:nil,input:.custom { file,transfer in
            reads += 1
            var chunks = [Data([1,2])].makeIterator()
            try transfer.stream(to:file,read:{ chunks.next() })
        },receipt:"afc-test",resumeKey:"test",readSample:{ precondition($0 == 2) })
        let catalog = Catalog(sourceID:"afc:test",items:[item])
        let speed = try await SpeedCheck.read(catalog)
        precondition(speed.rate != nil)
        let dest = try Destination(root,source:nil,receiptRoot:state,reuseByContent:true)
        let saved = try await dest.copyResult(item,timeout:.seconds(1),meter:TransferMeter()) { _,_ in }
        precondition(!saved.created && saved.target.path == old.resolvingSymlinksInPath().path && saved.day?.digits == "20251208")
        let resumed = try Destination(root,source:nil,receiptRoot:state,reuseByContent:true)
        let created = try await resumed.copy(item,timeout:.seconds(1)) { _,_ in }
        precondition(!created && reads == 1)
        try Data([1,3]).write(to:old)
        let changed = try await resumed.copy(item,timeout:.seconds(1)) { _,_ in }
        let contents = try Data(contentsOf:old)
        precondition(changed && reads == 2 && contents == Data([1,3]))
        let full = try Destination(root,source:nil,receiptRoot:work.appending(path:"Full"),reserveBytes:Int64.max)
        do {
            try await Backup(catalog:catalog,destination:full) { _ in }.run()
            fatalError("Ignored free space reserve")
        } catch is DestinationFull {}
        precondition(reads == 2)
        let slow = Media(id:1,name:"slow.JPG",kind:.photo,bytes:2,date:nil,input:.custom { file,transfer in
            var first = true
            try transfer.stream(to:file,idleLimit:.milliseconds(80),read:{
                if first { first = false; return Data([1]) }
                Thread.sleep(forTimeInterval:0.4)
                return nil
            })
        })
        do {
            _ = try await dest.copy(slow,timeout:.seconds(1)) { _,_ in }
            fatalError("Accepted stalled stream")
        } catch { precondition(error.localizedDescription.contains("stalled")) }
        let connection = NSLock()
        var queue = Catalog()
        for id in 0..<3 {
            queue.add(Media(id:id,name:"serial-\(id).JPG",kind:.photo,bytes:1,date:nil,input:.custom { file,transfer in
                guard connection.try() else { throw BackupInterruption("Previous handle still closing") }
                var chunks = [Data([UInt8(id)])].makeIterator()
                let digest = try transfer.stageStream(to:file,idleLimit:.seconds(1),read:{ chunks.next() },validate:{})
                Thread.sleep(forTimeInterval:0.08)
                connection.unlock()
                if let digest { transfer.finish(.success(digest)) }
            }))
        }
        var completed = 0
        try await Backup(catalog:queue,destination:dest) { event in
            if case .finished = event {
                precondition(connection.try())
                connection.unlock()
                completed += 1
            }
        }.run()
        precondition(completed == 3)
        print("Next request waits for previous stream to close")
        print("Content reuse across names and dates, changed copy, free space guard and stream idle timeout passed")
    }
}

extension Tests {
    @MainActor static func verifyAFCSelection(_ work: URL) async throws {
        let selected = AFCIdentity(identifiers:["000080301234"],location:0)
        precondition(selected.match(["other"]) == nil)
        precondition(selected.match(["000080301234","00008030-1234"]) == nil)
        precondition(AFCIdentity(identifiers:[],location:0).match(["only"]) == nil)

        let model = Model(stateRoot:work.appending(path:"AFCState"))
        let fallback = { Catalog(sourceID:"camera:ptp") }
        var phone = Device(id:"mobile",name:"Phone",icon:"iphone",load:fallback,
                           preferredAFC:{ try AFCReader(matching:selected).scan(progress:$0) })
        func wait() async throws {
            let deadline = ContinuousClock.now + .seconds(5)
            while model.scanning || model.testing || model.running {
                precondition(ContinuousClock.now < deadline,"Device scan did not settle")
                try await Task.sleep(for:.milliseconds(10))
            }
        }
        model.select(phone)
        try await wait()
        precondition(model.transport == .afc && model.catalog.sourceID?.hasPrefix("afc:") == true)
        let destination = work.appending(path:"AFCDestination")
        try FileManager.default.createDirectory(at:destination,withIntermediateDirectories:false)
        model.setDestination(destination)
        try await wait()
        precondition(model.total == 1 && model.speeds.read?.rate != nil && model.canStart)
        model.run()
        try await wait()
        precondition(model.done == 1 && model.failed == 0 && model.copied == 1)
        let files = try Catalog.disk(destination)
        guard let first = files.items.first, case let .file(saved) = first.input else { fatalError("No AFC copy") }
        let data = try Data(contentsOf:saved)
        precondition(first.name == "IMG_0001.JPG" && data == Data("test".utf8))
        model.select(phone,usePTP:true)
        try await wait()
        precondition(model.transport == .ptp && model.catalog.sourceID == "camera:ptp")
        model.sourceNotice(.locked)
        model.sourceNotice(.reading)
        precondition(model.transport == .ptp)
        var locked = true
        let original = phone.preferredAFC!
        phone.preferredAFC = { progress in
            if locked { throw Problem("Locked") }
            return try original(progress)
        }
        model.select(phone)
        try await wait()
        precondition(model.transport == .ptp)
        model.sourceNotice(.locked)
        locked = false
        model.sourceNotice(.reading)
        try await wait()
        precondition(model.transport == .afc)
        let denied = Media(id:0,name:"denied.jpg",kind:.photo,bytes:1,date:nil,
                           input:.custom { _,_ in fatalError() },readSample:{ _ in throw Problem("Denied") })
        let unsupported: [AFCScan.Loader] = [
            { _ in throw Problem("Locked") }, { _ in Catalog() },
            { _ in Catalog(sourceID:"afc:denied",items:[denied]) }
        ]
        for attempt in unsupported {
            phone.preferredAFC = attempt
            model.select(phone)
            try await wait()
            precondition(model.transport == .ptp && model.catalog.sourceID == "camera:ptp")
        }
        let start = ContinuousClock.now
        do {
            _ = try await AFCScan.catalog(timeout:.milliseconds(50)) { _ in
                Thread.sleep(forTimeInterval:0.5)
                return Catalog()
            }
            fatalError("Stalled probe accepted")
        } catch is Problem {}
        precondition(ContinuousClock.now - start < .milliseconds(450))
        phone.preferredAFC = { _ in Thread.sleep(forTimeInterval:0.2); return Catalog() }
        model.select(phone)
        model.deviceLost(phone.id)
        try await Task.sleep(for:.milliseconds(300))
        precondition(model.source == nil && model.transport == nil && model.sourceState == .disconnected)
        print("Exact USB matching, AFC discovery, read-only backup, PTP override, failed probe and disconnect passed")
    }
}

extension Tests {
    @MainActor static func verifyFullDestination(_ work: URL) async throws {
        let target = work.appending(path:"OutOfSpace")
        let state = work.appending(path:"OutOfSpaceState")
        try FileManager.default.createDirectory(at:target,withIntermediateDirectories:false)
        let destination = try Destination(target,source:nil,receiptRoot:state)
        // Standard camera destinations don't use an extra reserve.
        do {
            try destination.checkSpace(for:Int64.max)
            fatalError("Staged a file larger than the drive")
        } catch is DestinationFull {}
        precondition(DestinationFull.matches(CocoaError(.fileWriteOutOfSpace)))
        precondition(!DestinationFull.matches(POSIXError(.EIO)))

        let model = Model(stateRoot:state)
        model.source = Device(id:"usb",name:"Phone",icon:"iphone")
        model.output = target
        model.speeds = SpeedReport(read:.unavailable,write:.unavailable)
        model.catalog = Catalog(sourceID:"camera:space-test")
        let lock = NSLock()
        var attempts = [Int]()
        for id in 0..<3 {
            model.catalog.add(Media(id:id,name:"Space-\(id).JPG",kind:.photo,bytes:1,date:nil,input:.custom { file,transfer in
                let attempt = lock.withLock {
                    attempts.append(id)
                    return attempts.filter { $0 == id }.count
                }
                try Data([UInt8(id)]).write(to:file)
                if id==1 && attempt==1 {
                    throw NSError(domain:"camera",code:1,userInfo:[NSUnderlyingErrorKey:POSIXError(.ENOSPC)])
                }
                transfer.finish(.success(nil))
            },resumeKey:"space-\(id)"))
        }
        func run() async throws {
            model.run()
            let deadline = ContinuousClock.now + .seconds(5)
            while model.running {
                precondition(ContinuousClock.now < deadline)
                try await Task.sleep(for:.milliseconds(10))
            }
        }
        try await run()
        precondition(model.paused && model.needsSpace && model.done==1 && model.failed==0)
        precondition(model.status == "Paused for disk space" && model.canStart && attempts == [0,1])
        let restored = try ResumePlan.load(model.catalog,folder:destination.validated,state:state)!
        precondition(restored.copied==1 && restored.queues[0].map(\.id)==[1,2] && restored.issues.isEmpty)
        let names = try FileManager.default.contentsOfDirectory(atPath:target.path)
        precondition(!names.contains { $0.hasPrefix(".ipb-") })
        try await run()
        precondition(model.phase == .complete && !model.needsSpace && model.done==3 && model.issues.isEmpty)
        precondition(attempts == [0,1,1,2])
        print("Full destination pauses without consuming retries. Resume keeps the same file and checkpoint.")
    }
}
