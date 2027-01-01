import AppKit
import SwiftUI

enum AppSection:String,CaseIterable,Identifiable {
    case history="History",devices="Devices",transfers="Transfers",settings="Settings"
    var id:Self{self}
    var symbol:String{switch self{case .history:return "clipboard";case .devices:return "laptopcomputer.and.iphone";case .transfers:return "arrow.up.arrow.down";case .settings:return "gearshape"}}
}

struct MainView:View {
    @ObservedObject var model:AppModel
    let recordShortcut:(Bool)->Void
    let resetShortcut:()->Void
    var body:some View{
        NavigationSplitView{
            List(AppSection.allCases,selection:Binding(get:{model.section},set:{if let next=$0{model.section=next}})){section in
                Label(section.rawValue,systemImage:section.symbol).badge(section == .transfers ? model.offers.count:section == .devices ? model.joinRequests.count+(model.meeting?.purpose == .join && model.meeting?.needsUser==true ? 1:0):section == .settings && model.updateReady ? 1:0)
            }.navigationSplitViewColumnWidth(min:150,ideal:170,max:220)
        }detail:{
            VStack(spacing:0){
                switch model.section{
                case .history:HistoryView(model:model,list:model.libraryList)
                case .devices:DevicesView(model:model)
                case .transfers:TransfersView(model:model)
                case .settings:SettingsView(model:model,recordShortcut:recordShortcut,resetShortcut:resetShortcut)
                }
                StatusFooter(model:model)
            }.navigationTitle(model.section.rawValue)
        }.frame(minWidth:720,minHeight:460)
        .alert(model.question == .forgetGroup ? "Forget this group?":"Start again as a new device?",isPresented:Binding(get:{model.question != nil},set:{if !$0{model.question=nil}}),presenting:model.question){question in
            switch question{
            case .startAgain:Button("Start again",role:.destructive){model.connect(reset:true)}
            case .forgetGroup:Button("Forget",role:.destructive){model.forgetGroup()}
            }
            Button("Cancel",role:.cancel){}
        }message:{question in
            switch question{
            case .startAgain:Text("SendCopy cannot open the keys of this Mac. As a new device it has to join its group again. Your history stays.")
            case .forgetGroup:Text("This works without the relay. The other devices show this Mac until one of them removes it.")
            }
        }
    }
}

struct HistoryView:View {
    @ObservedObject var model:AppModel
    @ObservedObject var list:HistoryBrowser
    @State private var confirmClear=false
    var body:some View{
        HStack(spacing:0){
            VStack(spacing:8){
                HStack{Image(systemName:"magnifyingglass").foregroundStyle(.secondary);TextField("Search clipboard",text:$list.search).textFieldStyle(.plain)}
                    .padding(7).background(Color(nsColor:.controlBackgroundColor),in:RoundedRectangle(cornerRadius:7)).padding(.horizontal,10)
                FilterTabs(list:list).frame(maxWidth:.infinity,alignment:.leading).padding(.horizontal,10)
                List(list.shown,selection:$list.selection){item in
                    ClipLabel(item:item,shortcut:list.slots[item.id],pinned:list.isPinned(item.id),togglePin:{model.togglePin(item,in:list)}).contextMenu{actions(item)}
                }.onDeleteCommand{if let item=list.selected{model.delete(item)}}
                HStack{
                    Text("\(list.shown.count) items").foregroundStyle(.secondary);Spacer()
                    Button(model.paused ? "Resume":"Pause"){model.togglePause()}
                    Button("Clear…"){confirmClear=true}.disabled(model.history.entries.isEmpty)
                }.font(.caption).padding(.horizontal,10)
            }.padding(.vertical,10).frame(width:290)
            Divider()
            if let item=list.selected{ClipDetail(model:model,item:item)}
            else{Text(model.history.entries.isEmpty ? "Copy text, an image or a file to start.":"No matches").foregroundStyle(.secondary).frame(maxWidth:.infinity,maxHeight:.infinity)}
        }
        .alert("Clear clipboard history?",isPresented:$confirmClear){
            Button("Clear",role:.destructive){model.clear()};Button("Cancel",role:.cancel){}
        }message:{Text("This removes locally stored history. Pinned items and the current system clipboard stay.")}
    }
    @ViewBuilder func actions(_ item:ClipEntry)->some View{
        Button("Copy"){model.copy(item)}
        if let plain=item.plain,item.kind != "Text"{Button("Copy as plain text"){model.copy(plain)}}
        Menu("Send"){SendItems(model:model,item:item,share:{model.section = .transfers})}
        Button(list.isPinned(item.id) ? "Unpin":"Pin"){model.togglePin(item,in:list)}
        Divider();Button("Delete",role:.destructive){model.delete(item)}
    }
}
struct ClipDetail:View {
    @ObservedObject var model:AppModel
    let item:ClipEntry
    var body:some View{
        VStack(alignment:.leading,spacing:0){
            ClipPreview(item:item)
            Divider()
            HStack{
                VStack(alignment:.leading,spacing:2){
                    Text("\(item.kind) · \(item.origin)");Text(item.created.formatted(date:.abbreviated,time:.shortened))
                }.font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if !item.files.isEmpty{Button("Show in Finder"){NSWorkspace.shared.activateFileViewerSelecting(item.files)}.fixedSize()}
                Button(role:.destructive){model.delete(item)}label:{Image(systemName:"trash")}.help("Delete")
                Menu("Send"){SendItems(model:model,item:item,share:{model.section = .transfers})}.fixedSize().disabled(!model.connected)
                Button("Copy"){model.copy(item)}.buttonStyle(.borderedProminent)
            }.padding(10)
        }
    }
}

