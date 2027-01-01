import AppKit
import Combine
import Foundation

enum Appearance:String,CaseIterable{
    case system,light,dark
    var label:String{rawValue.capitalized}
    @MainActor func apply(){NSApp.appearance=self == .system ? nil:NSAppearance(named:self == .dark ? .darkAqua:.aqua)}
}

/// Where the model keeps its data. The tests bring their own.
struct Storage{
    var open:()throws->(vault:Vault,seed:Data)={(try .open(),try Secrets.seed())}
    var board=NSPasteboard.general
}

@MainActor
final class AppModel:ObservableObject {
    @Published private(set) var history=ClipHistory()
    let panelList=HistoryBrowser(),libraryList=HistoryBrowser()
    @Published var section=AppSection.history
    /// The relay that SendCopy runs. Everybody can also use their own.
    static let sendCopyRelay="https://relay.sendcopy.cc"
    @Published var ownRelay:Bool{didSet{UserDefaults.standard.set(ownRelay,forKey:"sendcopy.ownRelay")}}
    /// Address of the user's own relay.
    @Published var ownServer:String{didSet{UserDefaults.standard.set(ownServer,forKey:"sendcopy.server")}}
    var server:String{ownRelay ? ownServer:Self.sendCopyRelay}
    /// The name that other devices see.
    @Published private(set) var deviceName:String
    @Published var appearance=Appearance(rawValue:UserDefaults.standard.string(forKey:"sendcopy.appearance") ?? "") ?? .system{didSet{UserDefaults.standard.set(appearance.rawValue,forKey:"sendcopy.appearance");appearance.apply()}}
    /// Setting: the menu bar icon has one color, like the icons of macOS.
    @Published var plainIcon=UserDefaults.standard.bool(forKey:"sendcopy.plainIcon"){didSet{UserDefaults.standard.set(plainIcon,forKey:"sendcopy.plainIcon")}}
    /// Setting: text that the user copies goes to the group on its own.
    @Published var shareCopies=UserDefaults.standard.bool(forKey:"sendcopy.shareCopies"){didSet{UserDefaults.standard.set(shareCopies,forKey:"sendcopy.shareCopies")}}
    /// Setting: received clipboard content is copied at once.
    @Published var copyReceived=UserDefaults.standard.object(forKey:"sendcopy.copyReceived") as? Bool ?? true{didSet{UserDefaults.standard.set(copyReceived,forKey:"sendcopy.copyReceived")}}
    private var groupText=GroupText()
    #if !SENDCOPY_STORE
    /// AI agents on this Mac may send with this app.
    @Published var agentsAllowed=UserDefaults.standard.bool(forKey:"sendcopy.agents"){didSet{UserDefaults.standard.set(agentsAllowed,forKey:"sendcopy.agents");serveAgents()}}
    /// They can send files only from these folders.
    @Published private(set) var agentFolders=UserDefaults.standard.stringArray(forKey:"sendcopy.agentFolders") ?? []{didSet{UserDefaults.standard.set(agentFolders,forKey:"sendcopy.agentFolders")}}
    private var agents:AgentServer?
    #endif
    @Published var pairingWords=PairingWords()
    /// Nil without a group.
    @Published private(set) var group:DeviceGroup?
    /// What the user has to do to connect this Mac with another device.
    @Published private(set) var meeting:Meeting?
    private var nextMeetingCheck=Date.distantPast
    @Published var showsGroupCode=false{didSet{if oldValue != showsGroupCode{showsGroupCode ? renewGroupCode():forgetGroupCode()}}}
    @Published private(set) var groupCode:GroupCode?
    /// Devices that ask to join this group.
    @Published private(set) var joinRequests:[JoinRequest]=[]
    @Published private var newcomers:[Newcomer]=[]
    /// Devices that joined just now and that the user has not looked at. The event for one can come before the list has it.
    var joined:[Newcomer]{newcomers.filter{device in peers.contains{$0.id==device.id}}}
    @Published var question:Question?
    /// The number of a meeting is typed in the panel right now, so the keys belong to its field.
    var isTypingNumber=false
    @Published private(set) var known:[KnownDevice]=[]
    @Published private(set) var contacts:[Contact]=[]
    @Published private var dismissed=Set(UserDefaults.standard.stringArray(forKey:"sendcopy.dismissedContacts") ?? [])
    @Published private(set) var selectedFiles:[URL]=[]
    @Published private(set) var sendingSelectedFiles=false
    @Published private(set) var connected=false
    @Published private(set) var busy=false
    /// An attempt to connect runs. The user can end it.
    @Published private(set) var connecting=false
    @Published private(set) var paused=false
    /// A newer version is available. The settings show it.
    @Published private(set) var updateReady=false
    #if !SENDCOPY_STORE
    let updates=Updates()
    #endif
    /// Something that the user should know, above all a problem. It disappears by itself.
    @Published private(set) var notice:String?
    private var noticeEnd=Date.distantFuture
    /// Offers waiting for an answer, exactly as the relay lists them.
    @Published private(set) var offers:[Incoming]=[]
    @Published private(set) var waitingTexts:[WaitingText]=[]
    @Published private(set) var transfers:[TransferJob]=[]
    /// Transfers that are over, the newest first.
    @Published private(set) var recentTransfers:[PastTransfer]=[]
    @Published private(set) var running:Set<String>=[]
    @Published private(set) var progress:[String:RunProgress]=[:]
    /// Nil on a relay without limits.
    @Published private(set) var usage:RelayUsage?
    @Published private(set) var oneTime:OneTimeShare?
    @Published var codeInput=""
    @Published private(set) var receiveFolder:URL
    @Published private(set) var canPaste=false
    /// Whether macOS starts SendCopy at login.
    @Published private(set) var loginItem=LoginItem.state
    /// Preview pane of the quick paste panel.
    @Published var previewing=false
    /// Setting: the shortcut opens the panel with only search, filters and items.
    @Published var compactPanel=UserDefaults.standard.bool(forKey:"sendcopy.compactPanel"){didSet{UserDefaults.standard.set(compactPanel,forKey:"sendcopy.compactPanel")}}
    /// Whether the panel is open in that form now.
    @Published private(set) var compact=false
    /// Days that unpinned history is kept; 0 keeps it until the size limit.
    @Published var keepDays:Int{didSet{UserDefaults.standard.set(keepDays,forKey:"sendcopy.keepDays");expire()}}
    static let keepChoices=[1,7,30,90,0]
    private var nextExpiry=Date.distantPast
    @Published var shortcut=Shortcut.load()
    @Published var shortcutActive=false
    @Published var recordingShortcut=false
    /// Changes each time the panel opens, so the view can focus the search field.
    @Published private(set) var presented=0
    let core=CoreDriver()
    var vault:Vault?
    private var seed:Data?
    /// Shows a verification code of a phone on the screen, also while no window is open.
    var showCode:((ReceivedCode)->Void)?
    /// The change of the clipboard that holds a verification code, and when it ends.
    private var codeOnBoard:(change:Int,end:Date)?
    private var store:HistoryStore?
    private var consent=ReceiveConsent()
    private let captureQueue=DispatchQueue(label:"sendcopy.capture",qos:.userInitiated)
    private let historyQueue=DispatchQueue(label:"sendcopy.history",qos:.utility)
    private let pictureQueue=DispatchQueue(label:"sendcopy.pictures",qos:.utility)
    private var readingPicture=false
    /// Pictures that macOS could not read. SendCopy tries again after its next start.
    private var unreadPictures:Set<UUID>=[]
    private let board:NSPasteboard
    private var count=0
    private var timers:[Timer]=[]
    /// Rust has a connection for this session. It restores that connection on its own.
    private var attached=false
    private var listener=UUID()
    private var refreshing=false,refreshAgain=false
    private var readingDevices=false,readDevicesAgain=false
    private var resumeAt=Date.distantPast
    /// The user wants a connection.
    private var reconnect=false
    private var nextReconnect=Date.distantPast
    var activeServer=""
    /// The name that the relay got from this connection.
    private var announcedName=""
    init(_ storage:Storage=Storage()){
        board=storage.board
        keepDays=UserDefaults.standard.object(forKey:"sendcopy.keepDays") as? Int ?? 30
        deviceName=UserDefaults.standard.string(forKey:"sendcopy.deviceName") ?? Self.computerName
        ownServer=UserDefaults.standard.string(forKey:"sendcopy.server") ?? ""
        ownRelay=UserDefaults.standard.bool(forKey:"sendcopy.ownRelay")
        count=board.changeCount;paused=UserDefaults.standard.bool(forKey:"sendcopy.paused")
        let downloads=FileManager.default.urls(for:.downloadsDirectory,in:.userDomainMask).first ?? FileManager.default.homeDirectoryForCurrentUser
        receiveFolder=UserDefaults.standard.string(forKey:"sendcopy.receiveFolder").map{URL(fileURLWithPath:$0,isDirectory:true)} ?? downloads
        #if DEBUG
        if ProcessInfo.processInfo.environment["SENDCOPY_SCREENSHOT_DIR"] != nil {
            // The installed app can hold the shortcut, so the captures do not register it.
            connected=true;shortcutActive=true
            recentTransfers=[PastTransfer(screenshotID:"1",direction:.receive,title:"Project brief.pdf",peer:"iPad Pro",minutesAgo:2),PastTransfer(screenshotID:"2",direction:.send,title:"Design assets.zip",peer:"iPhone",minutesAgo:8),PastTransfer(screenshotID:"3",direction:.receive,title:"Meeting notes.txt",peer:"iPad Pro",minutesAgo:15)]
            group=DeviceGroup(["pairingCode":"river-stone-cloud-lamp","members":[["deviceId":"ipad","deviceName":"iPad Pro","platform":"iPad","isConnected":true],["deviceId":"iphone","deviceName":"iPhone","platform":"iPhone","isConnected":true]]])
            for (origin, text) in [("iPad", "Meeting notes\nMonday 10:00 AM"), ("iPhone", "See you this evening!"), ("MacBook Pro", "Design files are ready."), ("iPad", "https://example.com/project-plan")] {
                history.insert(ClipEntry(parts:[ClipPart(format:"text",data:Data(text.utf8))],origin:origin))
            }
            if let first=history.entries.first { history.pin(first.id) }
            panelList.update(history);libraryList.update(history)
            return
        }
        #endif
        do{
            let (vault,seed)=try storage.open(),store=HistoryStore(vault:vault)
            history=try store.load();self.seed=seed
            // Nothing depends on this list, so a damaged one only starts again.
            recentTransfers=(try? vault.load([PastTransfer].self,name:"recent-transfers")) ?? []
            transfers=(try vault.load([TransferJob].self,name:"open-transfers") ?? []).map{$0.problem==nil ? $0.held("Interrupted when SendCopy quit."):$0}
            self.store=store;self.vault=vault
            removeUnusedStaging()
            if !store.unreadable.isEmpty{notice="\(store.unreadable.count) history items could not be read. They stay on disk until you clear the history."}
        }
        catch{notice="Secure storage unavailable: \(error.localizedDescription). Existing data preserved."}
        panelList.update(history);libraryList.update(history)
    }
    func start(){
        readPictures()
        timers.append(Timer.scheduledTimer(withTimeInterval:0.25,repeats:true){[weak self] _ in Task{@MainActor in self?.capture()}})
        timers.append(Timer.scheduledTimer(withTimeInterval:0.5,repeats:true){[weak self] _ in Task{@MainActor in self?.tick()}})
        reconnect=UserDefaults.standard.bool(forKey:"sendcopy.autoConnect") && !server.isEmpty
        if reconnect{connect()}
        #if !SENDCOPY_STORE
        updates.start{[weak self] in self?.updateReady=$0}
        serveAgents()
        #endif
    }
    /// Transfers continue after the next launch, so quitting does not cancel them.
    func stop(){
        timers.forEach{$0.invalidate()};endCode(at:.distantFuture)
        #if !SENDCOPY_STORE
        agents?.stop()
        #endif
        // Also repeats a write that failed before.
        let store=store,snapshot=history;historyQueue.sync{try? store?.save(snapshot)}
    }
    var peers:[Peer]{group?.members ?? []}
    var onlineCount:Int{peers.filter(\.online).count}
    var canSend:Bool{connected && vault != nil}
    func present(compact:Bool){self.compact=compact;previewing=false;panelList.reset();refreshPermission();presented+=1}
    /// Reads again what the user can change in System Settings.
    func refreshPermission(){canPaste=DirectPaste.allowed;loginItem=LoginItem.state}
    func openAtLogin(_ on:Bool){
        var failure:String?
        do{try LoginItem.set(on)}catch{failure=error.localizedDescription}
        loginItem=LoginItem.state
        // When the user switched it off in System Settings, the settings page explains what to do.
        if let failure,loginItem != .blocked{tell("Could not change the start at login: \(failure)")}
    }
    func tell(_ text:String){notice=text;noticeEnd=Date().addingTimeInterval(8)}
    func dismissNotice(){notice=nil}
    private func persist(){
        panelList.update(history);libraryList.update(history);readPictures()
        guard let store else{return};let snapshot=history
        historyQueue.async{[weak self] in do{try store.save(snapshot)}catch{Task{@MainActor in self?.tell("History save failed: \(error.localizedDescription)")}}}
    }
    /// Makes the text in pictures searchable, one picture after the other.
    private func readPictures(){
        guard !readingPicture,let entry=history.entries.first(where:{$0.needsReading && !unreadPictures.contains($0.id)}),let png=entry.parts.first(where:{$0.format=="png"})?.data else{return}
        readingPicture=true
        pictureQueue.async{[weak self] in
            let text=PictureText.read(png)
            DispatchQueue.main.async{MainActor.assumeIsolated{
                guard let self else{return};self.readingPicture=false
                if let text{self.history.setPictureText(text,of:entry.id);self.persist()}else{self.unreadPictures.insert(entry.id);self.readPictures()}
            }}
        }
    }
    func insert(_ entry:ClipEntry){history.insert(entry);persist()}
    /// Returns once the item is on disk. Received content is only confirmed or deleted after that.
    private func keep(_ entry:ClipEntry)async throws{
        guard let store else{throw LocalError.message("History storage unavailable.")}
        history.insert(entry);panelList.update(history);libraryList.update(history);readPictures()
        let snapshot=history
        try await withCheckedThrowingContinuation{(done:CheckedContinuation<Void,Error>) in
            historyQueue.async{do{try store.save(snapshot);done.resume()}catch{done.resume(throwing:error)}}
        }
    }
    private func capture(){
        let current=board.changeCount;guard current != count else{return};count=current
        guard !paused,let snapshot=ClipboardAccess.read(board),board.changeCount==current else{return}
        guard !snapshot.hasTooManyFiles else{tell("The history keeps up to \(ClipboardAccess.maxFiles) files at a time. These files are only on the clipboard.");return}
        // Image conversion can take long; a serial queue keeps the copy order.
        captureQueue.async{[weak self] in
            guard let entry=ClipboardAccess.entry(snapshot) else{return}
            DispatchQueue.main.async{MainActor.assumeIsolated{self?.insert(entry);self?.shareWithGroup(entry,isRemote:snapshot.isRemote)}}
        }
    }
    private func shareWithGroup(_ entry:ClipEntry,isRemote:Bool){
        guard shareCopies,connected,peers.contains(where:\.online),let text=groupText.next(entry,isRemote:isRemote) else{return}
        Task{@MainActor in
            do{
                let answers=(try await core.call(["op":"send_text_to_group","text":text],on:.own) as? [[String:Any]] ?? []).compactMap(SentText.init)
                // A device that is offline is no problem: it is not at hand.
                let problems=answers.filter{$0.state != .offline}.compactMap{$0.problem(name(of:$0.device))}
                if !problems.isEmpty{tell(problems.joined(separator:" "))}
            }catch{groupText.failed(text);tell("The copied text did not reach your group: \(error.localizedDescription)")}
        }
    }
    private func name(of device:String)->String{(peers+known.map(\.peer)).first{$0.id==device}?.name ?? "The other device"}
    /// Received clipboard content is in the history already. `copy` marks it as seen, so it is not recorded or sent again.
    private func received(_ entry:ClipEntry){
        groupText.received(entry)
        guard copyReceived else{return}
        // The user may have copied something since the last look at the clipboard. It belongs in the history before it is replaced.
        capture();copy(entry)
    }
    private func expire(){
        nextExpiry=Date().addingTimeInterval(600)
        if keepDays>0,history.removeOlder(than:Date().addingTimeInterval(-Double(keepDays)*86_400)){persist()}
    }
    func togglePause(){paused.toggle();count=board.changeCount;UserDefaults.standard.set(paused,forKey:"sendcopy.paused")}
    @discardableResult func copy(_ entry:ClipEntry)->Bool{
        guard ClipboardAccess.restore(entry,to:board) else{tell("Could not restore this item.");return false}
        count=board.changeCount;return true
    }
    func delete(_ entry:ClipEntry){history.remove(entry.id);persist()}
    func clear(){history.clear();if let store{historyQueue.async{store.forgetUnreadable()}};persist()}
    /// Pins an item to the ⌘ number it shows in `list`, so the number never changes until it is unpinned.
    func togglePin(_ entry:ClipEntry,in list:HistoryBrowser){
        if history.slot(of:entry.id) != nil{history.unpin(entry.id)}
        else{
            history.pin(entry.id,slot:list.slots[entry.id])
            guard history.slot(of:entry.id) != nil else{tell("All nine pins are in use. Unpin one first.");return}
        }
        persist()
    }
    private static let busyNote="Wait until the current action is finished."
    func run(_ action:@escaping @MainActor ()async throws->Void){
        guard !busy else{tell(Self.busyNote);return};busy=true
        Task{@MainActor in defer{busy=false}
            do{try await action()}catch{tell(error.localizedDescription)}
        }
    }
    /// Ends the session on this side. Interrupted transfers wait for the next connection.
    private func detach()async{
        listener=UUID();attached=false;offline();group=nil;known=[];contacts=[];newcomers=[];endShare();consent.withdraw()
        // On its own thread: the command thread may be waiting for the relay.
        _=try? await core.call(["op":"disconnect"],on:.own)
    }
    /// The group stays on the screen, but nobody in it can be reached.
    private func offline(){connected=false;offers=[];meeting=nil;joinRequests=[];showsGroupCode=false}
    /// `reset` starts again as a new device.
    func connect(reset:Bool=false){
        guard !busy else{tell(Self.busyNote);return}
        guard let seed,let vault else{tell("Secure storage unavailable.");return}
        let endpoint=server.trimmingCharacters(in:.whitespacesAndNewlines).trimmingCharacters(in:CharacterSet(charactersIn:"/"))
        guard let u=URLComponents(string:endpoint),let host=u.host,!host.isEmpty,u.user==nil,u.password==nil,
              u.scheme=="https"||u.scheme=="wss"||((u.scheme=="http"||u.scheme=="ws")&&["localhost","127.0.0.1","::1"].contains(host)) else{tell("Enter a TLS relay URL (HTTP only for localhost).");return}
        reconnect=true;nextReconnect=Date().addingTimeInterval(10)
        run{
            self.connecting=true;defer{self.connecting=false}
            await self.detach()
            let name=self.deviceName
            do{
                let folder=try vault.coreFolder()
                try await self.attempt{try await self.core.connect(server:endpoint,folder:folder,seed:seed,name:name,reset:reset)}
            }catch let e as CoreFailure where e.reason=="state_damaged"{
                // Another attempt would end the same way.
                self.reconnect=false;self.question = .startAgain;return
            }
            self.announcedName=name
            self.attached=true;self.activeServer=endpoint;self.connected=true
            if self.ownRelay{self.ownServer=endpoint}
            UserDefaults.standard.set(true,forKey:"sendcopy.autoConnect")
            self.listen();self.refresh()
        }
    }
    /// One step of an attempt to connect. The core finishes it even when the user disconnects meanwhile, and must then be told again.
    private func attempt(_ step:()async throws->Void)async throws{
        if reconnect{do{try await step()}catch{if reconnect{throw error}}}
        if !reconnect{await detach();throw LocalError.message("Disconnected.")}
    }
    /// Also ends an attempt to connect, because that can take long while the relay does not answer.
    func disconnect(){
        guard !busy || connecting else{tell(Self.busyNote);return}
        reconnect=false;UserDefaults.standard.set(false,forKey:"sendcopy.autoConnect")
        if connecting{Task{await detach()}}else{run{await self.detach()}}
    }

