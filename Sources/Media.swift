import Foundation
import ImageCaptureCore
import UniformTypeIdentifiers
import CryptoKit

struct Problem: LocalizedError {
    let errorDescription: String?
    init(_ text: String) { errorDescription = text }
}

enum Kind: String {
    case photo, video
    var icon: String { self == .photo ? "photo" : "film" }
    static func detect(_ name: String) -> Kind? {
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains("\0") else { return nil }
        let ext = (name as NSString).pathExtension.lowercased()
        switch ext {
        case "mov","mp4","m4v","avi","mkv","3gp","mts","m2ts","mpg","mpeg","webm","insv","360","mxf": return .video
        case "jpg","jpeg","heic","heif","avif","png","dng","cr2","cr3","nef","arw","raf","orf","rw2","gpr","raw","tif","tiff","webp","gif","hif": return .photo
        case "aae","thm","lrv","xmp": return nil
        default:
            guard let type = UTType(filenameExtension: ext) else { return nil }
            if type.conforms(to: .movie) || type.conforms(to: .video) { return .video }
            return type.conforms(to: .image) ? .photo : nil
        }
    }
}

struct Media: Identifiable {
    enum Input {
        case camera(ICCameraFile, CameraDownloads)
        case file(URL)
        case custom((URL, Transfer) throws -> Void)
    }
    let id: Int
    let name: String
    let kind: Kind
    let bytes: Int64
    let date: Date?
    let input: Input
    var receipt: String? = nil
    var modificationDate: Date? = nil
    var resumeKey: String? = nil
    var readSample: ((Int) throws -> Void)? = nil

    func failureDescription(_ reason: String) -> String {
        let location: String
        switch input {
        case .file(let url): location = url.path
        case .camera(let file,_): location = (file.parentFolder?.name.map { $0 + "/" } ?? "") + name
        case .custom: location = name
        }
        return location + " — " + reason
    }
}

struct Catalog {
    var sourceID: String?
    var items: [Media] = []
    var issues: [String] = []
    var videos = 0
    var bytes: Int64 = 0

    mutating func add(_ item: Media) {
        items.append(item)
        if item.kind == .video { videos += 1 }
        bytes += item.bytes
    }

    static func disk(_ root: URL) throws -> Catalog {
        let volume = try? root.resourceValues(forKeys:[.volumeUUIDStringKey]).volumeUUIDString
        var result = Catalog(sourceID:"disk:" + (volume ?? "") + ":" + root.standardizedFileURL.path)
        let keys: Set<URLResourceKey> = [.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey,.creationDateKey,.contentModificationDateKey,.attributeModificationDateKey]
        guard let sequence = FileManager.default.enumerator(at: root, includingPropertiesForKeys: Array(keys),
            options: [.skipsHiddenFiles,.skipsPackageDescendants], errorHandler: { url, error in
                result.issues.append(url.path + " — " + error.localizedDescription)
                return !Task.isCancelled
            }) else { throw Problem("Cannot read this source.") }
        var types = [String:Kind]()
        for case let url as URL in sequence {
            try Task.checkCancellation()
            let ext = url.pathExtension.lowercased()
            guard let kind = types[ext] ?? Kind.detect(url.lastPathComponent) else { continue }
            types[ext] = kind
            do {
                let v = try url.resourceValues(forKeys: keys)
                guard v.isRegularFile == true, v.isSymbolicLink != true else { continue }
                let times = [v.creationDate,v.contentModificationDate,v.attributeModificationDate]
                let fields = [url.path,String(v.fileSize ?? 0)] + times.map { $0.map { String($0.timeIntervalSince1970) } ?? "" }
                let key = Data(SHA256.hash(data:Data(fields.joined(separator:"\0").utf8))).base64EncodedString()
                result.add(Media(id: result.items.count, name: url.lastPathComponent, kind: kind,
                    bytes: Int64(v.fileSize ?? 0), date: [v.creationDate,v.contentModificationDate].compactMap { $0 }.min(),
                    input: .file(url), modificationDate: v.contentModificationDate, resumeKey:v.contentModificationDate == nil ? nil : key))
            } catch { result.issues.append(url.path + " — " + error.localizedDescription) }
        }
        return result
    }

    static func camera(_ objects: [ICCameraItem], device: String?) throws -> Catalog {
        var result = Catalog(sourceID:device.flatMap { $0.isEmpty ? nil : "camera:" + $0 })
        let downloads = CameraDownloads()
        var seen = Set<String>()
        for object in objects {
            try Task.checkCancellation()
            guard let file = object as? ICCameraFile, let name = file.name, let kind = Kind.detect(name) else { continue }
            let date = file.fileCreationDate ?? file.fileModificationDate ?? file.creationDate ?? file.modificationDate
            var item = Media(id: result.items.count, name: name, kind: kind, bytes: max(0,file.fileSize),
                             date: date, input: .camera(file,downloads))
            if let device, !device.isEmpty, let date, item.bytes > 0 {
                let fields = [device, file.parentFolder?.name ?? "", name, String(date.timeIntervalSince1970), String(item.bytes)]
                let key = SHA256.hash(data: Data(fields.joined(separator:"\0").utf8)).hex
                item.resumeKey = key + (file.fileModificationDate.map { "-" + String($0.timeIntervalSince1970) } ?? "")
                if seen.insert(key).inserted { item.receipt = key }
            }
            result.add(item)
        }
        return result
    }
}

extension SHA256.Digest {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}