struct DevicesView:View {
    @ObservedObject var model:AppModel
    @State private var dropTarget:String?
    /// Known device whose settings are open.
    @State private var editing:String?
    /// Group device that the user wants to remove.
    @State private var removing:Peer?
    @State private var confirmLeave=false
    private func sendButton(_ peer:Peer)->some View{
        Button(model.selectedFiles.isEmpty ? "Send files…" : "Send"){
            if model.selectedFiles.isEmpty{model.chooseFiles(peer)}else{model.sendSelectedFiles(to:peer)}
        }.disabled(!model.canSend || !peer.online || model.sendingSelectedFiles)
    }
    private func sendWithCode(){
        guard let file=model.selectedFiles.first ?? model.pickFiles(multiple:false).first else{return}
        model.clearSelectedFiles();model.share(ClipEntry(files:[file]));model.section = .transfers
    }
    /// A row that takes dropped files.
    private func target<Content:View>(_ peer:Peer,@ViewBuilder content:()->Content)->some View{
        HStack{content()}
            .padding(4).background(dropTarget==peer.id ? Color.accentColor.opacity(0.18):Color.clear,in:RoundedRectangle(cornerRadius:6))
            .dropDestination(for:URL.self){urls,_ in
                let files=urls.filter(\.isFileURL);guard model.canSend,peer.online,!files.isEmpty else{return false}
                model.send(files,to:peer);return true
            }isTargeted:{over in if over{dropTarget=peer.id}else if dropTarget==peer.id{dropTarget=nil}}
    }
    var body:some View{
        VStack(spacing:0){
            if !model.selectedFiles.isEmpty{
                HStack{
                    VStack(alignment:.leading){
                        Text("Choose a device to send to").font(.headline)
                        Text(model.selectedFiles.map(\.lastPathComponent).joined(separator:", "))
                            .lineLimit(2).help(model.selectedFiles.map(\.lastPathComponent).joined(separator:"\n"))
                    }
                    Spacer()
                    Button("Cancel"){model.clearSelectedFiles()}.disabled(model.sendingSelectedFiles)
                }.padding()
                Divider()
            }
            devices
        }
    }
    @ViewBuilder private var devices:some View{
        if !model.connected{
            VStack(spacing:10){
                Text("Connect to a relay to pair and send to other devices.").foregroundStyle(.secondary)
                if !model.server.isEmpty{Button(model.connecting ? "Connecting…":"Connect"){model.connect()}.buttonStyle(.borderedProminent).disabled(model.busy)}
                Button("Open connection settings"){model.section = .settings}
                // Also without the relay, for example after a conflict.
                if model.canForgetGroup{Button("Forget the group on this Mac…"){model.question = .forgetGroup}.buttonStyle(.link)}
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
        }else{
            Form{
                if model.meeting?.purpose == .join || !model.joinRequests.isEmpty || !model.joined.isEmpty{Section{MeetingCard(model:model,purpose:.join);JoinCards(model:model)}}
                if let group=model.group{
                    Section{
                        if let problem=group.problem{Label(problem,systemImage:"exclamationmark.triangle").foregroundStyle(.orange)}
                        else if group.isChecking{Text("Checking the group…").foregroundStyle(.secondary)}
                        else if group.members.isEmpty{Text("No other devices yet. Add one with the button below.").foregroundStyle(.secondary)}
                        ForEach(group.members){peer in
                            target(peer){
                                Circle().fill(peer.online ? Color.green:Color.secondary).frame(width:8,height:8)
                                VStack(alignment:.leading){Text(peer.name);Text(peer.online ? peer.platform:"\(peer.platform) · offline").font(.caption).foregroundStyle(.secondary)}
                                Spacer()
                                sendButton(peer)
                                Button{removing=peer}label:{Image(systemName:"minus.circle")}.buttonStyle(.borderless).disabled(model.busy).help("Remove device")
                            }
                        }
                    }header:{Text("Devices")}footer:{Text("Drop files on a device to send them. Everything is encrypted from device to device.").font(.caption).foregroundStyle(.secondary)}
                    Section("Group"){
                        LabeledContent{
                            Button("Add a device…"){model.showsGroupCode=true}.disabled(group.code==nil || !group.isUsable || model.hasShare).help(model.hasShare ? "First end the one-time code under Transfers":"")
                                .popover(isPresented:$model.showsGroupCode,arrowEdge:.bottom){GroupCodeView(model:model)}
                        }label:{Text("New device");Text("It scans a QR code or enters four words.")}
                        LabeledContent("This Mac"){Button("Leave group…",role:.destructive){confirmLeave=true}.disabled(model.busy)}
                            .alert("Leave this group?",isPresented:$confirmLeave){
                                Button("Leave",role:.destructive){model.leave()}
                                Button("Cancel",role:.cancel){}
                            }message:{Text(group.members.isEmpty ? "No other device is in this group, so it ends.":"To come back, this Mac has to be added again on a device of the group.")}
                    }
                    CodeSection(model:model)
                }else if model.meeting?.purpose != .join{
                    Section{
                        LabeledContent("New group"){Button("Create group"){model.createGroup()}}
                        VStack(alignment:.leading,spacing:8){
                            VStack(alignment:.leading,spacing:2){Text("Join group");Text("The four words of the group, from one of its devices").font(.caption).foregroundStyle(.secondary)}
                            HStack{PairingCodeField(words:$model.pairingWords,submit:{model.join()});Button("Join"){model.join()}.disabled(!model.pairingWords.isComplete)}
                        }
                    }header:{Text("Your group")}footer:{Text("Devices in one group send to each other without asking. Everything is encrypted from device to device.").font(.caption).foregroundStyle(.secondary)}.disabled(model.busy)
                }
                Section{
                    ContactRows(model:model)
                    if model.known.isEmpty,model.suggestions.isEmpty{Text("Devices that you exchange a one-time code with can be saved here.").foregroundStyle(.secondary)}
                    ForEach(model.known){device in
                        target(device.peer){
                            Circle().fill(device.peer.online ? Color.green:Color.secondary).frame(width:8,height:8)
                            VStack(alignment:.leading){
                                HStack(spacing:6){Text(device.name);if !device.tag.isEmpty{Text(device.tag).font(.caption2).padding(.horizontal,6).padding(.vertical,2).background(Color.accentColor.opacity(0.15),in:Capsule())}}
                                Text(device.state).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if device.peer.online{sendButton(device.peer)}
                            else{Button("Send with code…"){sendWithCode()}.disabled(!model.canShare || model.selectedFiles.count>1).help("Creates a one-time code for one file")}
                            Button{editing=editing==device.id ? nil:device.id}label:{Image(systemName:"slider.horizontal.3")}.buttonStyle(.borderless).help("Settings of this device").accessibilityLabel("Settings of \(device.name)")
                        }
                        // These are several rows. With an ID of their own, which `.id` gives to each of them, the list mixes them up with the row above.
                        if editing==device.id{KnownDeviceSettings(model:model,device:device){editing=nil}}
                    }
                }header:{Text("Known devices")}footer:{Text("Devices outside your group. Each device decides for itself how it receives, so both have to save each other to send both ways.").font(.caption).foregroundStyle(.secondary)}
            }.formStyle(.grouped)
            .alert("Remove \(removing?.name ?? "")?",isPresented:Binding(get:{removing != nil},set:{if !$0{removing=nil}}),presenting:removing){peer in
                Button("Remove",role:.destructive){model.removePeer(peer)}
                Button("Cancel",role:.cancel){}
            }message:{_ in Text("It leaves the group and its open transfers end. To come back, it has to be added again.")}
        }
    }
}

/// Rule and tag of one known device.
struct KnownDeviceSettings:View {
    @ObservedObject var model:AppModel
    let device:KnownDevice
    let close:()->Void
    @State private var tag:String
    @State private var confirmDelete=false
    init(model:AppModel,device:KnownDevice,close:@escaping()->Void){self.model=model;self.device=device;self.close=close;_tag=State(initialValue:device.tag)}
    var body:some View{
        Group{
            Picker("When it sends to this Mac",selection:Binding(get:{device.rule},set:{model.set($0,for:device)})){ForEach(DeviceRule.allCases,id:\.self){Text($0.label).tag($0)}}
            HStack{
                TextField("Tag",text:$tag,prompt:Text("family, work…")).onSubmit{model.set(tag:tag,for:device)}
                Menu("Choose"){
                    ForEach(model.tags,id:\.self){choice in Button(choice){tag=choice;model.set(tag:choice,for:device)}}
                    if !device.tag.isEmpty{Divider();Button("No tag"){tag="";model.set(tag:"",for:device)}}
                }.fixedSize()
                if tag.trimmingCharacters(in:.whitespacesAndNewlines) != device.tag{Button("Save"){model.set(tag:tag,for:device)}}
            }
            HStack{
                // The question belongs to its button, because the group would ask once for each row.
                Button("Delete…",role:.destructive){confirmDelete=true}
                    .alert("Delete \(device.name)?",isPresented:$confirmDelete){
                        Button("Delete",role:.destructive){model.forget(device)}
                        Button("Cancel",role:.cancel){}
                    }message:{Text("It can then send to this Mac only with a new one-time code.")}
                Spacer()
                Button("Done",action:close)
            }
        }
        .disabled(model.busy)
    }
}

/// Phones that send the codes of their messages to this Mac.
struct CodeSection:View {
    @ObservedObject var model:AppModel
    var body:some View{
        let phones=model.peers.filter(\.isPhone)
        if !phones.isEmpty{
            Section{
                ForEach(phones){phone in Toggle(isOn:Binding(get:{phone.sendsCodes},set:{model.set(codes:$0,from:phone)})){Text("Codes from \(phone.name)")}.disabled(model.busy)}
                if phones.contains(where:{$0.platform=="android" && $0.sendsCodes}){
                    LabeledContent{Button("Open Bluetooth settings…"){if let url=URL(string:"x-apple.systempreferences:com.apple.BluetoothSettings"){NSWorkspace.shared.open(url)}}}
                        label:{Text("Phone with Android 15 or later");Text("It has to be paired with this Mac once. It finds the Mac only while these settings are open.")}
                }
                if phones.contains(where:{$0.platform=="ios" && $0.sendsCodes}){
                    Text("On your iPhone or iPad, open Send Verification Codes in SendCopy Settings and set up Shortcuts.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }header:{Text("Verification codes")}footer:{Text("A code from the messages of the phone goes to the clipboard of this Mac for \(Int(ReceivedCode.lifetime)) seconds, and not into the history. Turn it on there too: Settings, Send verification codes.").font(.caption).foregroundStyle(.secondary)}
        }
    }
}

struct UsageSection:View {
    let usage:RelayUsage
    var body:some View{
        Section{
            VStack(alignment:.leading,spacing:4){
                LabeledContent("Your group",value:usage.group)
                ProgressView(value:usage.share).progressViewStyle(.linear).tint(usage.share<0.8 ? nil:.orange).accessibilityHidden(true)
            }
        }header:{Text("Relay traffic this month")}footer:{Text("Resets on \(usage.reset). Text, and files between devices on the same network, do not count. When it is used up, files are only sent on the same network.").font(.caption).foregroundStyle(.secondary)}
    }
}

struct TransfersView:View {
    @ObservedObject var model:AppModel
    /// Those that were stopped when the user was asked.
    @State private var discarding:[TransferJob]=[]
    private func detail(_ job:TransferJob)->String{
        let peer=(job.direction == .send ? "To ":"From ")+job.peer
        if let problem=job.problem{return "\(peer) · \(problem)"}
        if job.server != model.activeServer{return "\(peer) · Waiting for \(job.server==AppModel.sendCopyRelay ? "SendCopy":job.server)"}
        guard model.running.contains(job.id) else{return "\(peer) · Waiting"}
        if let waiting=model.progress[job.id]?.waitingFor{return "\(peer) · \(waiting)"}
        guard let done=model.progress[job.id]?.share,done>0 else{return job.direction == .send ? "\(peer) · Waiting for approval":"\(peer) · Starting"}
        return "\(peer) · \(Int(done*100))%"
    }
    var body:some View{
        Form{
            if !model.offers.isEmpty || !model.waitingTexts.isEmpty{Section("Incoming"){IncomingCards(model:model)}}
            Section{
                if model.meeting?.purpose == .transfer{MeetingCard(model:model,purpose:.transfer)}
                else if let share=model.oneTime{
                    VStack(spacing:6){
                        QRImage(text:share.qr,label:"QR code for one transfer")
                        Text(Meeting.spaced(share.code)).font(.system(size:34,weight:.semibold,design:.monospaced)).textSelection(.enabled).accessibilityLabel(share.code.map(String.init).joined(separator:" "))
                        Text(share.title).lineLimit(1).font(.caption).foregroundStyle(.secondary)
                        Text("Scan this with SendCopy on the other device, or enter the code there and type its number here.").font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                        TimelineView(.periodic(from:.now,by:1)){context in Text("Expires in \(max(0,Int(share.expires.timeIntervalSince(context.date).rounded(.up)))) s").font(.caption).monospacedDigit()}
                        Button("Cancel"){model.cancelShare()}
                    }.frame(maxWidth:.infinity).padding(.vertical,6)
                }else{
                    LabeledContent("Send"){
                        HStack{
                            Button("Latest clipboard item"){if let item=model.history.entries.first{model.share(item)}}.disabled(!model.canShare || model.history.entries.isEmpty)
                            Button("File…"){if let file=model.pickFiles(multiple:false).first{model.share(ClipEntry(files:[file]))}}.disabled(!model.canShare)
                        }
                    }
                }
                HStack{
                    TextField("Receive",text:$model.codeInput,prompt:Text("six-digit code")).onSubmit{model.claimCode()}
                    Button("Receive"){model.claimCode()}.disabled(!model.connected || model.busy || model.meeting != nil || model.startsOneTime || Meeting.digits(model.codeInput).count<Meeting.numberLength)
                }
                ContactRows(model:model)
            }header:{Text("One-time code")}footer:{Text("For a device outside your group, on the same relay.").font(.caption).foregroundStyle(.secondary)}
            Section{
                if model.transfers.isEmpty{Text(model.recentTransfers.isEmpty ? "No transfers.":"No open transfers.").foregroundStyle(.secondary)}
                ForEach(model.transfers){job in
                    HStack{
                        Image(systemName:job.direction == .send ? "arrow.up.circle":"arrow.down.circle").foregroundStyle(job.problem==nil ? Color.secondary:Color.orange)
                        VStack(alignment:.leading,spacing:2){
                            Text(job.title).lineLimit(1).truncationMode(.middle)
                            Text(detail(job)).font(.caption).foregroundStyle(.secondary).lineLimit(4)
                            if let done=model.progress[job.id],done.waitingFor==nil{ProgressView(value:done.share).progressViewStyle(.linear)}
                        }
                        Spacer();TransferButtons(model:model,job:job)
                    }
                }
            }header:{
                HStack{
                    Text("Transfers");Spacer()
                    let stopped=model.transfers.filter{$0.problem != nil}
                    if stopped.count>1{
                        Button("Retry all"){model.retry()}.disabled(!model.connected)
                        Button("Discard all"){discarding=stopped}
                            .alert("Discard \(discarding.count) stopped transfers?",isPresented:Binding(get:{!discarding.isEmpty},set:{if !$0{discarding=[]}}),presenting:discarding){jobs in
                                Button("Discard",role:.destructive){model.discard(jobs)}
                                Button("Cancel",role:.cancel){}
                            }message:{_ in Text("They also end on the other devices. Parts that already arrived are deleted.")}
                    }
                }.controlSize(.small)
            }
            Section("Received files"){
                LabeledContent("Save to"){
                    HStack{Text((model.receiveFolder.path as NSString).abbreviatingWithTildeInPath).lineLimit(1).truncationMode(.middle)
                        Button("Change…"){model.chooseReceiveFolder()};Button("Open"){NSWorkspace.shared.open(model.receiveFolder)}}
                }
            }
            if !model.recentTransfers.isEmpty{
                Section{ForEach(model.recentTransfers){PastTransferRow(transfer:$0)}}header:{
                    HStack{Text("Recent transfers");Spacer();Button("Clear"){model.clearRecentTransfers()}.controlSize(.small)}
                }
            }
        }.formStyle(.grouped)
    }
}

struct PastTransferRow:View {
    let transfer:PastTransfer
    private var isSent:Bool{transfer.direction == .send}
    private var result:String{switch transfer.result{case .done:return isSent ? "Sent":"Received";case .cancelled:return "Cancelled";case .failed:return "Failed"}}
    private var time:String{transfer.ended.formatted(date:Calendar.current.isDateInToday(transfer.ended) ? .omitted:.abbreviated,time:.shortened)}
    var body:some View{
        HStack{
            Image(systemName:isSent ? "arrow.up.circle":"arrow.down.circle").foregroundStyle(.secondary).accessibilityHidden(true)
            VStack(alignment:.leading,spacing:2){
                Text(transfer.title).lineLimit(1).truncationMode(.middle)
                Text("\(isSent ? "To":"From") \(transfer.peer) · \(time)").font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let note=transfer.note{Text(note).font(.caption).foregroundStyle(.secondary).lineLimit(3)}
            }
            Spacer()
            if transfer.result == .failed{Label(result,systemImage:"exclamationmark.triangle").foregroundStyle(.orange)}else{Text(result).foregroundStyle(.secondary)}
        }.accessibilityElement(children:.combine)
    }
}

struct SettingsView:View {
    @ObservedObject var model:AppModel
    let recordShortcut:(Bool)->Void
    let resetShortcut:()->Void
    @State private var name=""
    var body:some View{
        Form{
            Section{
                HStack{
                    TextField("Device name",text:$name,prompt:Text(AppModel.computerName)).onSubmit{model.rename(name)}
                    if name.trimmingCharacters(in:.whitespacesAndNewlines) != model.deviceName{Button("Save"){model.rename(name)}.disabled(model.busy)}
                }.onAppear{name=model.deviceName}.onChange(of:model.deviceName){name=$0}
                Picker("Appearance",selection:$model.appearance){ForEach(Appearance.allCases,id:\.self){Text($0.label).tag($0)}}.pickerStyle(.segmented)
                Picker("Menu bar icon",selection:$model.plainIcon){Text("Color").tag(false);Text("Monochrome").tag(true)}.pickerStyle(.segmented)
                Toggle(isOn:Binding(get:{model.loginItem != .off},set:{model.openAtLogin($0)})){Text("Open at login");Text("SendCopy starts in the menu bar, without a window.")}
                if model.loginItem == .blocked{LabeledContent{Button("Open Login Items…",action:LoginItem.openSettings)}label:{Text("Off in System Settings. Allow SendCopy there.").font(.caption).foregroundStyle(.red)}}
            }header:{Text("This Mac")}footer:{Text("Other devices see this name.").font(.caption).foregroundStyle(.secondary)}
            Section("Connection"){
                Picker("Relay",selection:$model.ownRelay){Text("SendCopy").tag(false);Text("Own server").tag(true)}.disabled(model.connected||model.busy)
                if model.ownRelay{TextField("Address",text:$model.ownServer,prompt:Text("https://your-relay.example")).disabled(model.connected||model.busy)}
                LabeledContent(model.connected ? "Connected":"Offline"){Button(model.connected ? "Disconnect":model.connecting ? "Cancel":"Connect"){model.connected || model.connecting ? model.disconnect():model.connect()}.disabled(model.busy && !model.connecting)}
            }
            if model.connected,let usage=model.usage{UsageSection(usage:usage)}
            Section{
                LabeledContent("Shortcut"){
                    HStack{
                        Button{recordShortcut(!model.recordingShortcut)}label:{Text(model.recordingShortcut ? "Press keys…":model.shortcut.label).frame(minWidth:90)}
                        Button("Reset",action:resetShortcut).disabled(model.recordingShortcut || model.shortcut==Shortcut.standard)
                    }
                }
                if model.recordingShortcut{Text("Use ⌃, or ⌘ with ⇧ or ⌥. Press Esc to cancel.").font(.caption).foregroundStyle(.secondary)}
                else if !model.shortcutActive{Text("This shortcut is unavailable. Choose another one.").font(.caption).foregroundStyle(.red)}
                Toggle(isOn:$model.compactPanel){
                    Text("Compact panel")
                    Text("Opened with the shortcut, the panel shows only search, filters and items. The menu bar icon opens the full panel.")
                }
            }header:{Text("Quick paste panel")}footer:{Text("In the panel: ↑↓ select · ⇥ preview · ↩ paste · ⇧↩ plain text · ⌘↩ copy only · ⌘1–9 paste item").font(.caption).foregroundStyle(.secondary)}
            Section{
                Picker("Keep items for",selection:$model.keepDays){ForEach(AppModel.keepChoices,id:\.self){days in Text(days==0 ? "No time limit":days==1 ? "1 day":"\(days) days").tag(days)}}
            }header:{Text("History")}footer:{Text("Older items are deleted right away. Pinned items stay. At most \(ClipHistory.maxEntries) items or \(ClipHistory.maxBytes/1_048_576) MB are kept.").font(.caption).foregroundStyle(.secondary)}
            Section{
                Toggle(isOn:$model.shareCopies){Text("Send copied text to my group");Text("Each text that you copy goes to the devices of your group that are online. Images and files are not sent.")}
                Toggle(isOn:$model.copyReceived){Text("Copy received items");Text("Clipboard content from other devices is ready to paste at once.")}
            }header:{Text("Clipboard sync")}
            Section("Direct paste"){
                #if SENDCOPY_STORE
                Text("Return copies the item. Press ⌘V in your destination app to paste it.")
                #else
                if model.canPaste{Text("On. Return pastes into the app you were using.")}
                else{
                    Text("Off. Return only copies. macOS requires Accessibility permission to paste into other apps; SendCopy uses it only to press ⌘V.")
                    Button("Allow direct paste…"){Task{await DirectPaste.openSettings()}}
                }
                #endif
            }
            #if !SENDCOPY_STORE
            AgentSection(model:model)
            UpdateSection(updates:model.updates)
            #endif
            Section("Privacy"){
                Text("History stays on this Mac, encrypted with a Keychain-backed key. Copied text is sent on its own only when you turn that on above. Sensitive clipboard marks are respected, but not all apps mark secrets.").font(.caption).foregroundStyle(.secondary)
            }
        }.formStyle(.grouped).onAppear{model.refreshUsage()}.onChange(of:model.connected){_ in model.refreshUsage()}.onDisappear{recordShortcut(false)}
    }
}