    // MARK: Devices
    /// Reads everything about devices again. The core knows it, so this does not wait for the relay.
    private func refreshDevices(){
        readDevicesAgain=true;guard !readingDevices else{return};readingDevices=true
        Task{@MainActor in defer{readingDevices=false}
            while readDevicesAgain{
                readDevicesAgain=false
                guard let value=try? await core.call(["op":"devices"],on:.local) as? [String:Any],attached else{return}
                let next=DeviceGroup(value["group"] as? [String:Any]),saved=(value["saved"] as? [[String:Any]] ?? []).compactMap(KnownDevice.init),met=(value["contacts"] as? [[String:Any]] ?? []).compactMap(Contact.init)
                if next != group{group=next}
                if saved != known{known=saved}
                if met != contacts{contacts=met}
                if group==nil{joinRequests=[];newcomers=[]}
                if group?.isUsable != true{showsGroupCode=false}
            }
        }
    }
    private func refreshJoinRequests(){
        Task{@MainActor in
            guard let list=try? await core.call(["op":"join_requests"],on:.local) as? [[String:Any]],connected else{return}
            joinRequests=list.compactMap(JoinRequest.init)
        }
    }
    func createGroup(){guard connected,group==nil else{return};run{defer{self.refreshDevices()};try await self.core.call(["op":"create_group"])}}
    /// For a relay that does not answer, or that knows another version of the group.
    func leave(){
        guard group != nil else{return}
        run{
            defer{self.refreshDevices()}
            do{try await self.core.call(["op":"leave_group"])}catch{self.question = .forgetGroup;throw error}
        }
    }
    var canForgetGroup:Bool{attached && group != nil}
    func forgetGroup(){run{defer{self.refreshDevices()};try await self.core.call(["op":"forget_group"])}}
    func removePeer(_ p:Peer){run{defer{self.refreshDevices()};try await self.core.call(["op":"remove_device","deviceId":p.id])}}
    /// Whether the verification codes of a phone come to this Mac.
    func set(codes:Bool,from phone:Peer){run{defer{self.refreshDevices()};try await self.core.call(["op":"allow_codes","deviceId":phone.id,"allow":codes],on:.local)}}

