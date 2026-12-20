import Foundation
import CryptoKit

// This experimental target never opens an Image Capture session. Keep a
// single AFC connection pinned to the one attached USB device for the run.
final class AFCReader {
    private let device: idevice_t
    private let client: afc_client_t
    private let identity: String
    private let access = NSLock()

    init() throws {
        var devices: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
        var count: Int32 = 0
        guard idevice_get_device_list(&devices,&count) == IDEVICE_E_SUCCESS, let devices else {
            throw Problem("Could not list USB devices.")
        }
        defer { idevice_device_list_free(devices) }
        guard count == 1, let id = devices[0] else { throw Problem("Connect exactly one trusted iPhone or iPad.") }
        identity = SHA256.hash(data:Data(String(cString:id).utf8)).hex
        var phone: idevice_t?
        guard idevice_new(&phone,id) == IDEVICE_E_SUCCESS, let phone else { throw Problem("Could not open device.") }
        var afc: afc_client_t?
        guard afc_client_start_service(phone,&afc,"iPhone Photos Backup AFC trial") == AFC_E_SUCCESS, let afc else {
            idevice_free(phone)
            throw Problem("Could not open AFC. Unlock the device and check trust.")
        }
        device = phone
        client = afc
    }

    deinit {
        afc_client_free(client)
        idevice_free(device)
    }

    private func checkConnection(_ status: afc_error_t) throws {
        if [AFC_E_SERVICE_NOT_CONNECTED,AFC_E_MUX_ERROR,AFC_E_OP_TIMEOUT,AFC_E_OP_INTERRUPTED,
            AFC_E_PERM_DENIED,AFC_E_NOT_ENOUGH_DATA].contains(status) {
            throw BackupInterruption("AFC connection unavailable. Reconnect, unlock and refresh the source.")
        }
    }

    private func strings(_ path: String, directory: Bool, optional: Bool = false) throws -> [String] {
        var raw: UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?
        let status = directory ? afc_read_directory(client,path,&raw) : afc_get_file_info(client,path,&raw)
        try checkConnection(status)
        if optional && status == AFC_E_OBJECT_NOT_FOUND { return [] }
        guard status == AFC_E_SUCCESS, let raw else { throw Problem("AFC metadata error \(status.rawValue) at \(path)") }
        defer { afc_dictionary_free(raw) }
        var result = [String]()
        while let value = raw[result.count] {
            guard let text = String(validatingUTF8:value) else { throw Problem("Invalid AFC filename.") }
            result.append(text)
        }
        if !directory { return result }
        return try result.filter { name in
            guard name != ".", name != ".." else { return false }
            guard !name.isEmpty, !name.contains("/") else { throw Problem("Invalid AFC path component.") }
            return true
        }.sorted()
    }

    private struct Stamp: Equatable {
        let size: Int64
        let modified, birth: Int64
        var date: Date { Date(timeIntervalSince1970:Double(birth)/1e9) }
    }

    private func attributes(_ path: String) throws -> [String:String] {
        let entries = try strings(path,directory:false)
        guard entries.count.isMultiple(of:2) else { throw Problem("Incomplete AFC metadata.") }
        var info = [String:String]()
        for i in stride(from:0,to:entries.count,by:2) { info[entries[i]] = entries[i+1] }
        return info
    }

    private func stamp(_ path: String) throws -> Stamp {
        let info = try attributes(path)
        guard info["st_ifmt"] == "S_IFREG", let n = Int64(info["st_size"] ?? ""), n > 0,
              let modified = Int64(info["st_mtime"] ?? "") else { throw Problem("Invalid AFC file at " + path) }
        return Stamp(size:n,modified:modified,birth:Int64(info["st_birthtime"] ?? "") ?? modified)
    }

    private func withFile(_ path: String, expected: Stamp, body: (UInt64) throws -> Void) throws {
        guard access.try() else { throw BackupInterruption("A previous AFC request is still active. Refresh the source.") }
        defer { access.unlock() }
        guard try stamp(path) == expected else { throw Problem("Source changed since the scan.") }
        var handle: UInt64 = 0
        let result = afc_file_open(client,path,AFC_FOPEN_RDONLY,&handle)
        try checkConnection(result)
        guard result == AFC_E_SUCCESS else { throw Problem("AFC open error \(result.rawValue)") }
        defer { afc_file_close(client,handle) }
        try body(handle)
    }

