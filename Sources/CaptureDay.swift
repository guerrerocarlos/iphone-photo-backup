import AVFoundation
import Foundation
import ImageIO

/// A calendar day, kept separate from a timestamp to preserve the camera's local day.
struct CaptureDay {
    let digits: String

    init?(digits: String) {
        guard digits.utf8.count == 8, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
        self.digits = digits
    }

    private static func formatted(_ year: Int, _ month: Int, _ day: Int) -> CaptureDay? {
        guard (1...9999).contains(year), (1...12).contains(month), (1...31).contains(day) else { return nil }
        var calendar = Calendar(identifier:.gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT:0)!
        let parts = DateComponents(year:year,month:month,day:day)
        guard parts.isValidDate(in:calendar) else { return nil }
        return CaptureDay(digits:String(format:"%04d%02d%02d",year,month,day))
    }

    static func timestamp(_ date: Date?) -> CaptureDay? {
        guard let date else { return nil }
        let parts = Calendar(identifier:.gregorian).dateComponents([.year,.month,.day], from:date)
        guard let y = parts.year, let m = parts.month, let d = parts.day else { return nil }
        return formatted(y,m,d)
    }

    static func embedded(_ text: String?) -> CaptureDay? {
        guard let text else { return nil }
        let parts = text.prefix(10).split(whereSeparator:{ $0 == ":" || $0 == "-" })
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2]) else { return nil }
        return formatted(y,m,d)
    }

    private static func metadata(_ file: URL, kind: Kind) async -> CaptureDay? {
        switch kind {
        case .photo:
            let options = [kCGImageSourceShouldCache:false] as CFDictionary
            guard let image = CGImageSourceCreateWithURL(file as CFURL, options),
                  let properties = CGImageSourceCopyPropertiesAtIndex(image,0,options) as? [CFString:Any],
                  let exif = properties[kCGImagePropertyExifDictionary] as? [CFString:Any] else { return nil }
            return embedded(exif[kCGImagePropertyExifDateTimeOriginal] as? String)
                ?? embedded(exif[kCGImagePropertyExifDateTimeDigitized] as? String)
        case .video:
            let asset = AVURLAsset(url:file)
            // The common creationDate can already be normalized to UTC.
            if let metadata = try? await asset.loadMetadata(for:.quickTimeMetadata),
               let original = metadata.first(where: { $0.identifier == .quickTimeMetadataCreationDate }),
               let day = embedded(try? await original.load(.stringValue)) { return day }
            guard let creation = try? await asset.load(.creationDate) else { return nil }
            if let day = embedded(try? await creation.load(.stringValue)) { return day }
            return timestamp(try? await creation.load(.dateValue))
        }
    }

    static func resolve(_ item: Media, file: URL) async throws -> CaptureDay {
        // Metadata is optional. A damaged video must not block the rest of the queue.
        try Task.checkCancellation()
        let (stream, result) = AsyncStream<CaptureDay>.makeStream()
        let reader = Task.detached(priority:.utility) {
            if let day = await metadata(file,kind:item.kind) { result.yield(day) }
            result.finish()
        }
        let deadline = Task.detached {
            do { try await Task.sleep(for:.seconds(3)) } catch { return }
            result.finish()
        }
        defer { deadline.cancel(); reader.cancel() }
        var iterator = stream.makeAsyncIterator()
        let day = await iterator.next()
        try Task.checkCancellation()
        return day ?? timestamp(item.date) ?? CaptureDay(digits:"00000000")!
    }

    func folder(under root: URL, name: String, create: Bool) throws -> URL? {
        let ext = (name as NSString).pathExtension.uppercased()
        guard Kind.detect(name) != nil, !ext.isEmpty else { throw Problem("Invalid media name.") }
        var folder = root
        for component in [String(digits.prefix(4)), String(digits.suffix(6)) + "_" + ext] {
            folder.appendPathComponent(component,isDirectory:true)
            // Validate each level separately, including pre-existing folders.
            var attrs = stat()
            if lstat(folder.path,&attrs) != 0 {
                guard errno == ENOENT else { throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO) }
                guard create else { return nil }
                if mkdir(folder.path,0o755) != 0 && errno != EEXIST {
                    throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)
                }
                guard lstat(folder.path,&attrs) == 0 else { throw Problem("Cannot access the backup folder.") }
            }
            guard attrs.st_mode & S_IFMT == S_IFDIR else {
                throw Problem("Expected a folder at \(folder.path). Check for a file or symbolic link.")
            }
        }
        return folder
    }
}