    // MARK: Meeting another device
    private func refreshMeeting(){
        nextMeetingCheck=Date().addingTimeInterval(3)
        Task{@MainActor in
            guard let view=try? await core.call(["op":"meeting"],on:.local),connected else{return}
            show((view as? [String:Any]).flatMap(Meeting.init))
        }
    }
    private func show(_ next:Meeting?){
        var next=next;next?.follow(meeting);if next != meeting{meeting=next}
        if let code=next?.code,code==oneTime?.code,oneTime?.used==nil{oneTime?.used=Date()}
    }
    private func meet(_ data:[String:Any]){
        let purpose=Meeting.Purpose(rawValue:data["purpose"] as? String ?? ""),name=data["deviceName"] as? String ?? "the other device"
        switch data["stage"] as? String{
        case "done":
            meeting=nil
            guard let id=data["deviceId"] as? String else{return}
            if purpose == .transfer{
                // A new code brings back a suggestion that the user has dismissed.
                dismissed.remove(id)
                if data["role"] as? String=="host"{claimed(data["code"] as? String,by:id,name)}else{tell("Connected to \(name). The content arrives now.")}
            }else{
                showsGroupCode=false
                if data["role"] as? String != "host"{tell("This Mac is now in a group with \(name).")}
            }
        case "failed":
            meeting=nil
            if data["reason"] as? String != "cancelled"{tell(data["message"] as? String ?? "The devices were not connected.")}
            // A code works once, also when nothing came of it.
            if let code=data["code"] as? String,code==oneTime?.code{endShare()}
        default:show(Meeting(data))
        }
    }
    func join(){let words=pairingWords.code;guard connected,group==nil,pairingWords.isComplete else{return}
        enter(words){self.pairingWords=PairingWords()}
    }
    func claimCode(){let code=Meeting.digits(codeInput);if code.count==Meeting.numberLength,!startsOneTime{enter(code){self.codeInput=""}}}
    private func enter(_ code:String,then done:@escaping()->Void){
        guard connected else{return}
        run{try await self.core.call(["op":"enter_code","code":code]);done();self.refreshMeeting()}
    }
    func enter(number:String){run{try await self.core.call(["op":"enter_number","number":number])}}
    func confirmNumber(){run{try await self.core.call(["op":"confirm_number"])}}
    func cancelMeeting(){
        Task{@MainActor in
            do{try await core.call(["op":"cancel_meeting"],on:.local)}catch{tell(error.localizedDescription)}
            refreshMeeting()
        }
    }
    func open(_ request:JoinRequest){run{defer{self.refreshJoinRequests()};try await self.core.call(["op":"open_request","meetingId":request.id])}}
    func decline(_ request:JoinRequest){run{defer{self.refreshJoinRequests()};try await self.core.call(["op":"decline_request","meetingId":request.id])}}
    func undo(_ device:Newcomer){run{defer{self.refreshDevices()};try await self.core.call(["op":"undo_join","deviceId":device.id]);self.dismiss(device)}}
    func dismiss(_ device:Newcomer){newcomers.removeAll{$0.id==device.id}}
    /// A QR code is good for one device and a short time, so an open window gets a new one.
    private func renewGroupCode(){
        groupCode=nil
        Task{@MainActor in
            do{
                guard let v=try await core.call(["op":"show_group_code"]) as? [String:Any],let qr=v["qr"] as? String,let words=v["code"] as? String,let seconds=(v["validitySeconds"] as? NSNumber)?.doubleValue else{throw LocalError.message("Missing code of the group.")}
                // Closed meanwhile.
                guard showsGroupCode else{forgetGroupCode();return}
                groupCode=GroupCode(qr:qr,words:words,expires:Date().addingTimeInterval(seconds))
            }catch{showsGroupCode=false;tell(error.localizedDescription)}
        }
    }
    func hideGroupCode(){showsGroupCode=false}
    private func forgetGroupCode(){groupCode=nil;hideCode()}
    /// The window that showed them is closed. Whoever is entering a code already goes on.
    func hideCodes(){
        showsGroupCode=false
        if preparing?.isForAgent==false{preparing?.isUnwanted=true}
        if let share=oneTime,share.used==nil,!share.isForAgent{endShare()}
    }
    private func hideCode(){Task{_=try? await core.call(["op":"hide_code"],on:.local)}}

