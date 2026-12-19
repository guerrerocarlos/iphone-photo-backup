import AppKit

let image = NSImage(size:NSSize(width:1024,height:1024))
image.lockFocus()
func color(_ hex:Int) -> NSColor {
    NSColor(srgbRed:CGFloat(hex >> 16)/255,green:CGFloat((hex >> 8) & 255)/255,blue:CGFloat(hex & 255)/255,alpha:1)
}
func rounded(_ x:Int,_ y:Int,_ w:Int,_ h:Int,_ r:Int) -> NSBezierPath {
    NSBezierPath(roundedRect:NSRect(x:x,y:y,width:w,height:h),xRadius:CGFloat(r),yRadius:CGFloat(r))
}
func fill(_ path:NSBezierPath,_ value:Int) { color(value).setFill(); path.fill() }
func gradient(_ path:NSBezierPath,_ a:Int,_ b:Int,_ angle:CGFloat) {
    NSGradient(starting:color(a), ending:color(b))!.draw(in:path,angle:angle)
}
func shadow(_ block:()->Void) {
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow()
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.26)
    shadow.shadowBlurRadius = 22
    shadow.shadowOffset = NSSize(width:0,height:-12)
    shadow.set()
    block()
    NSGraphicsContext.restoreGraphicsState()
}
shadow { fill(rounded(96,96,832,832,190),0x343bd9) }
gradient(rounded(96,96,832,832,190),0x00c9ed,0x4a28dd,-65)
shadow { fill(rounded(310,174,404,682,88),0xffffff) }
let screen = rounded(337,201,350,628,65)
gradient(screen,0xa879fe,0xffc08a,-90)
NSGraphicsContext.saveGraphicsState()
screen.addClip()
fill(NSBezierPath(ovalIn:NSRect(x:528,y:585,width:102,height:102)),0xffefc7)
for (y,c) in [(460,0x724be9),(375,0x2631aa)] {
    let p = NSBezierPath()
    p.move(to:NSPoint(x:320,y:y))
    p.curve(to:NSPoint(x:710,y:y+28),controlPoint1:NSPoint(x:480,y:y+255),controlPoint2:NSPoint(x:480,y:y-76))
    p.line(to:NSPoint(x:710,y:170));p.line(to:NSPoint(x:320,y:170));p.close()
    fill(p,c)
}
NSGraphicsContext.restoreGraphicsState()
fill(rounded(446,771,132,34,17),0x1a2058)
shadow { fill(rounded(195,185,634,141,55),0xffffff) }
gradient(rounded(195,185,634,141,55),0xffffff,0xc9d4f6,-90)
fill(rounded(260,238,238,31,15),0x213169)
fill(rounded(721,235,38,38,19),0x0ab589)
let arrow=NSBezierPath()
arrow.move(to:NSPoint(x:512,y:566));arrow.line(to:NSPoint(x:512,y:394))
arrow.move(to:NSPoint(x:428,y:466));arrow.line(to:NSPoint(x:512,y:382));arrow.line(to:NSPoint(x:596,y:466))
arrow.lineWidth=47;arrow.lineCapStyle = .round;arrow.lineJoinStyle = .round
NSColor.white.setStroke();arrow.stroke()
image.unlockFocus()
try NSBitmapImageRep(data:image.tiffRepresentation!)!.representation(using:.png,properties:[:])!.write(to:URL(fileURLWithPath:"Assets/Icon.png"))
