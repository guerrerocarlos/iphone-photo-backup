import SwiftUI

// Render the real transfer UI with synthetic names, without starting discovery.
@main struct Preview {
    @MainActor static func main() throws {
        let app = NSApplication.shared
        app.appearance = NSAppearance(named:.aqua)
        let m = Model()
        let phone = Device(id:"demo",name:"iPhone 16 Pro",icon:"iphone")
        m.source = phone
        m.devices.cameras = [phone]
        m.devices.volumes = [Device(id:"drive",name:"Photo Archive",icon:"externaldrive")]
        m.output = URL(fileURLWithPath:"/Volumes/Photo Archive/Camera Roll")
        m.space = 784_000_000_000
        m.liveSpeeds = SpeedReport(read:.measured(bytes:143_500_000,seconds:5),
                               write:.measured(bytes:142_000_000,seconds:5))
        m.phase = .copying
        for i in 0..<1840 {
            let video = i % 7 == 0
            let bytes = video ? 143_700_000 : 4_200_000 + (i % 8)*300_000
            let item = Media(id:i,name:"IMG_\(3914+i)."+(video ? "MOV":"HEIC"),
                             kind:video ? .video:.photo,bytes:Int64(bytes),date:nil,input:.custom { _,_ in })
            m.catalog.add(item)
            if i < 1190 { m.event(.finished(item,i >= 183)) }
            else if i == 1190 {
                m.event(.began(item,0))
                m.event(.progress(i,Int64(bytes*(i-1188)/4),false))
            }
        }
        let size = NSSize(width:1010,height:675)
        let window = NSWindow(contentRect:NSRect(origin:.zero,size:size),styleMask:[.titled,.closable,.miniaturizable,.resizable],backing:.buffered,defer:false)
        window.title = "iPhone Photos Backup"
        let version = try String(contentsOfFile:"VERSION",encoding:.utf8).trimmingCharacters(in:.whitespacesAndNewlines)
        let view = NSHostingView(rootView:Interface(model:m,devices:m.devices,releases:ReleaseCheck(version:version),homebrew:false))
        window.contentView = view
        window.setContentSize(size)
        window.layoutIfNeeded()
        window.displayIfNeeded()
        RunLoop.current.run(until:Date(timeIntervalSinceNow:0.3))
        let frame = view.superview!
        let rep = frame.bitmapImageRepForCachingDisplay(in:frame.bounds)!
        frame.cacheDisplay(in:frame.bounds,to:rep)
        try rep.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:".build/Preview.png"))
    }
}
