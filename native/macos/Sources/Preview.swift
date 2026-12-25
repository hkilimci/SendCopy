import AppKit
import SwiftUI
import Quartz

/// Full content of a history item: scrollable text, zoomable image, or Quick Look for files.
struct ClipPreview:View {
    let item:ClipEntry
    @State private var image:NSImage?
    @State private var failed=false
    @State private var file:URL?
    var body:some View{
        Group{
            if !item.files.isEmpty{files}
            else if item.kind=="Image"{
                if let image{ZoomableImage(image:image)}
                else if failed{note("This image cannot be shown.")}
                else{ProgressView()}
            }else if let data=item.parts.first(where:{$0.format=="text"})?.data{FullText(id:item.id,data:data)}
            else{note("No text preview for this item.")}
        }
        .frame(maxWidth:.infinity,maxHeight:.infinity)
        .task(id:item.id){
            image=nil;failed=false;file=item.files.first
            if item.kind=="Image"{image=await Thumbnails.image(item,pixels:8192);failed=image==nil}
        }
    }
    private var files:some View{
        VStack(spacing:0){
            if item.files.count>1{
                Picker("File",selection:$file){ForEach(item.files,id:\.self){Text($0.lastPathComponent).tag(Optional($0))}}.labelsHidden().padding(8)
            }
            if let file=file ?? item.files.first{
                if FileManager.default.fileExists(atPath:file.path){QuickLook(url:file)}
                else{note("\(file.lastPathComponent) was moved or deleted.")}
            }
        }
    }
    private func note(_ text:String)->some View{Text(text).foregroundStyle(.secondary).padding().frame(maxWidth:.infinity,maxHeight:.infinity)}
}
/// AppKit text view, because SwiftUI lays out all of a long text at once.
private struct FullText:NSViewRepresentable {
    let id:UUID;let data:Data
    func makeCoordinator()->Coordinator{Coordinator()}
    final class Coordinator{var id:UUID?}
    func makeNSView(context:Context)->NSScrollView{
        let scroll=NSTextView.scrollableTextView();scroll.drawsBackground=false
        if let text=scroll.documentView as? NSTextView{
            text.isEditable=false;text.isRichText=false;text.drawsBackground=false;text.font = .monospacedSystemFont(ofSize:12,weight:.regular)
            text.textColor = .labelColor;text.textContainerInset=NSSize(width:10,height:10);text.layoutManager?.allowsNonContiguousLayout=true
        }
        return scroll
    }
    func updateNSView(_ scroll:NSScrollView,context:Context){
        guard context.coordinator.id != id,let text=scroll.documentView as? NSTextView else{return}
        context.coordinator.id=id;text.string=String(decoding:data,as:UTF8.self);text.scroll(.zero)
    }
}
/// Fits the image, then zooms with a pinch; a double click switches between fit and actual size.
private struct ZoomableImage:NSViewRepresentable {
    let image:NSImage
    final class ZoomView:NSScrollView {
        let picture=NSImageView()
        private var fitted=true
        private var fit:CGFloat{
            guard let size=picture.image?.size,size.width>0,size.height>0,contentSize.width>0,contentSize.height>0 else{return 1}
            return min(1,contentSize.width/size.width,contentSize.height/size.height)
        }
        func show(_ image:NSImage){picture.image=image;picture.frame=NSRect(origin:.zero,size:image.size);fitted=true;zoomToFit()}
        private func zoomToFit(){minMagnification=min(0.05,fit);maxMagnification=8;magnification=fit}
        override func layout(){super.layout();if fitted{zoomToFit()}}
        override func magnify(with event:NSEvent){fitted=false;super.magnify(with:event)}
        override func mouseDown(with event:NSEvent){
            guard event.clickCount==2 else{super.mouseDown(with:event);return}
            fitted.toggle();let point=picture.convert(event.locationInWindow,from:nil)
            if fitted{zoomToFit()}else{setMagnification(fit<1 ? 1:2,centeredAt:point)}
        }
    }
    /// Keeps an image smaller than the view in the middle.
    private final class CenteringClip:NSClipView {
        override func constrainBoundsRect(_ proposed:NSRect)->NSRect{
            var rect=super.constrainBoundsRect(proposed);guard let document=documentView else{return rect}
            if rect.width>document.frame.width{rect.origin.x=(document.frame.width-rect.width)/2}
            if rect.height>document.frame.height{rect.origin.y=(document.frame.height-rect.height)/2}
            return rect
        }
    }
    func makeNSView(context:Context)->ZoomView{
        let view=ZoomView();view.contentView=CenteringClip();view.drawsBackground=false;view.contentView.drawsBackground=false
        view.hasVerticalScroller=true;view.hasHorizontalScroller=true;view.autohidesScrollers=true;view.allowsMagnification=true
        view.picture.imageScaling = .scaleAxesIndependently;view.picture.unregisterDraggedTypes();view.documentView=view.picture;return view
    }
    func updateNSView(_ view:ZoomView,context:Context){if view.picture.image !== image{view.show(image)}}
}
private struct QuickLook:NSViewRepresentable {
    let url:URL
    func makeNSView(context:Context)->QLPreviewView{
        let view=QLPreviewView(frame:.zero,style:.normal) ?? QLPreviewView();view.shouldCloseWithWindow=false;view.autostarts=false;return view
    }
    func updateNSView(_ view:QLPreviewView,context:Context){if (view.previewItem as? NSURL) as URL? != url{view.previewItem=url as NSURL}}
    static func dismantleNSView(_ view:QLPreviewView,coordinator:()){view.close()}
}
