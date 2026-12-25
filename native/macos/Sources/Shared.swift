import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Icon or image preview of a history item.
struct ClipIcon:View {
    let item:ClipEntry
    @State private var image:NSImage?
    var body:some View{
        Group{
            if let image=image ?? Thumbnails.cached(item,pixels:76){Image(nsImage:image).resizable().aspectRatio(contentMode:.fit).frame(width:38,height:38).background(Color.black.opacity(0.06),in:RoundedRectangle(cornerRadius:5))}
            else{Image(systemName:item.symbol).font(.system(size:17)).frame(width:38,height:38).foregroundStyle(.secondary).background(Color(nsColor:.controlBackgroundColor),in:RoundedRectangle(cornerRadius:7))}
        }.task(id:item.id){image=await Thumbnails.image(item,pixels:76)}
    }
}
struct ClipLabel:View {
    let item:ClipEntry
    var shortcut:Int?=nil
    var pinned=false
    /// Shows the pin button when set.
    var togglePin:(()->Void)?=nil
    var body:some View{
        HStack(spacing:10){
            ClipIcon(item:item)
            VStack(alignment:.leading,spacing:3){
                Text(item.title).font(.system(size:12,weight:.medium)).lineLimit(2).frame(maxWidth:.infinity,alignment:.leading)
                HStack(spacing:5){Text(item.kind);Text("·");Text(item.origin);Spacer();TimelineView(.periodic(from:item.created,by:60)){Text(item.age(at:$0.date))}}.font(.caption2).foregroundStyle(.secondary).lineLimit(1)
            }
            if let shortcut{
                VStack(spacing:4){
                    Text("⌘\(shortcut+1)").font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                    if let togglePin{
                        Button(action:togglePin){Image(systemName:pinned ? "pin.fill":"pin").font(.system(size:11)).foregroundStyle(pinned ? Color.accentColor:Color.secondary).frame(width:22,height:16).contentShape(Rectangle())}
                            .buttonStyle(.plain).help(pinned ? "Unpin from ⌘\(shortcut+1)":"Keep on ⌘\(shortcut+1)").accessibilityLabel(pinned ? "Unpin":"Pin to Command \(shortcut+1)")
                    }
                }.frame(width:26)
            }
        }
    }
}
struct SendItems:View {
    @ObservedObject var model:AppModel
    let item:ClipEntry
    var share:()->Void={}
    var body:some View{
        ForEach(model.peers.filter{$0.online}){peer in Button(peer.name){model.send(item,to:peer)}.disabled(!model.canSend || (model.busy && item.files.isEmpty))}
        let known=model.outside.filter{$0.online && $0.reachable}
        if !known.isEmpty{Section("Known devices"){ForEach(known){device in Button(device.name){model.send(item,to:device.peer)}.disabled(!model.canSend || (model.busy && item.files.isEmpty))}}}
        Divider()
        Button("Send with one-time code"){model.share(item);share()}.disabled(!model.canShare || item.files.count>1)
    }
}
/// Devices that ask to join this group.
struct JoinCards:View {
    @ObservedObject var model:AppModel
    var body:some View{
        ForEach(model.joinRequests){request in
            HStack{
                VStack(alignment:.leading,spacing:2){Text("\(request.name) wants to join your group").lineLimit(1);Text(request.platform).font(.caption).foregroundStyle(.secondary)}
                Spacer()
                Button("Decline"){model.answer(request,accept:false)}
                Button("Accept"){model.answer(request,accept:true)}.buttonStyle(.borderedProminent)
            }.padding(10).background(Color.accentColor.opacity(0.09),in:RoundedRectangle(cornerRadius:9)).disabled(model.busy)
        }
    }
}
/// Devices of the last one-time codes, which the user can save.
struct ContactRows:View {
    @ObservedObject var model:AppModel
    var body:some View{
        ForEach(model.suggestions){contact in
            HStack{
                VStack(alignment:.leading){Text("Save \(contact.name)?").lineLimit(1);Text("Then you can send to each other without a code.").font(.caption).foregroundStyle(.secondary)}
                Spacer()
                Button("Not now"){model.dismiss(contact)}
                Button("Save"){model.save(contact)}.disabled(!model.connected || model.busy)
            }
        }
    }
}
/// Offers that need the user's approval.
struct IncomingCards:View {
    @ObservedObject var model:AppModel
    var body:some View{
        ForEach(model.offers){offer in
            VStack(alignment:.leading,spacing:7){
                Label(offer.bundle ? "Incoming clipboard":"Incoming file",systemImage:"arrow.down.circle.fill").font(.subheadline.weight(.medium))
                Text("\(offer.sender) · \(ByteCountFormatter.string(fromByteCount:Int64(offer.size),countStyle:.file))").font(.caption).foregroundStyle(.secondary)
                if !offer.bundle{Text(offer.name).lineLimit(1).font(.caption)}
                HStack{
                    Button("Decline"){model.reject(offer)};Spacer()
                    if !offer.bundle && offer.route != "one-time"{Button("Receive all"){model.accept(offer,all:true)}.help("Also accept the next files from \(offer.sender) until none arrive for two minutes")}
                    Button("Receive"){model.accept(offer)}.buttonStyle(.borderedProminent)
                }
            }.padding(10).background(Color.accentColor.opacity(0.09),in:RoundedRectangle(cornerRadius:9))
        }
        if let offer=model.textOffer{
            HStack{Label("Text from \((offer["from"] as? [String:Any])?["deviceName"] as? String ?? "another device")",systemImage:"text.bubble").lineLimit(1);Spacer();Button("Decline"){model.respondText(false)};Button("Accept"){model.respondText(true)}}.font(.caption).disabled(model.busy)
        }
    }
}
/// Actions that fit the state of one transfer.
struct TransferButtons:View {
    @ObservedObject var model:AppModel
    let job:TransferJob
    @State private var confirmDiscard=false
    var body:some View{
        Group{
            if model.running.contains(job.id){Button("Cancel"){model.cancel(job)}}
            else if job.problem==nil{Button("Remove"){model.discard([job])}}
            else{HStack{Button("Retry"){model.retry([job])}.disabled(!model.connected);Button("Discard"){confirmDiscard=true}}}
        }
        .alert("Discard this transfer?",isPresented:$confirmDiscard){
            Button("Discard",role:.destructive){model.discard([job])}
            Button("Cancel",role:.cancel){}
        }message:{Text(job.saved ? "The content is already saved on this Mac. Only the confirmation to the sender is missing.":"It also ends on the other device. Parts that already arrived are deleted.")}
    }
}
/// The most relevant transfer and a notice, below a line. Without them it takes no space.
struct StatusFooter:View {
    @ObservedObject var model:AppModel
    var body:some View{
        if !model.transfers.isEmpty || model.notice != nil{Divider();content.padding(10)}
    }
    private var content:some View{
        VStack(alignment:.leading,spacing:5){
            if let job=model.transfers.first(where:{model.running.contains($0.id)}) ?? model.transfers.first(where:{$0.problem != nil}) ?? model.transfers.first{
                if let done=model.progress[job.id],done.waitingFor==nil{ProgressView(value:done.share).progressViewStyle(.linear)}
                HStack{
                    Text(job.title).fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    if model.transfers.count>1{Text("+\(model.transfers.count-1) more").foregroundStyle(.secondary)}
                    Spacer()
                    TransferButtons(model:model,job:job)
                }.font(.caption)
            }
            if let notice=model.notice{
                HStack{
                    Text(notice).font(.caption).lineLimit(3).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true);Spacer()
                    Button{model.dismissNotice()}label:{Image(systemName:"xmark").font(.caption)}.buttonStyle(.plain).help("Close").accessibilityLabel("Close message")
                }
            }
        }
    }
}
/// One box for each word of a pairing code. Space, hyphen and Tab go to the next box, and a pasted code fills them all.
struct PairingCodeField:View {
    @Binding var words:PairingWords
    let submit:()->Void
    @FocusState private var focus:Int?
    var body:some View{
        HStack(spacing:6){ForEach(0..<PairingWords.count,id:\.self){box in
            TextField("Word \(box+1)",text:Binding(get:{words.words[box]},set:{text in
                guard text != words.words[box] else{return}
                if let next=words.enter(text,at:box){focus=next}
            }),prompt:Text("\(box+1)")).labelsHidden().textFieldStyle(.roundedBorder).font(.system(.body,design:.monospaced)).multilineTextAlignment(.leading).frame(minWidth:96)
                .autocorrectionDisabled().focused($focus,equals:box).accessibilityLabel("Word \(box+1) of \(PairingWords.count)")
                .onSubmit{if words.isComplete{submit()}else{focus=words.words.firstIndex(of:"")}}
        }}
    }
}
/// The pairing code for the camera of a phone, and its words for a computer.
struct PairingQR:View {
    let code:String
    @Environment(\.dismiss) private var dismiss
    @State private var copied=false
    var body:some View{
        VStack(spacing:10){
            // A scanner needs dark modules on a light ground, also in the dark appearance.
            if let image=QRCode.image(code){Image(nsImage:image).interpolation(.none).resizable().frame(width:200,height:200).padding(14).background(.white,in:RoundedRectangle(cornerRadius:10)).accessibilityLabel("QR code of the pairing code")}
            // Not selectable, because a normal copy of the words would enter the history.
            Text(code).font(.system(.callout,design:.monospaced))
            Text("In SendCopy on the phone, open Devices and tap Scan QR code. On a computer, enter the four words. Then accept the device here.").font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(width:240)
            HStack{
                Button(copied ? "Copied":"Copy"){ClipboardAccess.writePrivate(code);copied=true}
                Button("Done"){dismiss()}.keyboardShortcut(.defaultAction)
            }
        }.padding(16)
    }
}
enum QRCode {
    /// One pixel for each module, so the view has to enlarge it without smoothing.
    static func image(_ text:String)->NSImage?{
        let filter=CIFilter.qrCodeGenerator();filter.message=Data(text.utf8);filter.correctionLevel="M"
        guard let output=filter.outputImage,let image=CIContext().createCGImage(output,from:output.extent) else{return nil}
        return NSImage(cgImage:image,size:output.extent.size)
    }
}
/// Type filter of a history list.
struct FilterTabs:View {
    @ObservedObject var list:HistoryBrowser
    var body:some View{
        HStack(spacing:5){ForEach(HistoryBrowser.filters,id:\.self){filter in
            Button{list.filter=filter}label:{Text(filter).font(.caption).padding(.horizontal,9).padding(.vertical,5).background(list.filter==filter ? Color.accentColor.opacity(0.17):Color.clear,in:Capsule())}.buttonStyle(.plain)
        }}
    }
}
