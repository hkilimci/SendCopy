import AppKit
import SwiftUI

/// The SendCopy logo, with the same shapes and colors as `landing/logo.svg`. Its square has a side of 24.
enum Logo {
    static let green=NSColor(srgbRed:0x79/255,green:0xB9/255,blue:0x9B/255,alpha:1)
    static let blue=NSColor(srgbRed:0x5B/255,green:0x80/255,blue:0xCC/255,alpha:1)
    static let strokes:[(path:CGPath,color:NSColor)]=[(back,green),(front,blue),(plane,green)]
    private static func p(_ x:CGFloat,_ y:CGFloat)->CGPoint{CGPoint(x:x,y:y)}
    private static let back:CGPath={
        let path=CGMutablePath();path.move(to:p(4,16))
        path.addArc(tangent1End:p(2,16),tangent2End:p(2,14),radius:2);path.addArc(tangent1End:p(2,2),tangent2End:p(4,2),radius:2)
        path.addArc(tangent1End:p(16,2),tangent2End:p(16,4),radius:2);return path
    }()
    private static let front:CGPath={
        let path=CGMutablePath();path.move(to:p(22,11))
        path.addArc(tangent1End:p(22,8),tangent2End:p(20,8),radius:2);path.addArc(tangent1End:p(8,8),tangent2End:p(8,10),radius:2)
        path.addArc(tangent1End:p(8,22),tangent2End:p(10,22),radius:2);path.addLine(to:p(13,22));return path
    }()
    private static let plane:CGPath={
        let right=p(22.385,13.615),bottom=p(18.764,22.833),fold=p(17.117,18.882),left=p(13.167,17.242)
        let path=CGMutablePath();path.move(to:p(18,15.340))
        path.addArc(tangent1End:right,tangent2End:bottom,radius:0.5);path.addArc(tangent1End:bottom,tangent2End:fold,radius:0.5)
        path.addArc(tangent1End:fold,tangent2End:left,radius:1);path.addArc(tangent1End:left,tangent2End:right,radius:0.5)
        path.closeSubpath();return path
    }()
    /// For the menu bar. The dot says that something waits for an answer. macOS colors a plain image to match the menu bar.
    static func image(side:CGFloat=18,attention:Bool=false,plain:Bool=false)->NSImage{
        let image=NSImage(size:NSSize(width:side,height:side),flipped:true){_ in
            guard let context=NSGraphicsContext.current?.cgContext else{return false}
            context.scaleBy(x:side/24,y:side/24);context.setLineWidth(2);context.setLineCap(.round);context.setLineJoin(.round)
            for stroke in strokes{context.addPath(stroke.path);context.setStrokeColor((plain ? NSColor.black:stroke.color).cgColor);context.strokePath()}
            if attention{
                let dot=CGRect(x:15,y:0,width:9,height:9)
                context.setBlendMode(.clear);context.fillEllipse(in:dot.insetBy(dx:-1.5,dy:-1.5));context.setBlendMode(.normal)
                context.setFillColor((plain ? NSColor.black:NSColor.systemOrange).cgColor);context.fillEllipse(in:dot)
            }
            return true
        }
        image.isTemplate=plain
        image.accessibilityDescription=attention ? "SendCopy, waiting for your answer":"SendCopy";return image
    }
}
struct LogoMark:View {
    let side:CGFloat
    var body:some View{Image(nsImage:Logo.image(side:side)).accessibilityHidden(true)}
}
