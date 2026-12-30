import AppKit
import SwiftUI

/// Shows a code for some seconds in the corner of the screen. The user has to see who sent it before pasting it, and no
/// window of SendCopy may be open.
@MainActor
final class CodeWindow{
    private var panel:NSPanel?,end:Task<Void,Never>?
    func show(_ code:ReceivedCode){
        end?.cancel();panel?.orderOut(nil)
        let view=NSHostingView(rootView:CodeView(code:code));view.setFrameSize(view.fittingSize)
        let panel=NSPanel(contentRect:NSRect(origin:.zero,size:view.fittingSize),styleMask:[.borderless,.nonactivatingPanel],backing:.buffered,defer:false)
        panel.contentView=view;panel.isOpaque=false;panel.backgroundColor = .clear;panel.hasShadow=true;panel.level = .statusBar;panel.hidesOnDeactivate=false
        panel.ignoresMouseEvents=true;panel.isReleasedWhenClosed=false;panel.collectionBehavior=[.canJoinAllSpaces,.fullScreenAuxiliary]
        // A shared screen shows the desktop, but not this code.
        panel.sharingType = .none
        if let screen=(NSScreen.screens.first{NSMouseInRect(NSEvent.mouseLocation,$0.frame,false)} ?? NSScreen.main)?.visibleFrame{
            panel.setFrameOrigin(NSPoint(x:screen.maxX-panel.frame.width-16,y:screen.maxY-panel.frame.height-16))
        }
        panel.orderFrontRegardless();self.panel=panel
        end=Task{[weak self] in try? await Task.sleep(nanoseconds:8_000_000_000);guard !Task.isCancelled else{return};self?.panel?.orderOut(nil);self?.panel=nil}
    }
}
private struct CodeView:View{
    let code:ReceivedCode
    var body:some View{
        HStack(spacing:12){
            LogoMark(side:30)
            VStack(alignment:.leading,spacing:2){
                Text(code.code).font(.system(size:22,weight:.semibold,design:.monospaced))
                Text("From \(code.source), on \(code.device)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Text("Ready to paste for \(Int(ReceivedCode.lifetime)) seconds").font(.caption).foregroundStyle(.secondary)
            }
        }.padding(14).frame(maxWidth:360).background(Color(nsColor:.windowBackgroundColor),in:RoundedRectangle(cornerRadius:12)).fixedSize()
    }
}
