import AppKit
import ImageCaptureCore
import SwiftUI

struct Device: Identifiable {
    let id: String
    let name: String
    let icon: String
    var camera: ICCameraDevice?
    var url: URL?
    var load: (() throws -> Catalog)?
    var preferredAFC: AFCScan.Loader?
}

enum SourceState: Equatable {
    case idle, reading, locked, failed(String), newMedia, disconnected
}

@MainActor
final class Devices: NSObject, ObservableObject, @preconcurrency ICDeviceBrowserDelegate, @preconcurrency ICCameraDeviceDelegate {
    private let browser = ICDeviceBrowser()
    @Published var cameras: [Device] = []
    @Published var volumes: [Device] = []
    var opened: ICCameraDevice?
    var didCatalog: (([ICCameraItem],String?) -> Void)?
    var didLose: ((String) -> Void)?
    var status: ((SourceState) -> Void)?
    private var ready = false

    func start(alternate: Device? = nil) {
        guard !browser.isBrowsing else { return }
        if let alternate {
            cameras = [alternate]
        } else {
            browser.delegate = self
            browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue:ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue)!
            browser.start()
        }
        let events = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification,NSWorkspace.didUnmountNotification] {
            events.addObserver(self,selector:#selector(mountChanged),name:name,object:nil)
        }
        listVolumes()
    }

    @objc private func mountChanged(_ note: Notification) {
        if note.name == NSWorkspace.didUnmountNotification, let url = note.userInfo?[NSWorkspace.volumeURLUserInfoKey] as? URL {
            didLose?(url.path)
        }
        listVolumes()
    }

    func listVolumes() {
        Task {
            volumes = await Task.detached {
                let keys: Set<URLResourceKey> = [.volumeIsInternalKey,.volumeLocalizedNameKey,.volumeIsLocalKey]
                let drives = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys:Array(keys), options:.skipHiddenVolumes) ?? []
                return drives.compactMap { url -> Device? in
                    guard url.path.hasPrefix("/Volumes/"), let info = try? url.resourceValues(forKeys:keys),
                          info.volumeIsInternal != true, info.volumeIsLocal != false else { return nil }
                    return Device(id:url.path,name:info.volumeLocalizedName ?? url.lastPathComponent,icon:"externaldrive",url:url)
                }.sorted { $0.name < $1.name }
            }.value
        }
    }

    func open(_ camera: ICCameraDevice?) {
        if opened === camera, let camera, ready { catalog(camera); return }
        if opened !== camera {
            opened?.requestCloseSession()
            opened = camera
        }
        ready = false
        guard let camera else { return }
        camera.delegate = self
        if camera.isAccessRestrictedAppleDevice { status?(.locked) }
        if !camera.hasOpenSession { camera.requestOpenSession() }
        else if camera.contentCatalogPercentCompleted == 100 { ready = true; catalog(camera) }
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        guard let camera = device as? ICCameraDevice, !cameras.contains(where: { $0.camera === camera }) else { return }
        let name = camera.name ?? "USB camera"
        let symbol = name.lowercased().contains("ipad") ? "ipad" : name.lowercased().contains("iphone") || camera.isAccessRestrictedAppleDevice ? "iphone" : "camera"
        var source = Device(id:"camera-"+String(ObjectIdentifier(camera).hashValue),name:name,icon:symbol,camera:camera)
        if camera.usbVendorID == 0x05ac || symbol == "iphone" || symbol == "ipad" {
            let identifiers = [camera.serialNumberString,camera.uuidString,camera.persistentIDString].compactMap { $0 }
            let selected = AFCIdentity(identifiers:identifiers,location:camera.usbLocationID)
            source.preferredAFC = { progress in try AFCReader(matching:selected).scan(progress:progress) }
        }
        cameras.append(source)
    }
    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) { didRemove(device) }
    func didRemove(_ device: ICDevice) {
        if let d = cameras.first(where: { $0.camera === device }) { didLose?(d.id) }
        cameras.removeAll { $0.camera === device }
        if device === opened { opened = nil; ready = false }
        device.delegate = nil
    }
    func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        guard device === opened else { if error == nil { device.requestCloseSession() }; return }
        if let error { status?(.failed(error.localizedDescription)) }
    }
    func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {
        guard device === opened else { device.delegate = nil; return }
        opened = nil; ready = false
        if let d = cameras.first(where: { $0.camera === device }) { didLose?(d.id) }
    }
    func deviceDidBecomeReady(withCompleteContentCatalog camera: ICCameraDevice) {
        guard camera === opened else { return }
        ready = true
        catalog(camera)
    }
    private func catalog(_ camera: ICCameraDevice) {
        guard !camera.isAccessRestrictedAppleDevice else { status?(.locked); return }
        let id = [camera.uuidString,camera.persistentIDString,camera.serialNumberString].compactMap { $0 }.first { !$0.isEmpty }
        didCatalog?(camera.mediaFiles ?? [],id)
    }
    func cameraDeviceDidRemoveAccessRestriction(_ camera: ICDevice) {
        if let camera = camera as? ICCameraDevice, camera === opened {
            status?(.reading)
            if ready, camera === opened { catalog(camera) }
        }
    }
    func cameraDeviceDidEnableAccessRestriction(_ camera: ICDevice) {
        if camera === opened { status?(.locked) }
    }
    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        if ready && camera === opened && !items.isEmpty { status?(.newMedia) }
    }
    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable:Any]?, for item: ICCameraItem, error: Error?) {}
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
}