    // MARK: Saved devices
    /// Devices outside the group that the user can choose. In the group, the group is the better way.
    var outside:[KnownDevice]{let members=Set(peers.map(\.id));return known.filter{!members.contains($0.id)}}
    /// Devices of the last one-time codes that are not saved yet.
    var suggestions:[Contact]{contacts.filter{!dismissed.contains($0.id)}}
    /// Tags that the user can choose without typing.
    var tags:[String]{var seen=Set<String>();return (known.map(\.tag).filter{!$0.isEmpty}.sorted()+["Family","Work","Friends"]).filter{seen.insert($0.lowercased()).inserted}}
    func refreshUsage(){
        guard connected else{usage=nil;return}
        Task{@MainActor in
            guard let value=try? await core.call(["op":"relay_usage"]) as? [String:Any],connected else{return}
            usage=RelayUsage(value)
        }
    }
    func save(_ contact:Contact){run{defer{self.refreshDevices()};try await self.core.call(["op":"save_device","deviceId":contact.id,"rule":DeviceRule.ask.rawValue])}}
    func dismiss(_ contact:Contact){dismissed.insert(contact.id);UserDefaults.standard.set(dismissed.intersection(contacts.map(\.id)).sorted(),forKey:"sendcopy.dismissedContacts")}
    func set(_ rule:DeviceRule,for device:KnownDevice){update(device,["rule":rule.rawValue])}
    /// An empty tag removes it.
    func set(tag:String,for device:KnownDevice){let tag=String(tag.trimmingCharacters(in:.whitespacesAndNewlines).prefix(40));if tag != device.tag{update(device,["tag":tag])}}
    private func update(_ device:KnownDevice,_ change:[String:Any]){run{defer{self.refreshDevices()};try await self.core.call(change.merging(["op":"update_device","deviceId":device.id]){$1})}}
    func forget(_ device:KnownDevice){run{defer{self.refreshDevices()};try await self.core.call(["op":"forget_device","deviceId":device.id])}}

