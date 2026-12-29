import AppKit
import Combine
import Foundation

enum Appearance:String,CaseIterable{
    case system,light,dark
    var label:String{rawValue.capitalized}
    @MainActor func apply(){NSApp.appearance=self == .system ? nil:NSAppearance(named:self == .dark ? .darkAqua:.aqua)}
}

@MainActor
final class AppModel:ObservableObject {
    @Published private(set) var history=ClipHistory()
    let panelList=HistoryBrowser(),libraryList=HistoryBrowser()
    @Published var section=AppSection.history
    /// The relay that SendCopy runs. Everybody can also use their own.
    /// This is its first address. It stays the name of the relay in the saved groups and transfers, so it never changes.
    static let sendCopyRelay="https://sendcopy-production.up.railway.app"
    /// Where the relay of SendCopy is now.
    static let sendCopyAddress="https://relay.sendcopy.cc"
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
    @Published private(set) var pairingCode=""
    /// Pairing code of the group that this Mac asked to join. A member has to accept it.
    @Published private(set) var joining:String?
    private var nextJoinCheck=Date.distantPast
    /// Devices that ask to join this group.
    @Published private(set) var joinRequests:[JoinRequest]=[]
    private var nextRequestCheck=Date.distantPast
    @Published private(set) var peers:[Peer]=[]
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
    @Published private(set) var textOffer:[String:Any]?
    /// The relay drops a text offer that nobody answers after two minutes.
    private var textOfferEnd=Date.distantFuture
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
    var identity:Secrets.Identity?
    private var store:HistoryStore?
    private var consent=ReceiveConsent()
    private let captureQueue=DispatchQueue(label:"sendcopy.capture",qos:.userInitiated)
    private let historyQueue=DispatchQueue(label:"sendcopy.history",qos:.utility)
    private let pictureQueue=DispatchQueue(label:"sendcopy.pictures",qos:.utility)
    private var readingPicture=false
    /// Pictures that macOS could not read. SendCopy tries again after its next start.
    private var unreadPictures:Set<UUID>=[]
    private let board=NSPasteboard.general
    private var count=0
    private var timers:[Timer]=[]
    /// Rust has a connection for this session. It restores that connection on its own.
    private var attached=false
    private var listener=UUID()
    private var refreshing=false,refreshAgain=false
    private var checkingShare=false,nextShareCheck=Date.distantPast
    private var resumeAt=Date.distantPast
    /// The user wants a connection.
    private var reconnect=false
    private var nextReconnect=Date.distantPast
    var activeServer=""
    /// The name that the relay got from this connection.
    private var announcedName=""
    init(){
        keepDays=UserDefaults.standard.object(forKey:"sendcopy.keepDays") as? Int ?? 30
        deviceName=UserDefaults.standard.string(forKey:"sendcopy.deviceName") ?? Self.computerName
        let saved=UserDefaults.standard.string(forKey:"sendcopy.server") ?? ""
        ownServer=saved==Self.sendCopyRelay ? "":saved
        ownRelay=UserDefaults.standard.object(forKey:"sendcopy.ownRelay") as? Bool ?? !(saved.isEmpty || saved==Self.sendCopyRelay)
        count=board.changeCount;paused=UserDefaults.standard.bool(forKey:"sendcopy.paused")
        let downloads=FileManager.default.urls(for:.downloadsDirectory,in:.userDomainMask).first ?? FileManager.default.homeDirectoryForCurrentUser
        receiveFolder=UserDefaults.standard.string(forKey:"sendcopy.receiveFolder").map{URL(fileURLWithPath:$0,isDirectory:true)} ?? downloads
        #if DEBUG
        if ProcessInfo.processInfo.environment["SENDCOPY_SCREENSHOT_DIR"] != nil {
            // The installed app can hold the shortcut, so the captures do not register it.
            connected=true;shortcutActive=true
            pairingCode="river-stone-cloud-lamp"
            recentTransfers=[PastTransfer(screenshotID:"1",direction:.receive,title:"Project brief.pdf",peer:"iPad Pro",minutesAgo:2),PastTransfer(screenshotID:"2",direction:.send,title:"Design assets.zip",peer:"iPhone",minutesAgo:8),PastTransfer(screenshotID:"3",direction:.receive,title:"Meeting notes.txt",peer:"iPad Pro",minutesAgo:15)]
            peers=[Peer(id:"ipad",name:"iPad Pro",platform:"iPad",online:true,route:"paired"),Peer(id:"iphone",name:"iPhone",platform:"iPhone",online:true,route:"paired")]
            for (origin, text) in [("iPad", "Meeting notes\nMonday 10:00 AM"), ("iPhone", "See you this evening!"), ("MacBook Pro", "Design files are ready."), ("iPad", "https://example.com/project-plan")] {
                history.insert(ClipEntry(parts:[ClipPart(format:"text",data:Data(text.utf8))],origin:origin))
            }
            if let first=history.entries.first { history.pin(first.id) }
            panelList.update(history);libraryList.update(history)
            return
        }
        #endif
        do{
            let vault=try Vault.open(),store=HistoryStore(vault:vault)
            history=try store.load();identity=try Secrets.identity()
            // Nothing depends on this list, so a damaged one only starts again.
            recentTransfers=(try? vault.load([PastTransfer].self,name:"recent-transfers")) ?? []
            transfers=(try vault.load([TransferJob].self,name:"transfers") ?? []).map{$0.problem==nil ? $0.held("Interrupted when SendCopy quit."):$0}
            self.store=store;self.vault=vault
            // Transfers of the first version cannot continue on the current relay.
            try vault.remove("job");try vault.remove("queue")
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
        timers.forEach{$0.invalidate()}
        #if !SENDCOPY_STORE
        agents?.stop()
        #endif
        // Also repeats a write that failed before.
        let store=store,snapshot=history;historyQueue.sync{try? store?.save(snapshot)}
    }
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
        guard shareCopies,connected,!pairingCode.isEmpty,peers.contains(where:\.online),let text=groupText.next(entry,isRemote:isRemote) else{return}
        Task{@MainActor in
            do{try await core.call(["op":"send_text_to_group","text":text])}
            catch{groupText.failed(text);tell("The copied text did not reach your group: \(error.localizedDescription)")}
        }
    }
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
        listener=UUID();attached=false;offline();pairingCode="";joining=nil;known=[];contacts=[];endShare();consent.withdraw()
        // On its own thread: the command thread may be waiting for the relay.
        _=try? await core.call(["op":"disconnect"],on:.own)
    }
    private func offline(){connected=false;peers=[];offers=[];textOffer=nil;joinRequests=[]}
    private func account(_ endpoint:String)->String{"pairing:"+endpoint}
    private var joinAccount:String{"joining:"+activeServer}
    func connect(){
        guard !busy else{tell(Self.busyNote);return}
        guard let identity else{tell("Secure identity unavailable.");return}
        let typed=server.trimmingCharacters(in:.whitespacesAndNewlines).trimmingCharacters(in:CharacterSet(charactersIn:"/"))
        let endpoint=typed==Self.sendCopyAddress ? Self.sendCopyRelay:typed
        guard let u=URLComponents(string:endpoint),let host=u.host,!host.isEmpty,u.user==nil,u.password==nil,
              u.scheme=="https"||u.scheme=="wss"||((u.scheme=="http"||u.scheme=="ws")&&["localhost","127.0.0.1","::1"].contains(host)) else{tell("Enter a TLS relay URL (HTTP only for localhost).");return}
        reconnect=true;nextReconnect=Date().addingTimeInterval(10)
        run{
            self.connecting=true;defer{self.connecting=false}
            await self.detach()
            let code:String?
            // Without this, each new attempt would ask for Keychain access again.
            do{code=try Secrets.read(self.account(endpoint)).flatMap{String(data:$0,encoding:.utf8)}}catch{self.reconnect=false;throw error}
            let name=self.deviceName
            try await self.attempt{try await self.core.connect(server:endpoint==Self.sendCopyRelay ? Self.sendCopyAddress:endpoint,identity:identity,name:name)}
            self.announcedName=name
            var member=true
            if let code{
                try await self.attempt{
                    do{try await self.core.call(["op":"reattach","pairingCode":code])}
                    catch let e as CoreFailure where e.reason=="membership_unavailable"{member=false}
                    // Otherwise this Mac would look connected but miss its group. The timer tries again.
                    catch{await self.detach();throw error}
                }
                if member{self.pairingCode=code}
            }
            self.attached=true;self.activeServer=endpoint;self.connected=true
            if self.ownRelay{self.ownServer=endpoint}
            UserDefaults.standard.set(true,forKey:"sendcopy.autoConnect")
            self.listen()
            if !member{self.forgetGroup()}
            // An unreadable request is no reason to stay offline. The user can ask again.
            else if code==nil{self.joining=(try? Secrets.read(self.joinAccount)).flatMap{$0}.flatMap{String(data:$0,encoding:.utf8)}}
            self.refresh()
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
    /// Without an answer the device list could stay wrong, so the timer connects again.
    private func recover(){
        let code=pairingCode,current=listener
        Task{@MainActor in
            do{try await core.call(["op":"reattach","pairingCode":code])}
            catch{guard listener==current else{return};await detach()}
        }
    }
    private func forgetGroup(){
        try? Secrets.remove(account(activeServer));pairingCode="";joinRequests=[];peers=[];offers=[]
        tell("This Mac is no longer in the group. Enter the pairing code to ask to join again.")
    }
    private func remember(_ code:String)throws{waitForApproval(nil);try Secrets.write(Data(code.utf8),account:account(activeServer));pairingCode=code;pairingWords=PairingWords()}
    func newPairing(){guard connected,pairingCode.isEmpty else{return}
        run{guard let v=try await self.core.call(["op":"generate_pairing_code","approval":true]) as? [String:Any],let code=v["pairingCode"] as? String else{throw LocalError.message("Missing pairing code.")}
            _=try await self.core.call(["op":"pair","pairingCode":code]);try self.remember(code)}
    }
    func join(){let code=pairingWords.code;guard connected,pairingCode.isEmpty,pairingWords.isComplete else{return}
        run{
            do{try await self.enter(code)}
            catch let e as CoreFailure where e.reason=="approval_required"{
                self.waitForApproval(code);self.nextJoinCheck=Date().addingTimeInterval(30);self.pairingWords=PairingWords()
            }
        }
    }
    private func enter(_ code:String)async throws{_=try await core.call(["op":"pair","pairingCode":code]);try remember(code)}
    /// The answer can take a while, so the request also survives a restart of SendCopy.
    private func waitForApproval(_ code:String?){
        joining=code
        do{if let code{try Secrets.write(Data(code.utf8),account:joinAccount)}else{try Secrets.remove(joinAccount)}}catch{tell(error.localizedDescription)}
    }
    func cancelJoin(){waitForApproval(nil);Task{@MainActor in _=try? await core.call(["op":"cancel_join"])}}
    /// The relay also announces the answer, but an announcement can get lost.
    private func checkJoin(){
        guard let code=joining,connected,!busy else{return}
        nextJoinCheck=Date().addingTimeInterval(30)
        Task{@MainActor in
            let answer=try? await core.call(["op":"join_state","pairingCode":code]) as? [String:Any]
            guard joining==code,let state=answer?["state"] as? String else{return}
            if state=="approved"{
                if busy{nextJoinCheck = .distantPast}else{
                    run{
                        do{try await self.enter(code)}
                        catch let e as CoreFailure where e.reason=="rejected"{
                            // For example, the group is full now. Another attempt would get the same answer.
                            self.cancelJoin();throw e
                        }
                    }
                }
            }else if state=="none"{waitForApproval(nil);tell("The group did not accept this Mac, or the request is too old. You can ask again.")}
        }
    }
    private func refreshJoinRequests(){
        guard connected,!pairingCode.isEmpty else{joinRequests=[];return}
        nextRequestCheck=Date().addingTimeInterval(60)
        Task{@MainActor in
            guard let list=try? await core.call(["op":"join_requests"]) as? [[String:Any]],connected,!pairingCode.isEmpty else{return}
            joinRequests=list.compactMap(JoinRequest.init)
        }
    }
    func answer(_ request:JoinRequest,accept:Bool){
        run{
            defer{self.refreshJoinRequests()}
            try await self.core.call(["op":"answer_join","deviceId":request.id,"accept":accept])
            self.joinRequests.removeAll{$0.id==request.id}
        }
    }

    // MARK: Known devices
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
    private func refreshKnown(){
        Task{@MainActor in
            if let list=try? await core.call(["op":"known_devices"]) as? [[String:Any]],connected{known=list.compactMap(KnownDevice.init)}
            if let list=try? await core.call(["op":"contacts"]) as? [[String:Any]],connected{contacts=list.compactMap(Contact.init)}
        }
    }
    func save(_ contact:Contact){
        run{
            defer{self.refreshKnown()}
            try await self.core.call(["op":"add_known_device","device":["deviceId":contact.device,"deviceName":contact.name,"platform":contact.platform],"fingerprint":contact.fingerprint,"action":DeviceRule.ask.rawValue])
            self.contacts.removeAll{$0.device==contact.device}
        }
    }
    func dismiss(_ contact:Contact){dismissed.insert(contact.id);UserDefaults.standard.set(dismissed.intersection(contacts.map(\.id)).sorted(),forKey:"sendcopy.dismissedContacts")}
    func set(_ rule:DeviceRule,for device:KnownDevice){update(device,["action":rule.rawValue])}
    /// An empty tag removes it.
    func set(tag:String,for device:KnownDevice){let tag=String(tag.trimmingCharacters(in:.whitespacesAndNewlines).prefix(40));if tag != device.tag{update(device,["tag":tag])}}
    private func update(_ device:KnownDevice,_ change:[String:Any]){
        run{
            defer{self.refreshKnown()}
            try await self.core.call(change.merging(["op":"update_known_device","knownDeviceId":device.id]){$1})
        }
    }
    func forget(_ device:KnownDevice){
        run{
            defer{self.refreshKnown()}
            try await self.core.call(["op":"delete_known_device","knownDeviceId":device.id]);self.known.removeAll{$0.id==device.id}
        }
    }

    // MARK: Device name
    static var computerName:String{Host.current().localizedName ?? "Mac"}
    /// An empty name returns to the name of the Mac.
    func rename(_ input:String){
        let typed=String(input.trimmingCharacters(in:.whitespacesAndNewlines).prefix(60)),name=typed.isEmpty ? Self.computerName:typed
        guard name != deviceName else{return}
        let save={self.deviceName=name;if typed.isEmpty{UserDefaults.standard.removeObject(forKey:"sendcopy.deviceName")}else{UserDefaults.standard.set(name,forKey:"sendcopy.deviceName")}}
        guard connected else{save();return}
        run{try await self.core.call(["op":"update_device_info","deviceName":name,"platform":"macos"]);self.announcedName=name;save()}
    }
    /// The core signs in again with the name that it knows. A name that the user changed meanwhile has to follow.
    private func announceName(){
        guard connected,announcedName != deviceName else{return}
        let name=deviceName
        Task{@MainActor in do{try await core.call(["op":"update_device_info","deviceName":name,"platform":"macos"]);announcedName=name}catch{tell("Other devices still see the old name: \(error.localizedDescription)")}}
    }
    func leave(){guard connected,!pairingCode.isEmpty else{return}
        run{_=try await self.core.call(["op":"leave_group"]);try Secrets.remove(self.account(self.activeServer));self.pairingCode="";self.joinRequests=[];self.peers=[]}
    }
    func removePeer(_ p:Peer){run{_=try await self.core.call(["op":"remove_device","deviceId":p.id]);self.peers.removeAll{$0.id==p.id}}}
    private func tick(){
        let now=Date()
        if now>=nextExpiry{expire()}
        if joining != nil,now>=nextJoinCheck{checkJoin()}
        // The relay drops a request after its time, and an announcement of a new one can get lost.
        if connected,!pairingCode.isEmpty,now>=nextRequestCheck{refreshJoinRequests()}
        if textOffer != nil,now>=textOfferEnd{textOffer=nil}
        if notice != nil,now>=noticeEnd{notice=nil}
        if !running.isEmpty{let current=core.progress();if current != progress{progress=current}}
        guard attached else{if reconnect,!busy,now>=nextReconnect{connect()};return}
        if let share=oneTime,connected,now>share.expires.addingTimeInterval(3),now>=nextShareCheck{checkShare()}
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
    private func refresh(){resumeAt = .distantPast;announceName();refreshOffers();refreshKnown();refreshJoinRequests();nextJoinCheck = .distantPast;if oneTime != nil{checkShare()};pump()}
    private func refreshOffers(){
        refreshAgain=true;guard !refreshing else{return};refreshing=true
        Task{@MainActor in defer{refreshing=false}
            while refreshAgain{
                refreshAgain=false
                guard let list=try? await core.call(["op":"pending_offers"]) as? [[String:Any]] else{return}
                let known=Set(transfers.map(\.id))
                offers=list.compactMap(Incoming.init).filter{!known.contains($0.id)}
                for offer in offers where consent.covers(offer,at:Date()){accept(offer)}
            }
        }
    }
    private func handle(_ event:[String:Any]){
        guard let name=event["name"] as? String,let data=event["data"] as? [String:Any] else{return}
        switch name{
        case "core-offline":offline()
        case "core-resync":
            connected=true
            if data["membership"] as? String=="lost"{forgetGroup()}
            // Events got lost. The relay sends the device list again after this.
            else if data["cause"] as? String != "reconnected",!pairingCode.isEmpty{recover()}
            refresh()
        case "transfer-v2-offers":refreshOffers()
        case "devices-updated":if let list=data["devices"] as? [[String:Any]],let id=identity?.id{peers=list.compactMap(Peer.init).filter{$0.id != id}}
        case "join-requests-changed":refreshJoinRequests()
        case "join-answered":if data["pairingCode"] as? String==joining{nextJoinCheck = .distantPast}
        case "known-devices-changed":refreshKnown()
        case "relay-usage-warning":usage=RelayUsage(data);if let usage{tell(usage.warning)}
        case "device-removed":
            if let group=data["pairingCode"] as? String,group != pairingCode{break}
            // The next command signs in again without the group.
            forgetGroup();refreshOffers()
        case "clipboard-update":
            if let text=data["text"] as? String,!text.isEmpty,text.utf8.count<=ClipboardAccess.maxPart{
                let sender=(data["from"] as? [String:Any])?["deviceName"] as? String ?? "Remote device"
                let entry=ClipEntry(parts:[ClipPart(format:"text",data:Data(text.utf8))],origin:sender)
                insert(entry);received(entry)
            }
        case "one-time-file-ready-to-send":claimed(data)
        case "clipboard-incoming":textOffer=data;textOfferEnd=Date().addingTimeInterval(120)
        default:break
        }
    }
    func respondText(_ accept:Bool){guard !busy,let id=textOffer?["clipboardTransferId"] as? String else{return}
        // The relay may already have dropped the offer. A failed answer must not leave it on the screen.
        textOffer=nil
        run{_=try await self.core.call(["op":accept ? "clipboard_accept":"clipboard_reject","offerId":id])}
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
    private func saveTransfers()throws{guard let vault else{throw LocalError.message("Transfer storage unavailable.")};try vault.save(transfers,name:"transfers")}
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
        running.remove(id);progress[id]=nil
        guard let i=transfers.firstIndex(where:{$0.id==id}) else{return}
        switch outcome{
        case .wait:resumeAt=Date().addingTimeInterval(5);return
        case .hold(let job):consent.ended(id,at:Date());transfers[i]=job;tell("\(job.title): \(job.problem ?? "")")
        case .drop(let end):
            let job=transfers.remove(at:i)
            consent.ended(id,at:Date());removeStaging(job);remember([(job,end)]);if let message=end.message{tell(message)}
        }
        do{try saveTransfers()}catch{tell(error.localizedDescription)}
    }
    private func performSend(_ job:TransferJob)async throws{
        var request:[String:Any]=["op":"send_resumable_file","transferId":job.id,"targetDeviceId":job.target,"name":job.name,"path":job.path,"route":job.route ?? "paired"]
        if let code=job.oneTimeCode{request["route"]="one-time";request["oneTimeCode"]=code}
        try await core.call(request,on:.own)
    }
    /// Returns what the user should know besides the result.
    private func performReceive(_ job:TransferJob)async throws->TransferJob.End{
        guard let raw=job.offer,let offer=try JSONSerialization.jsonObject(with:raw) as? [String:Any] else{throw LocalError.message("Invalid saved offer.")}
        // On its own thread, because a network drive can answer slowly.
        if !job.saved,!job.bundle{try await Task.detached{try FileRules.requireFolder(of:job.path)}.value}
        let receipt=try await core.call(["op":"receive_resumable_file","offer":offer,"destination":job.path],on:.own) as? [String:Any]
        if !job.saved{
            // The downloaded bundle stays until its content is in the saved history.
            let entry=try await job.bundle ? unpack(job):ClipEntry(files:[URL(fileURLWithPath:job.path)],origin:job.peer)
            try await keep(entry)
            if job.bundle{received(entry)}
            if let i=transfers.firstIndex(where:{$0.id==job.id}){transfers[i].saved=true;try saveTransfers()}
        }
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
        core.cancel(job.id)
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
        for job in gone{
            consent.ended(job.id,at:Date());removeStaging(job);guard !job.saved else{continue}
            var request:[String:Any]=["op":"discard_resumable","transferId":job.id]
            if job.direction == .receive,!job.bundle{request["destination"]=job.path}
            Task{[request] in try? await core.call(request)}
        }
        do{try saveTransfers()}catch{tell(error.localizedDescription)}
    }
    func send(_ entry:ClipEntry,to peer:Peer){
        if !entry.files.isEmpty{send(entry.files,to:peer);return}
        guard canSend else{return}
        run{
            var job=try await self.bundleJob(entry);job.target=peer.id;job.peer=peer.name;job.route=peer.route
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
                try enqueue(files.map{TransferJob(id:UUID().uuidString.lowercased(),server:server,direction:.send,path:$0.path,name:$0.lastPathComponent,target:peer.id,peer:peer.name,bundle:false,route:peer.route)})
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
    private func removeStaging(_ job:TransferJob){if job.bundle{try? FileManager.default.removeItem(at:URL(fileURLWithPath:job.path).deletingLastPathComponent())}}
    /// Work folders that no saved transfer refers to, for example after a crash.
    private func removeUnusedStaging(){
        guard let vault else{return}
        let used=Set(transfers.filter(\.bundle).map{URL(fileURLWithPath:$0.path).deletingLastPathComponent().lastPathComponent})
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
    var canShare:Bool{connected && !busy && oneTime==nil && vault != nil}
    func share(_ entry:ClipEntry){
        guard canShare else{return}
        guard entry.files.count<=1 else{tell("A one-time code can carry one file.");return}
        run{_=try await self.createShare(entry)}
    }
    private func createShare(_ entry:ClipEntry)async throws->OneTimeShare{
        let job=if let file=entry.files.first{
            TransferJob(id:UUID().uuidString.lowercased(),server:activeServer,direction:.send,path:file.path,name:file.lastPathComponent,bundle:false)
        }else{try await bundleJob(entry)}
        do{
            let size=try FileRules.check(URL(fileURLWithPath:job.path))
            guard let v=try await core.call(["op":"create_one_time_file","name":job.name,"fileSize":size]) as? [String:Any],let code=v["code"] as? String else{throw LocalError.message("Missing one-time code.")}
            let seconds=(v["validitySeconds"] as? NSNumber)?.doubleValue ?? 60
            let share=OneTimeShare(code:code,expires:Date().addingTimeInterval(seconds),title:entry.title,job:job)
            oneTime=share;return share
        }catch{removeStaging(job);throw error}
    }
    /// The relay keeps the code until it expires, but nothing is sent after this.
    func cancelShare(){endShare()}
    private func endShare(){if let share=oneTime{removeStaging(share.job)};oneTime=nil}
    /// Another device entered the code: the content becomes a normal transfer.
    private func claimed(_ data:[String:Any]){
        guard let share=oneTime,data["code"] as? String==share.code,let receiver=data["receiverDeviceId"] as? String else{return}
        var job=share.job;job.target=receiver;job.peer=data["receiverDeviceName"] as? String ?? "the other device";job.oneTimeCode=share.code
        // After a failure the code stays, and the next check tries again.
        do{try enqueue([job]);oneTime=nil}catch{tell(error.localizedDescription)}
    }
    /// Finds a claim whose event got lost, and ends the code after its time.
    private func checkShare(){
        guard let share=oneTime,!checkingShare else{return}
        checkingShare=true;nextShareCheck=Date().addingTimeInterval(5)
        Task{@MainActor in defer{checkingShare=false}
            let state=try? await core.call(["op":"one_time_status","code":share.code]) as? [String:Any]
            guard oneTime?.code==share.code else{return}
            if let state,state["receiverDeviceId"] is String{claimed(state)}
            else if connected,Date()>share.expires{endShare();tell("The one-time code expired.")}
        }
    }
    func claimCode(){
        let code=OneTimeShare.normalize(codeInput);guard connected,!busy,code.count==OneTimeShare.codeLength else{return}
        run{
            guard let v=try await self.core.call(["op":"claim_one_time_transfer","code":code]) as? [String:Any] else{throw LocalError.message("Invalid claim response.")}
            if let id=v["creatorDeviceId"] as? String{self.consent.codeEntered(from:id,at:Date());self.refreshOffers()}
            self.codeInput=""
        }
    }

    // MARK: Receiving
    func chooseReceiveFolder(){
        let panel=NSOpenPanel();panel.canChooseFiles=false;panel.canChooseDirectories=true;panel.canCreateDirectories=true;panel.directoryURL=receiveFolder
        NSApp.activate(ignoringOtherApps:true)
        if panel.runModal() == .OK,let url=panel.url{receiveFolder=url;UserDefaults.standard.set(url.path,forKey:"sendcopy.receiveFolder")}
    }
    func reject(_ offer:Incoming){
        offers.removeAll{$0.id==offer.id}
        Task{@MainActor in do{try await core.call(["op":"reject_resumable","transferId":offer.id])}catch{tell(error.localizedDescription);refreshOffers()}}
    }
    /// `all` also accepts further files from this sender while they keep arriving.
    func accept(_ offer:Incoming,all:Bool=false){
        guard let vault else{return}
        do{
            // Names of running downloads are not on disk yet.
            let taken=Set(transfers.filter{$0.direction == .receive}.map(\.path))
            let path=offer.bundle ? try vault.workdir(offer.id).appendingPathComponent("received.scclip"):FileRules.destination(for:offer.name,in:receiveFolder,taken:taken)
            try enqueue([TransferJob(id:offer.id,server:activeServer,direction:.receive,path:path.path,name:offer.name,target:offer.senderId,peer:offer.sender,bundle:offer.bundle,offer:try JSONSerialization.data(withJSONObject:offer.raw))])
            if all{consent.receiveAll(offer)}
            offers.removeAll{$0.id==offer.id}
        }catch{consent.ended(offer.id,at:Date());tell(error.localizedDescription)}
    }

    #if !SENDCOPY_STORE
    // MARK: AI agents
    func addAgentFolders(){
        let panel=NSOpenPanel();panel.canChooseFiles=false;panel.canChooseDirectories=true;panel.allowsMultipleSelection=true;panel.prompt="Allow"
        NSApp.activate(ignoringOtherApps:true)
        if panel.runModal() == .OK{agentFolders += panel.urls.map(\.path).filter{!agentFolders.contains($0)}}
    }
    func removeAgentFolder(_ folder:String){agentFolders.removeAll{$0==folder}}
    private func serveAgents(){
        agents?.stop();agents=nil
        guard agentsAllowed,let vault else{return}
        let server=AgentServer(path:vault.root.appendingPathComponent("agents.sock").path){[weak self] request in
            guard let self else{throw LocalError.message("SendCopy is closing.")}
            return try await self.answer(agent:request)
        }
        do{try server.start();agents=server}catch{tell(error.localizedDescription)}
    }
    /// What an agent can ask for. The questions are in `native/mcp/src/tools.rs`.
    private func answer(agent request:[String:Any])async throws->Any{
        func value(_ key:String)throws->String{
            guard let text=request[key] as? String,!text.isEmpty else{throw LocalError.message("Missing \(key).")}
            return text
        }
        // The user can turn it off while a question is on its way.
        guard agentsAllowed else{throw LocalError.message("The user does not let AI agents send with SendCopy.")}
        let op=request["op"] as? String
        if op=="transfer"{return try agentTransfer(value("id"))}
        guard connected else{throw LocalError.message("SendCopy is offline. The user can connect it in its settings.")}
        guard !pairingCode.isEmpty else{throw LocalError.message("This Mac is in no group of SendCopy. The user can join one under Devices.")}
        switch op{
        case "devices":return peers.map{["id":$0.id,"name":$0.name,"platform":$0.platform,"online":$0.online]}
        case "send_text":
            let text=try value("text")
            if request["device"] is String{try await core.call(["op":"send_text","targetDeviceId":value("device"),"text":text])}
            else{try await core.call(["op":"send_text_to_group","text":text])}
            return NSNull()
        case "create_code":
            let text=try value("text")
            guard canShare else{throw LocalError.message("SendCopy shows another one-time code or is busy. Try again in a minute.")}
            busy=true;defer{busy=false}
            let share=try await createShare(ClipEntry(parts:[ClipPart(format:"text",data:Data(text.utf8))]))
            return ["code":share.code,"seconds":max(0,Int(share.expires.timeIntervalSinceNow.rounded()))]
        case "send_file":
            let path=try value("path"),device=try value("device"),folders=agentFolders
            guard !folders.isEmpty else{throw LocalError.message("The user has not allowed a folder for files yet. They can add one in the settings of SendCopy, under AI agents.")}
            guard canSend,let peer=peers.first(where:{$0.id==device && $0.online}) else{throw LocalError.message("The device is offline.")}
            // On its own thread, because a network drive can answer slowly.
            let file=try await Task.detached{let file=try AgentFiles.allowed(path,in:folders);_=try FileRules.check(file);return file}.value
            let job=TransferJob(id:UUID().uuidString.lowercased(),server:activeServer,direction:.send,path:file.path,name:file.lastPathComponent,target:peer.id,peer:peer.name,bundle:false,route:peer.route)
            try enqueue([job]);return try agentTransfer(job.id)
        default:throw LocalError.message("This version of SendCopy does not know this question.")
        }
    }
    private func agentTransfer(_ id:String)throws->[String:Any]{
        func answer(_ title:String,_ device:String,_ state:String,_ percent:Int?,_ note:String?)->[String:Any]{
            ["id":id,"title":title,"device":device,"state":state,"percent":percent ?? NSNull(),"note":note ?? NSNull()]
        }
        if let job=transfers.first(where:{$0.id==id && $0.direction == .send}){
            let now=core.progress()[id]
            return answer(job.title,job.peer,job.problem==nil ? "running":"stopped",Int((now?.share ?? 0)*100),job.problem ?? now?.waitingFor)
        }
        guard let past=recentTransfers.first(where:{$0.id==id && $0.direction == .send}) else{throw LocalError.message("SendCopy does not know this transfer any more.")}
        return answer(past.title,past.peer,past.result.rawValue,nil,past.note)
    }
    #endif
}
