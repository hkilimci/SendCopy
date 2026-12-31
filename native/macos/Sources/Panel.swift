import AppKit
import SwiftUI

struct ClipboardPanel:View {
    @ObservedObject var model:AppModel
    @ObservedObject var list:HistoryBrowser
    let close:()->Void
    let quit:()->Void
    let paste:(ClipEntry,Bool)->Void
    let openMain:(AppSection)->Void
    let togglePreview:()->Void
    static let width:CGFloat=410,previewWidth:CGFloat=520
    static func size(compact:Bool)->NSSize{NSSize(width:width,height:compact ? 440:570)}
    @FocusState private var searching:Bool
    var body:some View{
        HStack(spacing:0){
            VStack(spacing:0){
                if !model.compact{header;Divider()}
                history
                if !model.compact{StatusFooter(model:model)}
            }.frame(width:Self.width)
            if model.previewing{
                Divider()
                Group{if let item=list.selected{ClipPreview(item:item)}else{Text("Nothing selected").foregroundStyle(.secondary)}}.frame(maxWidth:.infinity,maxHeight:.infinity)
            }
        }
        .frame(width:Self.width+(model.previewing ? Self.previewWidth:0),height:Self.size(compact:model.compact).height)
        .background(Color(nsColor:.windowBackgroundColor))
        .onExitCommand(perform:close)
    }
    var header:some View{
        HStack(spacing:10){
            LogoMark(side:26)
            VStack(alignment:.leading,spacing:2){
                Text("SendCopy").font(.headline)
                HStack(spacing:4){Circle().fill(model.connected ? Color.green : Color.secondary).frame(width:7,height:7);Text(model.connected ? "\(model.onlineCount) device\(model.onlineCount==1 ? "":"s") online":"Local clipboard").font(.caption).foregroundStyle(.secondary)}
            }
            Spacer()
            Button{model.togglePause()}label:{Image(systemName:model.paused ? "play.circle":"pause.circle").font(.title3)}.buttonStyle(.plain).help(model.paused ? "Resume recording":"Pause recording")
            Button{openMain(.history)}label:{Image(systemName:"macwindow").font(.title3)}.buttonStyle(.plain).help("Open SendCopy")
            Button{openMain(.settings)}label:{Image(systemName:model.updateReady ? "gearshape.arrow.triangle.2.circlepath":"gearshape").font(.title3)}.buttonStyle(.plain).help(model.updateReady ? "Settings: a new version is available":"Settings")
            Button(action:quit){Image(systemName:"power").font(.title3)}.buttonStyle(.plain).help("Quit SendCopy").accessibilityLabel("Quit SendCopy")
        }.padding(14)
    }
    var history:some View{
        VStack(alignment:.leading,spacing:10){
            HStack{Image(systemName:"magnifyingglass").foregroundStyle(.secondary);TextField("Search clipboard",text:$list.search).textFieldStyle(.plain).focused($searching)}
                .padding(9).background(Color(nsColor:.controlBackgroundColor),in:RoundedRectangle(cornerRadius:8))
                .onAppear{searching=true}.onChange(of:model.presented){_ in searching=true}
            FilterTabs(list:list)
            if !model.compact{MeetingCard(model:model,typingChanged:{model.isTypingNumber=$0});JoinCards(model:model);IncomingCards(model:model)}
            if list.shown.isEmpty{
                VStack(spacing:8){
                    Spacer();Image(systemName:"clipboard").font(.system(size:28)).foregroundStyle(.secondary)
                    Text(list.search.isEmpty ? "No clipboard items":"No matches").font(.subheadline.weight(.medium))
                    if list.search.isEmpty{Text(model.paused ? "Recording is paused.":"Copy text, an image or a file to start.").font(.caption).foregroundStyle(.secondary)}
                    Spacer()
                }.frame(maxWidth:.infinity)
            }else{
                let selected=list.selected?.id
                ScrollViewReader{proxy in
                    ScrollView{
                        LazyVStack(spacing:3){ForEach(list.shown){entry in
                            // Taps instead of a Button, so the pin inside the row stays clickable.
                            ClipLabel(item:entry,shortcut:list.slots[entry.id],pinned:list.isPinned(entry.id),togglePin:{model.togglePin(entry,in:list)})
                                .padding(7).background(selected==entry.id ? Color.accentColor.opacity(0.13):Color.clear,in:RoundedRectangle(cornerRadius:7))
                                .contentShape(Rectangle())
                                .onTapGesture{list.selection=entry.id}
                                .simultaneousGesture(TapGesture(count:2).onEnded{paste(entry,false)})
                                .accessibilityAddTraits(.isButton)
                                .id(entry.id).contextMenu{
                                    if model.canPaste{
                                        Button("Paste"){paste(entry,false)}
                                        if entry.plain != nil{Button("Paste as plain text"){paste(entry,true)}}
                                    }
                                    Button("Copy"){model.copy(entry);close()}
                                    Menu("Send"){SendItems(model:model,item:entry,share:{openMain(.transfers)})}.disabled(!model.connected)
                                    Button(list.isPinned(entry.id) ? "Unpin":"Pin"){model.togglePin(entry,in:list)}
                                    Divider();Button("Delete",role:.destructive){model.delete(entry)}
                                }
                        }}
                    }
                    .onChange(of:list.selection){id in if let id{withAnimation(.easeOut(duration:0.1)){proxy.scrollTo(id,anchor:.center)}}}
                }
            }
            if !model.compact{actions}
        }.padding(model.compact ? [.horizontal,.bottom]:.all,12) // The hidden title bar already leaves room at the top.
    }
    var actions:some View{
        HStack{
            if list.selected != nil{Button(action:togglePreview){Text(model.previewing ? "Hide preview ⇥":"Preview ⇥")}.buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)}
            Spacer()
            if let item=list.selected{
                Menu{SendItems(model:model,item:item,share:{openMain(.transfers)})}label:{Label("Send",systemImage:"paperplane")}.disabled(!model.connected)
                Button{paste(item,false)}label:{Label(model.canPaste ? "Paste":"Copy",systemImage:model.canPaste ? "arrow.turn.down.left":"doc.on.doc")}.buttonStyle(.borderedProminent)
                    .help(model.canPaste ? "↩ paste · ⇧↩ plain text · ⌘↩ copy only":"↩ copy. Allow direct paste in settings.")
            }
        }
    }
}