    // MARK: Device name
    static var computerName:String{Host.current().localizedName ?? "Mac"}
    /// An empty name returns to the name of the Mac.
    func rename(_ input:String){
        let typed=String(input.trimmingCharacters(in:.whitespacesAndNewlines).prefix(60)),name=typed.isEmpty ? Self.computerName:typed
        guard name != deviceName else{return}
        let save={self.deviceName=name;if typed.isEmpty{UserDefaults.standard.removeObject(forKey:"sendcopy.deviceName")}else{UserDefaults.standard.set(name,forKey:"sendcopy.deviceName")}}
        guard connected else{save();return}
        run{try await self.core.call(["op":"rename","deviceName":name,"platform":"macos"]);self.announcedName=name;save()}
    }
    /// The core signs in again with the name that it knows. A name that the user changed meanwhile has to follow.
    private func announceName(){
        guard connected,announcedName != deviceName else{return}
        let name=deviceName
        Task{@MainActor in do{try await core.call(["op":"rename","deviceName":name,"platform":"macos"]);announcedName=name}catch{tell("Other devices still see the old name: \(error.localizedDescription)")}}
    }
    private func tick(){
        let now=Date()
        if now>=nextExpiry{expire()}
        endCode(at:now)
        // An event can get lost, and nothing else would take the card away.
        if meeting != nil,now>=nextMeetingCheck{refreshMeeting()}
        if notice != nil,now>=noticeEnd{notice=nil}
        if !running.isEmpty{let current=core.progress();if current != progress{progress=current}}
        for id in cancelled where core.cancel(id){cancelled.remove(id)}
        guard attached else{if reconnect,!busy,now>=nextReconnect{connect()};return}
        // The words can also change while a new QR code is on its way.
        if let code=groupCode,now>=code.expires || code.words != group?.code,meeting==nil{renewGroupCode()}
        // Somebody who has entered the code in time still gets the content. The end of a meeting can get lost, but not for ever.
        if let share=oneTime,now>=(share.used?.addingTimeInterval(600) ?? share.expires){endShare();tell("The one-time code expired.")}
        if now>=resumeAt{pump()}
    }
    /// Waits for relay events without polling. Rust reconnects while this waits.
    private func listen(){
        let id=UUID();listener=id
        Task{@MainActor in
            while listener==id{
                do{
                    let event=try await core.call(["op":"next_event","timeoutMs":25_000],on:.events)
                    guard listener==id else{return}
                    if let event=event as? [String:Any]{handle(event)}
                }catch let e as CoreFailure where e.code=="timeout"{}
                catch{
                    guard listener==id else{return}
                    offline();try? await Task.sleep(nanoseconds:3_000_000_000)
                }
            }
        }
    }
    /// Events are only hints, so everything the relay knows is read again after a gap.
    private func refresh(){resumeAt = .distantPast;announceName();refreshDevices();refreshMeeting();refreshJoinRequests();for entry in closing where entry.server==activeServer{close(entry.id,partial:entry.partial,at:entry.server)};refreshOffers();pump()}
    private func refreshOffers(){
        refreshAgain=true;guard !refreshing else{return};refreshing=true
        Task{@MainActor in defer{refreshing=false}
            while refreshAgain{
                refreshAgain=false
                guard let list=try? await core.call(["op":"pending_offers"]) as? [[String:Any]] else{return}
                // One that the user has discarded can still be on the list until the relay has closed it.
                let known=Set(transfers.map(\.id)+closing.map(\.id))
                offers=list.compactMap(Incoming.init).filter{!known.contains($0.id)}
                for offer in offers where consent.covers(offer,at:Date()){accept(offer)}
            }
        }
    }
    private func handle(_ event:[String:Any]){
        guard let name=event["name"] as? String,let data=event["data"] as? [String:Any] else{return}
        switch name{
        case "core-offline":offline()
        case "core-resync":connected=true;refresh()
        case "devices-changed":refreshDevices()
        case "offers-changed":refreshOffers()
        case "requests-changed":refreshJoinRequests()
        case "meeting":meet(data)
        case "member-added":if let device=Newcomer(data){dismiss(device);newcomers.append(device)};refreshDevices()
        case "removed-from-group":
            tell((data["by"] as? String).map{"\($0) removed this Mac from the group."} ?? "This Mac is no longer in the group.")
            refreshDevices();refreshOffers()
        case "relay-usage-warning":usage=RelayUsage(data);if let usage{tell(usage.warning)}
        case "text":if let text=data["text"] as? String{received(text,from:data["deviceName"] as? String ?? "Remote device")}
        case "text-waiting":if let text=WaitingText(data){waitingTexts=waitingTexts.suffix(WaitingText.limit-1)+[text]}
        case "text-answered":
            let state=SentText.State.declined
            if data["accepted"] as? Bool==false,let device=data["deviceId"] as? String,let answer=SentText(["deviceId":device,"state":state.rawValue]){tell(answer.problem(data["deviceName"] as? String ?? "The other device") ?? "")}
        case "code":if let code=ReceivedCode(data){received(code)}
        default:break
        }
    }
    private func received(_ text:String,from sender:String){
        guard !text.isEmpty else{return}
        let entry=ClipEntry(parts:[ClipPart(format:"text",data:Data(text.utf8))],origin:sender);insert(entry);received(entry)
    }
    func answer(_ text:WaitingText,accept:Bool){
        // The core may not have it any more. A failed answer must not leave it on the screen.
        waitingTexts.removeAll{$0.id==text.id}
        Task{@MainActor in
            do{
                let answer=try await core.call(["op":"answer_text","messageId":text.id,"accept":accept],on:.own) as? [String:Any]
                if let content=answer?["text"] as? String{received(content,from:text.sender)}
            }catch{tell(error.localizedDescription)}
        }
    }

    // MARK: Verification codes
    /// The code is on the clipboard for a short time, and neither the history nor another device gets it.
    private func received(_ code:ReceivedCode){
        // The user may have copied something since the last look at the clipboard. It belongs in the history before it is replaced.
        capture()
        count=ClipboardAccess.writePrivate(code.code,to:board,onlyHere:true);codeOnBoard=(count,Date().addingTimeInterval(ReceivedCode.lifetime))
        tell(code.notice);showCode?(code)
    }
    private func endCode(at now:Date){
        guard let code=codeOnBoard,now>=code.end else{return}
        codeOnBoard=nil
        // Only if nothing else was copied meanwhile.
        if board.changeCount==code.change{board.clearContents();count=board.changeCount}
    }

