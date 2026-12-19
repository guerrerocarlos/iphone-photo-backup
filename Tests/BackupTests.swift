import Foundation

@main struct Tests {
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at:work) }
        let root = work.appendingPathComponent("Card")
        let folder = root.appendingPathComponent("DCIM")
        let target = work.appendingPathComponent("Backup")
        for dir in [folder,target] { try fm.createDirectory(at:dir,withIntermediateDirectories:true) }
        try verifyShortcut(work)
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
            try await Backup(catalog:catalog,destination:dest,workers:4) { event in
                switch event {
                case .finished(_,let added): if added { created += 1 } else { found += 1 }
                case .failed(_,let e,_): fatalError(e)
                default: break
                }
            }.run()
            precondition(created == (pass == 0 ? 3 : 0) && found == 3-created)
        }
        let names = try fm.contentsOfDirectory(atPath:target.path)
        precondition(Set(names) == ["IMG_01.HEIC","IMG_01__2.HEIC","IMG_01.MOV"])
        precondition(fm.contentsEqual(atPath:folder.appendingPathComponent("IMG_01.MOV").path,andPath:target.appendingPathComponent("IMG_01.MOV").path))
        print("Photo and video discovery, concurrent duplicate names, byte verification and repeat backup passed")

        let state = work.appendingPathComponent("state")
        var reads = 0
        let camera = Media(id:9,name:"Camera.JPG",kind:.photo,bytes:2,date:nil,input:.custom { file, transfer in
            reads += 1
            try Data([9,8]).write(to:file)
            transfer.finish(.success(nil))
        },receipt:"test-object")
        for pass in 0...2 {
            let vault = try Destination(target,source:nil,receiptRoot:state)
            if pass == 2 { try Data([1,0]).write(to:target.appendingPathComponent(camera.name)) }
            let created = try await vault.copy(camera,timeout:.seconds(1)) { _,_ in }
            precondition(created == (pass != 1))
        }
        precondition(reads == 2)
        let restored = try Data(contentsOf:target.appendingPathComponent("Camera__2.JPG"))
        precondition(restored == Data([9,8]))
        let moving = Media(id:10,name:"Long.MOV",kind:.video,bytes:8,date:nil,input:.custom { file, transfer in
            for i in 1...8 {
                try Data(repeating:1,count:i).write(to:file)
                Thread.sleep(forTimeInterval:0.06)
            }
            transfer.finish(.success(nil))
        })
        let moved = try await dest.copy(moving,timeout:.milliseconds(200)) { _,_ in }
        precondition(moved)
        print("Verified receipts skip a repeat download, changed copies recover, progressing videos outlive the idle timeout")

        var plan = Catalog()
        let lock = NSLock()
        var attempts = [Int:Int]()
        var pending: Transfer?
        for i in 0..<8 {
            plan.add(Media(id:i,name:"Test-\(i).mov",kind:.video,bytes:2,date:nil,input:.custom { file, transfer in
                let attempt = lock.withLock { attempts[i,default:0] += 1; return attempts[i]! }
                if i == 0 { lock.withLock { pending = transfer }; return }
                if i == 1 && attempt == 1 { throw Problem("Transient failure") }
                try Data(i == 2 ? [1] : [3,4]).write(to:file)
                transfer.finish(.success(nil))
                transfer.finish(.failure(Problem("Duplicate completion")))
            }))
        }
        var finished = 0, errors = 0, live = 0, peak = 0
        try await Backup(catalog:plan,destination:dest,workers:3,timeout:.milliseconds(120)) { event in
            switch event {
            case .began: live += 1; peak = max(peak,live)
            case .finished: live -= 1; finished += 1
            case .failed(_,_,let final): live -= 1; if final { errors += 1 }
            default: break
            }
        }.run()
        pending?.finish(.success(nil))
        precondition(peak <= 3 && peak > 1 && live == 0 && finished == 6 && errors == 2)
        precondition(attempts[0] == 2 && attempts[1] == 2 && attempts[2] == 2)
        var hung = Catalog()
        hung.add(plan.items[0])
        let task = Task { try await Backup(catalog:hung,destination:dest,workers:2) { _ in }.run() }
        try await Task.sleep(for:.milliseconds(40))
        task.cancel()
        do { try await task.value; fatalError("Cancellation ignored") } catch is CancellationError {}
        let files = try fm.contentsOfDirectory(atPath:target.path)
        precondition(!files.contains { $0.hasPrefix(".ipb-") || $0=="Test-0.mov" || $0=="Test-2.mov" })
        print("Worker cap, timeout, serial retry, short download, double callback, cancellation and partial cleanup passed")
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
        try await waitFor { !model.testing }
        let sourceOnly = model.speeds.read
        precondition(sourceOnly?.rate != nil && model.speeds.write == nil && !model.canStart)
        precondition(SpeedReport(read:fast).warning == nil && SpeedReport(write:slow).warning != nil)

        model.setDestination(output)
        precondition(model.testing && !model.canStart)
        model.run()
        precondition(!model.running)
        try await waitFor { !model.testing }
        precondition(model.canStart && !model.attempted && model.speeds.read == sourceOnly)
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
        precondition(model.speedError != nil && !model.canStart)
        model.testSpeed(.read)
        try await waitFor { !model.testing }
        precondition(model.speedError != nil && !model.canStart)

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
        precondition(after.count == 3 && !after.contains { $0.hasPrefix(".ipb-") })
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