    private func chunk(_ handle: UInt64, remaining: inout Int64) throws -> Data? {
        if remaining == 0 { return nil }
        let length = Int(min(remaining,1024*1024))
        var bytes = Data(count:length)
        var count: UInt32 = 0
        let status = bytes.withUnsafeMutableBytes { buffer in
            afc_file_read(client,handle,buffer.baseAddress!.assumingMemoryBound(to:CChar.self),UInt32(length),&count)
        }
        try checkConnection(status)
        guard status == AFC_E_SUCCESS, count > 0, count <= length else {
            throw Problem("Short or failed AFC read (\(status.rawValue)).")
        }
        bytes.count = Int(count)
        remaining -= Int64(count)
        return bytes
    }

    private func copy(_ path: String, expected: Stamp, to file: URL, transfer: Transfer) throws {
        var digest: String?
        try withFile(path,expected:expected) { handle in
            var remaining = expected.size
            digest = try transfer.stageStream(to:file,idleLimit:.seconds(Backup.startTimeoutSeconds),read:{
                try chunk(handle,remaining:&remaining)
            },validate:{
                guard remaining == 0, try stamp(path) == expected else { throw Problem("Incomplete or changed AFC file.") }
            })
        }
        // withFile closes the AFC handle and releases the connection lock.
        if let digest { transfer.finish(.success(digest)) }
    }

    func scan() throws -> Catalog {
        var catalog = Catalog(sourceID:"afc:" + identity)
        func add(_ name: String, _ path: String) throws {
            try Task.checkCancellation()
            guard let kind = Kind.detect(name) else { return }
            let meta = try stamp(path)
            let key = SHA256.hash(data:Data([identity,path,String(meta.size),String(meta.birth),String(meta.modified)].joined(separator:"\0").utf8)).hex
            catalog.add(Media(id:catalog.items.count,name:name,kind:kind,bytes:meta.size,date:meta.date,
                input:.custom { [self] file,transfer in try copy(path,expected:meta,to:file,transfer:transfer) },
                receipt:"afc-"+key,modificationDate:Date(timeIntervalSince1970:Double(meta.modified)/1e9),resumeKey:key,
                readSample:{ [self] size in
                    try withFile(path,expected:meta) { handle in
                        var remaining = Int64(size)
                        while try chunk(handle,remaining:&remaining) != nil {}
                    }
                }))
        }
        let originals = "/DCIM", edits = "/PhotoData/Mutations/DCIM"
        for folder in try strings(originals,directory:true) where !folder.hasPrefix(".") {
            let dir = originals + "/" + folder
            switch try attributes(dir)["st_ifmt"] {
            case "S_IFDIR":
                for name in try strings(dir,directory:true) { try add(name,dir+"/"+name) }
            case "S_IFREG": try add(folder,dir)
            default: continue
            }
        }
        for folder in try strings(edits,directory:true,optional:true) where !folder.hasPrefix(".") {
            let dir = edits + "/" + folder
            guard try attributes(dir)["st_ifmt"] == "S_IFDIR" else { continue }
            for stem in try strings(dir,directory:true) where !stem.hasPrefix(".") {
                let adjustments = dir + "/" + stem + "/Adjustments"
                for name in try strings(adjustments,directory:true,optional:true) {
                    let base = (name as NSString).deletingPathExtension
                    guard base.lowercased() == "fullsizerender" else { continue }
                    let output = stem.hasPrefix("IMG_") ? "IMG_E" + stem.dropFirst(4) : stem + "_edited"
                    try add(output + "." + (name as NSString).pathExtension.uppercased(),adjustments+"/"+name)
                }
            }
        }
        // Prioritize the full-size JPEG edits that can block Image Capture.
        func priority(_ item: Media) -> Bool {
            item.name.hasPrefix("IMG_E") && item.name.hasSuffix(".JPG")
        }
        catalog.items = catalog.items.filter(priority) + catalog.items.filter { !priority($0) }
        return catalog
    }
}