    // MARK: Transfers
    /// Keeps finished transfers for the user to see.
    private func remember(_ ended:[(TransferJob,TransferJob.End)]){
        guard !ended.isEmpty else{return}
        for (job,end) in ended{recentTransfers.add(PastTransfer(job,end,at:Date()))}
        saveRecent()
    }
    func clearRecentTransfers(){recentTransfers=[];saveRecent()}
    private func saveRecent(){do{try vault?.save(recentTransfers,name:"recent-transfers")}catch{tell(error.localizedDescription)}}
    private func saveTransfers()throws{guard let vault else{throw LocalError.message("Transfer storage unavailable.")};try vault.save(transfers,name:"open-transfers")}
    /// Saves the jobs before anything reaches the relay, then starts what can start.
    private func enqueue(_ jobs:[TransferJob])throws{
        let before=transfers;transfers+=jobs
        do{try saveTransfers()}catch{transfers=before;throw error}
        pump()
    }
    private func pump(){
        guard connected,vault != nil,Date()>=resumeAt else{return}
        for job in transfers.startable(running:running,server:activeServer){start(job)}
    }
    /// The user gave up before the core has started the transfer.
    private var cancelled:Set<String>=[]
    private func checkCancelled(_ job:TransferJob)throws{
        guard cancelled.contains(job.id),!job.isDownloaded else{return}
        close([job]);throw CoreFailure(code:"rejected",message:"Cancelled.",reason:"cancelled")
    }
    private func start(_ job:TransferJob){
        running.insert(job.id)
        Task{@MainActor in
            do{
                var end=TransferJob.End()
                if job.direction == .send{try await performSend(job)}else{end=try await performReceive(job)}
                settle(job.id,.drop(end))
            }catch{
                // performReceive may have marked the job as saved meanwhile.
                settle(job.id,(transfers.first{$0.id==job.id} ?? job).outcome(of:error))
            }
            pump()
        }
    }
    private func settle(_ id:String,_ outcome:TransferJob.Outcome){
        let wasCancelled=cancelled.remove(id) != nil
        running.remove(id);progress[id]=nil
        guard let i=transfers.firstIndex(where:{$0.id==id}) else{return}
        switch outcome{
        // Something else stopped it before the core heard of the user.
        case .wait where wasCancelled,.hold where wasCancelled:discard([transfers[i]]);return
        case .wait:resumeAt=Date().addingTimeInterval(5);return
        case .hold(let job):consent.ended(id,at:Date());transfers[i]=job;tell("\(job.title): \(job.problem ?? "")")
        case .drop(let end):
            let job=transfers.remove(at:i)
            consent.ended(id,at:Date());removeStaging(job);remember([(job,end)]);if let message=end.message{tell(message)}
        }
        do{try saveTransfers()}catch{tell(error.localizedDescription)}
    }
    private func performSend(_ job:TransferJob)async throws{
        try checkCancelled(job)
        try await core.call(["op":"send_file","transferId":job.id,"deviceId":job.target,"path":job.path,"name":job.name,"content":job.bundle ? "clipboard":"file","inGroup":job.agentID != nil],on:.own)
    }
    /// Returns what the user should know besides the result.
    private func performReceive(_ job:TransferJob)async throws->TransferJob.End{
        // On its own thread, because a network drive can answer slowly.
        if !job.saved,!job.bundle{try await Task.detached{try FileRules.requireFolder(of:job.path)}.value}
        try checkCancelled(job)
        // The folder can take so long that the user has changed the relay meanwhile. Another one does not know this transfer.
        guard connected,job.server==activeServer else{throw CoreFailure(code:"disconnected",message:"Disconnected.")}
        var receipt:[String:Any]?,failure:Error?
        // The content that is here already comes into the history in any case.
        do{receipt=try await core.call(["op":"receive_file","transferId":job.id,"destination":job.path],on:.own) as? [String:Any]}catch{guard !job.saved,job.isDownloaded else{throw error};failure=error}
        if !job.saved{
            // The downloaded bundle stays until its content is in the saved history.
            let entry=try await job.bundle ? unpack(job):ClipEntry(files:[URL(fileURLWithPath:job.path)],origin:job.peer)
            try await keep(entry)
            if job.bundle{received(entry)}
            if let i=transfers.firstIndex(where:{$0.id==job.id}){transfers[i].saved=true;try saveTransfers()}
        }
        if let failure{throw failure}
        let confirmation=receipt?["confirmation"] as? String
        if confirmation=="saved_closed"{return job.unconfirmed}
        guard confirmation=="confirmed" else{throw CoreFailure(code:"delivery_unknown",message:"Saved. The sender has not been told yet.")}
        return TransferJob.End()
    }
    private func unpack(_ job:TransferJob)async throws->ClipEntry{
        let out=URL(fileURLWithPath:job.path).deletingLastPathComponent().appendingPathComponent(UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:out,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer{try? FileManager.default.removeItem(at:out)}
        guard let unpacked=try await core.call(["op":"unpack_clipboard_bundle","path":job.path,"directory":out.path],on:.own) as? [[String:Any]] else{throw LocalError.message("Invalid clipboard bundle.")}
        let parts=try unpacked.map{v->ClipPart in
            guard let format=v["format"] as? String,let path=v["path"] as? String else{throw LocalError.message("Invalid clipboard representation.")}
            return ClipPart(format:format,data:try Data(contentsOf:URL(fileURLWithPath:path)))
        }
        return ClipEntry(parts:parts,origin:job.peer)
    }
    func cancel(_ job:TransferJob){
        guard running.contains(job.id) else{discard([job]);return}
        if !core.cancel(job.id){cancelled.insert(job.id)}
    }
    /// Continues stopped transfers. Without a list it continues all of them.
    func retry(_ jobs:[TransferJob]?=nil){
        let ids=Set((jobs ?? transfers).map(\.id))
        for i in transfers.indices where ids.contains(transfers[i].id){transfers[i].problem=nil}
        do{try saveTransfers()}catch{tell(error.localizedDescription)}
        resumeAt = .distantPast;pump()
        if !connected{tell("Transfers continue when SendCopy is connected.")}
    }
    /// Ends transfers for both devices and deletes what they left behind. Running ones are not touched.
    func discard(_ jobs:[TransferJob]){
        let ids=Set(jobs.map(\.id)).subtracting(running),gone=transfers.filter{ids.contains($0.id)}
        transfers.removeAll{ids.contains($0.id)}
        remember(gone.map{($0,$0.discarded)})
        for job in gone{consent.ended(job.id,at:Date());removeStaging(job)}
        close(gone.filter{!$0.saved})
        do{try saveTransfers()}catch{tell(error.localizedDescription)}
    }
    /// Transfers that their relay has not closed yet, so the other device still waits.
    private struct Closing:Codable,Equatable{let id:String;let server:String;var partial:String?=nil}
    private var closing:[Closing]{
        get{UserDefaults.standard.data(forKey:"sendcopy.closing").flatMap{try? JSONDecoder().decode([Closing].self,from:$0)} ?? []}
        set{UserDefaults.standard.set(try? JSONEncoder().encode(Array(newValue.suffix(200))),forKey:"sendcopy.closing")}
    }
    private func close(_ jobs:[TransferJob]){
        closing=closing.filter{old in !jobs.contains{$0.id==old.id}}+jobs.map{Closing(id:$0.id,server:$0.server,partial:$0.direction == .receive && !$0.bundle ? $0.path:nil)}
        for job in jobs{close(job.id,partial:job.direction == .receive && !job.bundle ? job.path:nil,at:job.server)}
    }
    /// Another relay than the one of now does not know the transfer. Then only the partial file goes.
    private func close(_ id:String,partial:String?,at server:String){
        let isLocal=server != activeServer
        var request:[String:Any]=["op":"discard_transfer","transferId":id,"localOnly":isLocal];if let partial{request["destination"]=partial}
        Task{@MainActor in
            do{try await core.call(request)}
            // Offline. The next connection tries again. Every other answer means that the relay has closed it.
            catch let e as CoreFailure where ["transport","disconnected","timeout","retry_later","busy","delivery_unknown","io"].contains(e.code){return}
            catch{}
            if !isLocal{closing.removeAll{$0.id==id && $0.server==server}}
        }
    }
    func send(_ entry:ClipEntry,to peer:Peer){
        if !entry.files.isEmpty{send(entry.files,to:peer);return}
        guard canSend else{return}
        run{
            var job=try await self.bundleJob(entry);job.target=peer.id;job.peer=peer.name
            do{try self.enqueue([job])}catch{self.removeStaging(job);throw error}
        }
    }
    func send(_ files:[URL],to peer:Peer,finished:((Bool)->Void)?=nil){
        guard canSend,!files.isEmpty else{return}
        let server=activeServer
        Task{@MainActor in
            do{
                // On its own thread, because a network drive can answer slowly.
                try await Task.detached{for file in files{_=try FileRules.check(file)}}.value
                try enqueue(files.map{TransferJob(id:UUID().uuidString.lowercased(),server:server,direction:.send,path:$0.path,name:$0.lastPathComponent,target:peer.id,peer:peer.name,bundle:false)})
                finished?(true)
            }catch{tell(error.localizedDescription);finished?(false)}
        }
    }
    func selectFiles(_ files:[URL]){
        var known=Set(selectedFiles)
        selectedFiles += files.filter{known.insert($0).inserted}
    }
    func clearSelectedFiles(){selectedFiles=[]}
    func sendSelectedFiles(to peer:Peer){
        guard canSend,peer.online,!sendingSelectedFiles,!selectedFiles.isEmpty else{return}
        let files=selectedFiles
        sendingSelectedFiles=true
        send(files,to:peer){ success in
            if success{self.selectedFiles.removeAll{files.contains($0)}}
            self.sendingSelectedFiles=false
        }
    }
    /// Packs clipboard formats into one file in a work folder of its own.
    private func bundleJob(_ entry:ClipEntry)async throws->TransferJob{
        guard let vault else{throw LocalError.message("Transfer storage unavailable.")}
        let id=UUID().uuidString.lowercased(),dir=try vault.workdir(id),dest=dir.appendingPathComponent("sendcopy-clipboard.scclip")
        do{
            var parts:[[String:String]]=[]
            for part in entry.parts{let path=dir.appendingPathComponent(part.format);try part.data.write(to:path,options:.withoutOverwriting);parts.append(["format":part.format,"path":path.path])}
            try await core.call(["op":"pack_clipboard_bundle","parts":parts,"destination":dest.path],on:.own)
            for part in entry.parts{try? FileManager.default.removeItem(at:dir.appendingPathComponent(part.format))}
            return TransferJob(id:id,server:activeServer,direction:.send,path:dest.path,name:dest.lastPathComponent,bundle:true)
        }catch{try? FileManager.default.removeItem(at:dir);throw error}
    }
    private func removeStaging(_ job:TransferJob){if job.isStaged{try? FileManager.default.removeItem(at:URL(fileURLWithPath:job.path).deletingLastPathComponent())}}
    /// Work folders that no saved transfer refers to, for example after a crash.
    private func removeUnusedStaging(){
        guard let vault else{return}
        let used=Set(transfers.filter(\.isStaged).map{URL(fileURLWithPath:$0.path).deletingLastPathComponent().lastPathComponent})
        let folders=(try? FileManager.default.contentsOfDirectory(at:vault.root.appendingPathComponent("staging"),includingPropertiesForKeys:nil)) ?? []
        for folder in folders where !used.contains(folder.lastPathComponent){try? FileManager.default.removeItem(at:folder)}
    }
    func pickFiles(multiple:Bool=true)->[URL]{
        let panel=NSOpenPanel();panel.canChooseFiles=true;panel.canChooseDirectories=false;panel.allowsMultipleSelection=multiple
        NSApp.activate(ignoringOtherApps:true)
        return panel.runModal() == .OK ? panel.urls:[]
    }
    func chooseFiles(_ peer:Peer){send(pickFiles(),to:peer)}

    // MARK: One-time codes
    var canShare:Bool{connected && !busy && !hasShare && meeting==nil && !showsGroupCode && !startsOneTime && vault != nil}
    /// The core connects this Mac with one device at a time without a group. Until its content is on the way, another code would end that.
    var startsOneTime:Bool{transfers.contains{$0.isOneTime && $0.problem==nil && (progress[$0.id]?.share ?? 0)==0}}
    /// The core shows one code at a time, so a one-time code also counts while it is being made.
    var hasShare:Bool{oneTime != nil || preparing != nil}
    @Published private var preparing:(isForAgent:Bool,isUnwanted:Bool)?
    func share(_ entry:ClipEntry){
        guard canShare else{return}
        guard entry.files.count<=1 else{tell("A one-time code can carry one file.");return}
        run{_=try await self.createShare(entry)}
    }
    private func createShare(_ entry:ClipEntry,forAgent:Bool=false)async throws->OneTimeShare{
        preparing=(forAgent,false);defer{preparing=nil}
        let job=if let file=entry.files.first{
            TransferJob(id:UUID().uuidString.lowercased(),server:activeServer,direction:.send,path:file.path,name:file.lastPathComponent,bundle:false)
        }else{try await bundleJob(entry)}
        do{
            _=try FileRules.check(URL(fileURLWithPath:job.path))
            guard let v=try await core.call(["op":"create_one_time_code"]) as? [String:Any],let code=v["code"] as? String,let qr=v["qr"] as? String,let seconds=(v["validitySeconds"] as? NSNumber)?.doubleValue else{throw LocalError.message("Missing one-time code.")}
            // Its window was closed meanwhile.
            guard preparing?.isUnwanted==false else{hideCode();throw LocalError.message("The one-time code was not created, because its window is closed.")}
            let share=OneTimeShare(code:code,qr:qr,expires:Date().addingTimeInterval(seconds),title:entry.title,job:job,isForAgent:forAgent)
            oneTime=share;return share
        }catch{removeStaging(job);throw error}
    }
    func cancelShare(){if let code=meeting?.code,code==oneTime?.code{cancelMeeting()};endShare()}
    private func endShare(){if let share=oneTime{removeStaging(share.job);oneTime=nil;hideCode()}}
    /// Another device has used the code: the content becomes a normal transfer.
    private func claimed(_ code:String?,by device:String,_ name:String){
        // A late event can be about an earlier code. Its content is gone, and that of this one is for somebody else.
        guard let share=oneTime,share.code==code else{return}
        var job=share.job;job.target=device;job.peer=name;job.isOneTime=true
        do{try enqueue([job]);oneTime=nil}catch{endShare();tell(error.localizedDescription)}
    }

    // MARK: Receiving
    func chooseReceiveFolder(){
        let panel=NSOpenPanel();panel.canChooseFiles=false;panel.canChooseDirectories=true;panel.canCreateDirectories=true;panel.directoryURL=receiveFolder
        NSApp.activate(ignoringOtherApps:true)
        if panel.runModal() == .OK,let url=panel.url{receiveFolder=url;UserDefaults.standard.set(url.path,forKey:"sendcopy.receiveFolder")}
    }
    func reject(_ offer:Incoming){
        offers.removeAll{$0.id==offer.id}
        Task{@MainActor in do{try await core.call(["op":"reject_transfer","transferId":offer.id])}catch{tell(error.localizedDescription);refreshOffers()}}
    }
    /// `all` also accepts further files from this sender while they keep arriving.
    func accept(_ offer:Incoming,all:Bool=false){
        guard let vault else{return}
        do{
            // Names of running downloads are not on disk yet.
            let taken=Set(transfers.filter{$0.direction == .receive}.map(\.path))
            let path=offer.bundle ? try vault.workdir(offer.id).appendingPathComponent("received.scclip"):FileRules.destination(for:offer.name,in:receiveFolder,taken:taken)
            try enqueue([TransferJob(id:offer.id,server:activeServer,direction:.receive,path:path.path,name:offer.name,target:offer.senderId,peer:offer.sender,bundle:offer.bundle)])
            if all{consent.receiveAll(offer)}
            offers.removeAll{$0.id==offer.id}
        }catch{consent.ended(offer.id,at:Date());tell(error.localizedDescription)}
    }

    #if !SENDCOPY_STORE
    // MARK: AI agents
    func addAgentFolders(){
        let panel=NSOpenPanel();panel.canChooseFiles=false;panel.canChooseDirectories=true;panel.allowsMultipleSelection=true;panel.prompt="Allow"
        NSApp.activate(ignoringOtherApps:true)
        if panel.runModal() == .OK{allowAgentFolders(panel.urls)}
    }
    func allowAgentFolders(_ urls:[URL]){
        for url in urls{
            if let path=AgentFiles.real(url.path),!agentFolders.contains(path){agentFolders.append(path)}
        }
    }
    func removeAgentFolder(_ folder:String){agentFolders.removeAll{$0==folder}}
    private func serveAgents(){
        agents?.stop();agents=nil
        guard agentsAllowed else{
            if preparing?.isForAgent==true{preparing?.isUnwanted=true}
            if let share=oneTime,share.isForAgent,share.used==nil{endShare()}
            return
        }
        guard let vault else{return}
        let server=AgentServer(path:vault.root.appendingPathComponent("agents.sock").path){[weak self] request in
            guard let self else{throw LocalError.message("SendCopy is closing.")}
            return try await self.answer(agent:request)
        }
        do{try server.start();agents=server}catch{tell(error.localizedDescription)}
    }
    /// What an agent can ask for. The questions are in `native/mcp/src/tools.rs`.
    func answer(agent request:[String:Any])async throws->Any{
        func value(_ key:String)throws->String{
            guard let text=request[key] as? String,!text.isEmpty else{throw LocalError.message("Missing \(key).")}
            return text
        }
        // The user can turn it off while a question is on its way.
        guard agentsAllowed else{throw LocalError.message("The user does not let AI agents send with SendCopy.")}
        let op=request["op"] as? String
        if op=="transfer"{return try agentTransfer(value("id"))}
        guard connected else{throw LocalError.message("SendCopy is offline. The user can connect it in its settings.")}
        guard group != nil else{throw LocalError.message("This Mac is in no group of SendCopy. The user can join one under Devices.")}
        switch op{
        case "devices":return peers.map{["id":$0.id,"name":$0.name,"platform":$0.platform,"online":$0.online]}
        case "send_text":
            let text=try value("text")
            // Only the devices of the group, also if one of them is saved in addition and has just left it.
            var command:[String:Any]=["op":"send_text_to_group","text":text]
            if request["device"] is String{let peer=try onlinePeer(value("device"));command=["op":"send_text","deviceId":peer.id,"text":text,"inGroup":true]}
            let names=Dictionary(peers.map{($0.id,$0.name)}){first,_ in first},answer=try await core.call(command,on:.own)
            let answers=(answer as? [[String:Any]] ?? [answer as? [String:Any] ?? [:]]).compactMap(SentText.init)
            func name(_ sent:SentText)->String{names[sent.device] ?? "A device"}
            return ["sent":answers.filter{$0.state == .received}.map(name),"problems":answers.compactMap{$0.problem(name($0))}]
        case "create_code":
            let text=try value("text")
            guard canShare else{throw LocalError.message("SendCopy shows another one-time code or is busy. Try again in a minute.")}
            busy=true;defer{busy=false}
            let share=try await createShare(ClipEntry(parts:[ClipPart(format:"text",data:Data(text.utf8))]),forAgent:true)
            return ["code":share.code,"seconds":max(0,Int(share.expires.timeIntervalSinceNow.rounded()))]
        case "send_file":
            let path=try value("path"),device=try value("device"),folders=agentFolders
            guard !folders.isEmpty else{throw LocalError.message("The user has not allowed a folder for files yet. They can add one in the settings of SendCopy, under AI agents.")}
            _=try onlinePeer(device)
            guard let vault else{throw LocalError.message("Transfer storage unavailable.")}
            let id=UUID().uuidString.lowercased(),server=activeServer,listener=agents
            let dir=try vault.workdir(id),copy=dir.appendingPathComponent("content")
            do{
                let name=try await Task.detached{try AgentFiles.stage(path,in:folders,to:copy)}.value
                guard agentsAllowed,agents === listener,folders==agentFolders,server==activeServer else{
                    throw LocalError.message("SendCopy settings changed while preparing this file. Try again.")
                }
                let peer=try onlinePeer(device)
                let job=TransferJob(id:id,server:server,direction:.send,path:copy.path,name:name,target:peer.id,peer:peer.name,bundle:false,agentID:id)
                try enqueue([job])
            }catch{try? FileManager.default.removeItem(at:dir);throw error}
            return try agentTransfer(id)
        default:throw LocalError.message("This version of SendCopy does not know this question.")
        }
    }
    private func onlinePeer(_ id:String)throws->Peer{
        guard canSend,let peer=peers.first(where:{$0.id==id && $0.online}) else{throw LocalError.message("The device is offline.")}
        return peer
    }
    private func agentTransfer(_ id:String)throws->[String:Any]{
        func answer(_ title:String,_ device:String,_ state:String,_ percent:Int?,_ note:String?)->[String:Any]{
            ["id":id,"title":title,"device":device,"state":state,"percent":percent ?? NSNull(),"note":note ?? NSNull()]
        }
        if let job=transfers.first(where:{$0.agentID==id}){
            let now=core.progress()[job.id]
            return answer(job.title,job.peer,job.problem==nil ? "running":"stopped",Int((now?.share ?? 0)*100),job.problem ?? now?.waitingFor)
        }
        guard let past=recentTransfers.first(where:{$0.agentID==id}) else{throw LocalError.message("SendCopy does not know this transfer any more.")}
        return answer(past.title,past.peer,past.result.rawValue,nil,past.note)
    }
    #endif
}
