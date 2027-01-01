import AppKit
import Carbon
import CryptoKit
struct TestFailure:Error{}
func check(_ v:@autoclosure ()->Bool,_ note:String)throws{if !v(){FileHandle.standardError.write(Data("FAIL: \(note)\n".utf8));throw TestFailure()}}
@main
struct Smoke{
    static func main()async throws{
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer{try? FileManager.default.removeItem(at:root)}
        let vault=try Vault(root:root,key:SymmetricKey(size:.bits256));var history=ClipHistory()
        let text=Data("private clipboard ✓".utf8)
        let a=ClipEntry(parts:[ClipPart(format:"text",data:text)])
        history.insert(a);history.insert(ClipEntry(parts:a.parts));try check(history.entries.count==1,"deduplication")
        try vault.save(history,name:"history")
        let encrypted=try Data(contentsOf:root.appendingPathComponent("history.enc"))
        try check(encrypted.range(of:text)==nil,"plaintext not on disk")
        let loaded=try vault.load(ClipHistory.self,name:"history")
        try check(loaded?.entries==history.entries,"history round trip")
        let src=root.appendingPathComponent("source"),bundle=root.appendingPathComponent("bundle"),out=root.appendingPathComponent("out")
        try text.write(to:src);try FileManager.default.createDirectory(at:out,withIntermediateDirectories:false)
        let driver=CoreDriver()
        try await agents(root)
        _=try await driver.call(["op":"pack_clipboard_bundle","parts":[["format":"text","path":src.path]],"destination":bundle.path])
        let v=try await driver.call(["op":"unpack_clipboard_bundle","path":bundle.path,"directory":out.path]) as? [[String:Any]]
        try check(v?.first?["format"] as? String=="text","native Rust bundle FFI")
        var ends:[Int32]=[0,0];try check(pipe(&ends)==0,"pipe");Darwin.close(ends[0])
        try check(Darwin.write(ends[1],"a",1) == -1 && errno==EPIPE,"a closed connection does not end the app");Darwin.close(ends[1])
        // Overlapping commands on their own threads all answer.
        try await withThrowingTaskGroup(of:Void.self){group in
            for _ in 0..<50{group.addTask{try await driver.call(["op":"lan_addresses"],on:.own)}}
            try await group.waitForAll()
        }
        let result=try Data(contentsOf:out.appendingPathComponent("text"))
        try check(result==text,"clipboard bundle content")
        do{_=try await driver.call(["op":"unpack_clipboard_bundle","path":bundle.path,"directory":out.path]);throw TestFailure()}catch let error as CoreFailure{try check(error.code=="io","no overwrite")}
        try check(PanelKey(keyCode:UInt16(kVK_Return),modifiers:[]) == .paste,"return pastes")
        try check(PanelKey(keyCode:UInt16(kVK_Return),modifiers:.shift) == .pastePlain,"shift-return pastes plain text")
        try check(PanelKey(keyCode:UInt16(kVK_DownArrow),modifiers:[.function,.numericPad]) == .down,"arrow flags ignored")
        try check(PanelKey(keyCode:UInt16(kVK_ANSI_9),modifiers:.command) == .quick(8),"command-digit")
        try check(PanelKey(keyCode:UInt16(kVK_ForwardDelete),modifiers:.function) == .delete(forward:true) && PanelKey(keyCode:UInt16(kVK_Delete),modifiers:.command) == .delete(forward:false) && PanelKey(keyCode:UInt16(kVK_Delete),modifiers:[]) == nil,"delete keys")
        try check(PanelKey(keyCode:UInt16(kVK_ANSI_1),modifiers:[]) == nil && PanelKey(keyCode:UInt16(kVK_ANSI_V),modifiers:.command) == nil,"typing reaches the search field")
        let rich=ClipEntry(parts:[ClipPart(format:"text",data:text),ClipPart(format:"html",data:Data("<b>x</b>".utf8))])
        let board=NSPasteboard(name:.init("sendcopy.smoke."+UUID().uuidString));defer{board.releaseGlobally()}
        ClipboardAccess.writePrivate("one-two-three-four",to:board);try check(board.string(forType:.string)=="one-two-three-four" && ClipboardAccess.capture(board)==nil,"pairing code stays out of the history")
        try check(ClipboardAccess.restore(rich.plain!,to:board) && board.string(forType:.string)=="private clipboard ✓" && board.string(forType:.html)==nil,"plain paste drops formatting")
        try check(ClipEntry(parts:[ClipPart(format:"png",data:text)]).plain==nil,"image has no plain text")
        let vKey=UInt16(kVK_ANSI_V)
        try check(!Shortcut(keyCode:vKey,modifiers:.command).isUsable && !Shortcut(keyCode:vKey,modifiers:[]).isUsable && !Shortcut(keyCode:vKey,modifiers:[.shift,.option]).isUsable,"shortcut must not block typing or ⌘V")
        try check(Shortcut(keyCode:vKey,modifiers:[.command,.shift]).isUsable && Shortcut(keyCode:UInt16(kVK_F5),modifiers:[]).isUsable,"usable shortcuts")
        let suite="sendcopy.smoke."+UUID().uuidString,defaults=UserDefaults(suiteName:suite)!;defer{defaults.removePersistentDomain(forName:suite)}
        try check(Shortcut.load(defaults)==Shortcut.standard && Shortcut.standard.isUsable && Shortcut.standard.modifiers.contains(.control),"default shortcut")
        let custom=Shortcut(keyCode:UInt16(kVK_Space),modifiers:[.control,.option,.function]);custom.save(defaults)
        try check(Shortcut.load(defaults)==custom && custom.label=="⌃⌥Space" && custom.carbonModifiers==UInt32(controlKey|optionKey),"shortcut round trip")
        Shortcut(keyCode:vKey,modifiers:.command).save(defaults);try check(Shortcut.load(defaults)==Shortcut.standard,"unusable saved shortcut ignored")
        let store=HistoryStore(vault:vault),entryFiles={(try? FileManager.default.contentsOfDirectory(atPath:root.appendingPathComponent("entries").path).count) ?? 0}
        let migrated=try store.load();try check(migrated.entries==history.entries && entryFiles()==1,"single-file history migrated")
        try check(!FileManager.default.fileExists(atPath:root.appendingPathComponent("history.enc").path),"old history removed after migration")
        history.insert(rich);try store.save(history)
        let reopened=try HistoryStore(vault:vault).load()
        try check(reopened.entries==history.entries && reopened.entries.first?.title=="private clipboard ✓","entry files keep order and content")
        for file in try FileManager.default.contentsOfDirectory(at:root.appendingPathComponent("entries"),includingPropertiesForKeys:nil){let raw=try Data(contentsOf:file);try check(raw.range(of:text)==nil,"entry files encrypted")}
        history.remove(history.entries.last!.id);try store.save(history);try check(entryFiles()==1,"deleted entry removed from disk")
        history.clear();try store.save(history);try check(entryFiles()==0,"clear removes every entry file")
        let long=ClipEntry(parts:[ClipPart(format:"text",data:Data(("\n  "+String(repeating:"ğ",count:9000)).utf8))])
        try check(long.title.count==180 && long.title.first=="ğ" && !long.searchText.contains("\u{FFFD}"),"long text preview")
        try await MainActor.run{
            let browser=HistoryBrowser();browser.update(ClipHistory(entries:[rich,a]));browser.move(1);try check(browser.selected?.id==a.id,"move selection")
            browser.move(5);try check(browser.selected?.id==a.id,"selection stops at the end");browser.filter="Rich text";try check(browser.shown.map(\.id)==[rich.id],"filter")
            browser.search="nothing";try check(browser.selected==nil,"search");browser.reset();try check(browser.selected?.id==rich.id,"reset")
            let items=["1","2","3"].map{ClipEntry(parts:[ClipPart(format:"text",data:Data($0.utf8))])}
            browser.update(ClipHistory(entries:items));browser.selection=items[1].id;browser.update(ClipHistory(entries:[items[0],items[2]]));try check(browser.selected?.id==items[2].id,"after a deletion the next item is selected")
            browser.update(ClipHistory(entries:[items[0]]));try check(browser.selected?.id==items[0].id,"after the deletion of the last item the one before it is selected")
        }
        try check(Meeting.digits(" 123-456 7")=="123456" && Meeting.digits("12a")=="12" && Meeting.spaced("123456")=="123 456","a number and a code can have a space")
        try Data("x".utf8).write(to:root.appendingPathComponent("a.txt"))
        try check(FileRules.destination(for:"../../a.txt",in:root).path==root.appendingPathComponent("a 2.txt").path,"received name stays in folder and does not overwrite")
        try check(FileRules.destination(for:"..",in:root).lastPathComponent=="Received file" && FileRules.destination(for:".zshrc",in:root).lastPathComponent=="zshrc","unsafe received names")
        try check(FileRules.destination(for:"invoice\u{202E}fdp.app\n",in:root).lastPathComponent=="invoicefdp.app" && FileRules.destination(for:"aile 👨‍👩‍👧.jpg",in:root).lastPathComponent=="aile 👨‍👩‍👧.jpg","a received name shows its real type")
        do{_=try FileRules.check(root);throw TestFailure()}catch is LocalError{}
        try check(FileRules.destination(for:"b.txt",in:root,taken:[root.appendingPathComponent("b.txt").path]).lastPathComponent=="b 2.txt","name of a running download is taken")
        func job(_ id:String,_ direction:TransferJob.Direction,to target:String)->TransferJob{TransferJob(id:id,server:"s",direction:direction,path:root.appendingPathComponent("a.txt").path,name:"a.txt",target:target,peer:"Peer",bundle:false)}
        func failure(_ code:String,_ reason:String?=nil)->CoreFailure{CoreFailure(code:code,message:"why",reason:reason)}
        var jobs=[job("1",.send,to:"x"),job("2",.send,to:"x"),job("3",.send,to:"y"),job("4",.receive,to:"x"),job("5",.receive,to:"x")]
        try check(jobs.startable(running:[],server:"s").map(\.id)==["1","3","4","5"],"one file per receiver, others at once")
        try check(jobs.startable(running:["1","4"],server:"s").map(\.id)==["3","5"],"running transfers are not started again")
        jobs[0]=jobs[0].held("stopped")
        try check(jobs.startable(running:[],server:"s").map(\.id)==["2","3","4","5"] && jobs.startable(running:[],server:"other").isEmpty,"a stopped transfer does not block the queue")
        try check(jobs[1].outcome(of:failure("disconnected")) == .wait && jobs[1].outcome(of:failure("retry_later","rate_limited")) == .wait,"connection trouble continues without the user")
        guard case .hold(let reissued)=jobs[1].outcome(of:failure("rejected","declined")) else{throw TestFailure()}
        try check(reissued.id != "2" && reissued.problem=="why" && reissued.path==jobs[1].path,"a closed offer is retried under a new ID")
        var agentJob=jobs[1];agentJob.agentID=agentJob.id
        guard case .hold(let retry)=agentJob.outcome(of:failure("rejected","declined")) else{throw TestFailure()}
        let restoredJob=try JSONDecoder().decode(TransferJob.self,from:JSONEncoder().encode(retry))
        let past=PastTransfer(restoredJob,.init(),at:Date())
        try check(restoredJob.id != "2" && restoredJob.agentID=="2" && restoredJob.isStaged && past.agentID=="2","the agent can follow a retry through restart and completion")
        var shared=jobs[1];shared.isOneTime=true
        func failed(_ note:String,_ message:String)->TransferJob.Outcome{.drop(TransferJob.End(result:.failed,note:note,message:message))}
        try check(shared.outcome(of:failure("rejected","declined")) == failed("why Create a new code to send it again.","a.txt: why Create a new code to send it again.") && shared.outcome(of:failure("rejected","removed")) == shared.outcome(of:failure("rejected","declined")) && shared.outcome(of:failure("disconnected")) == .wait,"a used code cannot be tried again")
        let copied=NSPasteboard.withUniqueName();defer{copied.releaseGlobally()}
        for (count,isKept) in [(100,true),(101,false)]{
            copied.clearContents();copied.writeObjects((0..<count).map{root.appendingPathComponent("\($0).txt") as NSURL})
            let read=ClipboardAccess.read(copied)
            try check(read?.files.count==(isKept ? count:0) && read?.hasTooManyFiles == !isKept,"an item holds all copied files or none")
        }
        var arrived=jobs[3];arrived.saved=true
        try check(arrived.outcome(of:failure("rejected","unavailable")) == .drop(TransferJob.End(result:.done,note:"Peer may not know that it arrived.",message:"a.txt saved. Peer may not know that it arrived.")) && arrived.outcome(of:failure("disconnected")) == .wait,"saved content always ends as saved")
        for error in [failure("integrity"),failure("rejected","conflict")]{
            guard case .hold(let changed)=jobs[1].outcome(of:error) else{throw TestFailure()}
            try check(changed.id != "2" && changed.path==jobs[1].path && changed.problem=="a.txt has changed since the transfer started. Retry sends the new version.","a changed file is sent under a new ID")
            let new="a.txt has changed since the transfer started. Create a new code to send it again."
            try check(shared.outcome(of:error) == failed(new,new),"a changed file needs a new code")
            guard case .hold(let damaged)=jobs[3].outcome(of:error) else{throw TestFailure()}
            try check(damaged.id=="4","a received transfer keeps its ID")
        }
        try FileRules.requireFolder(of:jobs[3].path)
        do{try FileRules.requireFolder(of:root.appendingPathComponent("missing/a.txt").path);throw TestFailure()}catch is LocalError{}
        guard case .hold(let direct)=jobs[1].outcome(of:failure("rejected","too_large")),direct.id==jobs[1].id,direct.problem=="why" else{throw TestFailure()}
        let usage=RelayUsage(["groupBytes":1_288_490_189,"groupLimit":5_368_709_120,"resetsAt":1_800_144_000_000.0])
        try check(usage?.group.replacingOccurrences(of:",",with:".")=="1.2 GB of 5 GB" && usage?.reset=="January 17" && abs((usage?.share ?? 0)-0.24)<0.001,"relay traffic is readable")
        try check(RelayUsage(["groupBytes":5,"resetsAt":1.0])==nil,"a relay without limits shows no traffic")
        guard case .hold(let same)=jobs[1].outcome(of:failure("delivery_unknown")) else{throw TestFailure()}
        try check(same.id=="2" && same.problem != nil,"an uncertain transfer keeps its ID")
        try check(jobs[3].outcome(of:failure("rejected","peer_cancelled")) == failed("why","a.txt: why") && jobs[1].outcome(of:failure("rejected","cancelled")) == .drop(TransferJob.End(result:.cancelled,message:"a.txt: transfer cancelled.")),"ended transfers leave the list")
        try check(jobs[1].discarded == TransferJob.End(result:.cancelled) && same.discarded == TransferJob.End(result:.failed,note:"No answer from Peer.") && arrived.discarded.result == .done && arrived.held("why").discarded.note=="Peer may not know that it arrived.","a discarded transfer ends as cancelled, failed or saved")
        let failedEnd=TransferJob.End(result:.failed,note:"why");var recent:[PastTransfer]=[]
        for number in 0..<60{recent.add(PastTransfer(job("\(number)",.send,to:"x"),TransferJob.End(),at:Date(timeIntervalSinceReferenceDate:Double(number))))}
        try check(recent.count==50 && recent.first?.id=="59" && recent.last?.id=="10","only the newest transfers are kept")
        recent.add(PastTransfer(jobs[3],failedEnd,at:Date(timeIntervalSinceReferenceDate:60)))
        try vault.save(recent,name:"recent-transfers")
        let restored=try vault.load([PastTransfer].self,name:"recent-transfers"),stored=try Data(contentsOf:vault.root.appendingPathComponent("recent-transfers.enc"))
        try check(restored==recent && recent[0].direction == .receive && recent[0].title=="a.txt" && recent[0].peer=="Peer" && recent[0].note=="why","recent transfers survive a restart")
        try check(stored.range(of:Data("a.txt".utf8)) == nil,"recent transfers are encrypted")
        guard case .hold(let renamed)=jobs[3].outcome(of:failure("rejected","destination_exists")) else{throw TestFailure()}
        try check(renamed.id=="4" && renamed.path.hasSuffix("a 2.txt"),"a taken name gets a new one")
        func offer(_ id:Int,from sender:String="x",content:String="file",needsApproval:Bool=true)->Incoming{
            Incoming(["transferId":"00000000-0000-4000-8000-00000000000\(id)","fileName":"a.txt","fileSize":1,"senderDeviceId":sender,"content":content,"needsApproval":needsApproval])!
        }
        let start=Date();func later(_ seconds:Double)->Date{start.addingTimeInterval(seconds)}
        var consent=ReceiveConsent()
        try check(!consent.covers(offer(1),at:start) && Incoming(["transferId":UUID().uuidString,"fileName":"a","fileSize":1])?.needsApproval==true,"nothing is received without an answer")
        try check(consent.covers(offer(9,needsApproval:false),at:start) && consent.covers(offer(9,content:"clipboard",needsApproval:false),at:start),"the core knows whose content needs no question")
        consent.receiveAll(offer(1))
        try check(consent.covers(offer(2),at:later(3600)),"receive all lasts while a large file arrives")
        try check(!consent.covers(offer(3,from:"y"),at:start) && !consent.covers(offer(3,content:"clipboard"),at:start),"receive all covers files of one sender")
        consent.ended(offer(1).id,at:later(3600));consent.ended(offer(2).id,at:later(3600))
        try check(consent.covers(offer(3),at:later(3719)),"next file within the pause");consent.ended(offer(3).id,at:later(3719))
        try check(!consent.covers(offer(4),at:later(3839)),"receive all ends after the pause")
        consent.ended(offer(4).id,at:later(7200))
        try check(!consent.covers(offer(5),at:later(7201)),"a file accepted alone does not renew receive all")
        consent.receiveAll(offer(1));consent.withdraw()
        try check(!consent.covers(offer(2),at:start),"disconnecting ends every permission")
        try meetings()
        try vault.save(jobs,name:"transfers");let savedJobs=try vault.load([TransferJob].self,name:"transfers");try check(savedJobs==jobs,"transfers saved")
        func clip(_ s:String)->ClipEntry{ClipEntry(parts:[ClipPart(format:"text",data:Data(s.utf8))])}
        var groupText=GroupText()
        try check(groupText.next(clip("a"))=="a" && groupText.next(clip("a"))==nil,"the group gets a text once")
        groupText.received(clip("b"));try check(groupText.next(clip("b"))==nil && groupText.next(clip("a"))=="a","a received text is not sent back")
        try check(groupText.next(clip(String(repeating:"x",count:GroupText.maxBytes)))==nil && groupText.next(ClipEntry(files:[root]))==nil && groupText.next(ClipEntry(parts:[ClipPart(format:"text",data:Data("c".utf8)),ClipPart(format:"png",data:Data([1]))]))==nil,"only text that fits is sent")
        try check(groupText.next(clip("b"),isRemote:true)==nil && groupText.next(clip("e"),isRemote:true)=="e","an older text of the group does not come back through Universal Clipboard")
        try check(groupText.next(clip("b"))=="b","the user can copy an older text again")
        groupText.failed("b");try check(groupText.next(clip("b"))=="b","a text that did not arrive can be sent again")
        var words=PairingWords()
        try check(words.enter("Riv",at:0)==nil && words.enter("River ",at:0)==1 && words.enter("stone-c",at:1)==2 && words.words==["river","stone","c",""] && !words.isComplete,"each word gets its own box")
        try check(words.enter(" cloud-lamp-river-stone\n",at:2)==3 && words.code=="cloud-lamp-river-stone" && words.isComplete,"a pasted code fills all boxes")
        try check(words.enter("",at:3)==nil && !words.isComplete && words.enter("a b c",at:3)==3 && words.words[3]=="a","a box can be emptied, and words that do not fit are left out")
        let device=KnownDevice(["deviceId":"d","deviceName":"D","platform":"ios","isConnected":true,"rule":"deny"])!
        try check(device.rule == .deny && device.state=="ios" && KnownDevice(["deviceId":"d","rule":"ask"])!.state.contains("has not saved this Mac") && KnownDevice(["deviceId":"d","rule":"new"])==nil,"saved devices")
        let group=DeviceGroup(["pairingCode":"a-b-c-d","isStopped":false,"members":[["deviceId":"p","deviceName":"Phone","platform":"android","isConnected":true,"sendsCodes":true]]])!
        try check(group.code=="a-b-c-d" && group.problem==nil && group.members[0].isPhone && group.members[0].sendsCodes && DeviceGroup(nil)==nil,"group")
        try check(DeviceGroup(["isStopped":true])?.isChecking==true && DeviceGroup(["isStopped":true])?.problem==nil && DeviceGroup(["warning":["deviceName":"PC"]])?.problem?.hasPrefix("PC knows a different version")==true && DeviceGroup(["warning":[String:Any]()])?.problem?.hasPrefix("The devices of this group do not agree")==true,"a group that does not send says why")
        func answer(_ state:String)->String?{SentText(["deviceId":"p","state":state])?.problem("Phone")}
        try check(answer("received")==nil && answer("unconfirmed")=="Phone may not have received the text." && answer("waiting")=="Phone has to accept the text." && SentText(["deviceId":"p","state":"new"])==nil,"what became of a text")
        let code=ReceivedCode(["code":"482913","source":"Banka","app":"Messages","deviceName":"Pixel"])!
        try check(code.notice=="482913 from Banka is on the clipboard. (Pixel)" && ReceivedCode(["code":"1234","source":"","app":"Messages"])?.source=="Messages" && ReceivedCode(["code":""])==nil,"verification code")
        ClipboardAccess.writePrivate(code.code,to:copied,onlyHere:true)
        try check(copied.string(forType:.string)=="482913" && ClipboardAccess.read(copied)==nil,"a verification code stays out of every history")
        var pinned=ClipHistory(entries:["a","b","c"].map(clip));let first=pinned.entries[0].id
        pinned.pin(first,slot:0);for i in 0..<12{pinned.insert(clip("new \(i)"))}
        var view=pinned.numbered(pinned.entries)
        try check(view.rows[0].id==first && view.slots[first]==0 && view.rows[1].title=="new 11" && view.slots[view.rows[1].id]==1 && view.slots.count==9,"pinned item keeps ⌘1")
        view=pinned.numbered(pinned.entries.filter{$0.title=="new 3"});try check(view.slots.values.first==1,"a filter does not give away a pinned slot")
        pinned.insert(clip("a"));let again=pinned.entries[0].id;try check(again != first && pinned.slot(of:again)==0,"copying a pinned item again keeps the pin")
        for i in 0..<600{pinned.insert(clip("fill \(i)"))};try check(pinned.entries.count==501 && pinned.entries.contains{$0.id==again},"limit never removes pinned items")
        try store.save(pinned);let withPins=try HistoryStore(vault:vault).load();try check(withPins==pinned,"pins saved")
        pinned.clear();try check(pinned.entries.map(\.id)==[again],"clear keeps pinned items")
        pinned.unpin(again);pinned.clear();try check(pinned.entries.isEmpty && pinned.pins.isEmpty,"unpin")
        let oldHistory=try JSONDecoder().decode(ClipHistory.self,from:Data(#"{"entries":[]}"#.utf8));try check(oldHistory.pins.isEmpty,"history without pins")
        var full=ClipHistory();let block=ClipHistory.maxBytes/4
        for i in 0..<5{let big=ClipEntry(parts:[ClipPart(format:"text",data:Data(repeating:UInt8(65+i),count:block))]);full.insert(big);full.pin(big.id)}
        full.insert(clip("new"));try check(full.entries.count==6 && full.entries.first?.title=="new","full pins do not push out a new item")
        full.insert(clip("newer"));try check(full.entries.count==7,"unpinned items keep their own limit")
        let picture=ClipEntry(parts:[ClipPart(format:"png",data:Data([1,2,3]))]);var pictures=ClipHistory(entries:[picture,clip("plain")])
        try check(picture.needsReading && !clip("plain").needsReading,"only pictures are read")
        pictures.setPictureText("Fatura No 4711",of:picture.id);let pictureStore=HistoryStore(vault:vault);_=try pictureStore.load();try pictureStore.save(pictures)
        let withText=try HistoryStore(vault:vault).load();try check(withText==pictures && withText.entries[0].pictureText=="Fatura No 4711","picture text saved")
        try await MainActor.run{let browser=HistoryBrowser();browser.update(withText);browser.search="fatura";try check(browser.shown.map(\.id)==[picture.id],"picture found by its text")}
        let samePicture=ClipEntry(parts:picture.parts);pictures.insert(samePicture);try check(pictures.entries.count==2 && pictures.entries[0].id==samePicture.id && !pictures.entries[0].needsReading,"same picture is not read again")
        try check(PictureText.languages(["en-US","zh-Hans","zh-Hant","tr-TR"],for:["tr-TR","zh-Hant-TW","en-GB","xx"])==["tr-TR","zh-Hant","en-US"],"languages of the user")
        try check(PictureText.read(Data([1,2,3]))=="","damaged picture has no text")
        try check(PictureText.starts(1280)==[0] && PictureText.starts(1290)==[0,10] && PictureText.starts(3520)==[0,1120,2240],"parts of a large picture")
        var damaged=ClipHistory(entries:["one","two"].map(clip));let damagedStore=HistoryStore(vault:vault);_=try damagedStore.load();try damagedStore.save(damaged)
        let lost=root.appendingPathComponent("entries/\(damaged.entries[0].id.uuidString).enc");try Data("broken".utf8).write(to:lost)
        let recovering=HistoryStore(vault:vault);damaged=try recovering.load();damaged.insert(clip("three"));try recovering.save(damaged)
        try check(recovering.unreadable.count==1 && damaged.entries.map(\.title)==["three","two"] && FileManager.default.fileExists(atPath:lost.path),"unreadable entry survives the next save")
        let reloaded=HistoryStore(vault:vault);let kept=try reloaded.load();try check(reloaded.unreadable.count==1 && kept==damaged,"unreadable entry stays known")
        reloaded.forgetUnreadable();try reloaded.save(ClipHistory());try check(entryFiles()==0,"clear also removes unreadable entries")
        let ages=[59.0,60,348,3600,86_399,86_400,200_000].map{a.age(at:a.created.addingTimeInterval($0))}
        try check(ages==["now","1 min","5 min","1 hr","23 hr","1 day","2 days"],"age without seconds")
        try check(PanelKey(keyCode:UInt16(kVK_Tab),modifiers:[]) == .preview,"tab previews")
        var dated=ClipHistory(entries:["old","kept"].map(clip));dated.pin(dated.entries[1].id);dated.insert(clip("x"))
        let unchanged=dated.removeOlder(than:Date().addingTimeInterval(-60)),changed=dated.removeOlder(than:Date().addingTimeInterval(60))
        try check(!unchanged && changed && dated.entries.map(\.title)==["kept"],"age limit keeps pinned items")
        try checkUpdates(root)
        print("Default shortcut on this layout: \(Shortcut.standard.label), key \(Shortcut.standard.keyCode)")
        print("Native macOS model, encrypted history and bundle ABI smoke passed.")
    }
    /// What the user has to do in each stage.
    static func meetings()throws{
        func stage(_ stage:String,_ purpose:String="join",_ role:String="guest",more:[String:Any]=[:])->Meeting?{Meeting(["stage":stage,"purpose":purpose,"role":role].merging(more){$1})}
        try check(stage("waiting")?.detail?.hasPrefix("Open the request")==true && stage("waiting","transfer")?.title=="Connecting to the other device…" && stage("waiting")?.needsUser==false,"waiting")
        let shown=stage("show-number",more:["number":"012345"])
        try check(shown?.step == .showNumber("012345") && shown?.title=="012 345" && shown?.needsUser==true,"the guest shows the number")
        let asked=stage("enter-number","join","host",more:["deviceName":"Phone"])
        try check(asked?.title=="Type the number that Phone shows" && asked?.canCancel==true,"the host asks for it")
        var accepted=stage("finishing","join","host"),scanned=accepted,joined=stage("finishing")
        accepted?.follow(asked);scanned?.follow(nil);joined?.follow(stage("confirm"))
        try check(accepted?.title=="The number is right. Confirm it on the other device now." && accepted?.canCancel==true,"the other device confirms")
        try check(scanned?.title=="Connecting the devices…" && joined?.title=="Connecting the devices…" && joined?.canCancel==false,"a scanned code needs no number")
        var again=accepted;again?.follow(accepted);try check(again==accepted,"reading the same stage again changes nothing")
        try check(["done","failed","new"].allSatisfy{stage($0)==nil},"a meeting that is over")
        try check(Newcomer(["deviceId":"p","deviceName":"Phone"])?.addedBy==nil && Newcomer(["deviceId":"p","addedBy":"PC"])?.addedBy=="PC","who added a device")
    }
    static func checkUpdates(_ root:URL)throws{
        let order=["1.0.0","1.0.1","1.2","1.10.0","2"].compactMap(AppVersion.init)
        try check(order.count==5 && order==order.shuffled().sorted(),"versions compare by number")
        try check(AppVersion("v1.2")==AppVersion("1.2.0") && AppVersion("1.0.0-beta")==nil && AppVersion("1..0")==nil && AppVersion("")==nil && AppVersion("1.-2")==nil,"version text")
        let sum=String(repeating:"ab",count:32),name="SendCopy-1.1.0-macos-\(Release.architecture).dmg"
        func answer(tag:String="v1.1.0",name:String=name,digest:String="sha256:"+String(repeating:"AB",count:32),link:String="https://example.com/a.dmg",prerelease:Bool=false)throws->Release?{
            try Release.read(JSONSerialization.data(withJSONObject:["tag_name":tag,"draft":false,"prerelease":prerelease,"html_url":"https://example.com/r","assets":[
                ["name":"SendCopy-1.1.0-android.apk","size":1,"digest":"sha256:"+sum,"browser_download_url":"https://example.com/a.apk"],
                ["name":name,"size":7,"digest":digest,"browser_download_url":link]]]))
        }
        let release=try answer()
        try check(release?.version==AppVersion("1.1.0") && release?.image.lastPathComponent=="a.dmg" && release?.size==7 && release?.checksum==sum,"release for this Mac")
        let others=try [answer(tag:"nightly"),answer(name:"SendCopy-1.1.0-macos-other.dmg"),answer(digest:"sha256:12"),answer(link:"http://example.com/a.dmg"),answer(prerelease:true)]
        try check(others.allSatisfy{$0==nil},"release that is not for this Mac")
        var problem:UpdateProblem?;do{_=try Release.read(Data("{}".utf8))}catch{problem=error as? UpdateProblem}
        try check(problem == .unreadable,"unreadable release")
        let folder=root.appendingPathComponent("update"),old=folder.appendingPathComponent("Old.app"),new=folder.appendingPathComponent("New.app")
        for (app,text) in [(old,"1.0.0"),(new,"1.1.0")]{
            try FileManager.default.createDirectory(at:app.appendingPathComponent("Contents"),withIntermediateDirectories:true)
            try (["CFBundleShortVersionString":text,"LSMinimumSystemVersion":"13.0"] as NSDictionary).write(to:app.appendingPathComponent("Contents/Info.plist"))
        }
        try UpdateInstaller.check(new,is:AppVersion("1.1")!)
        problem=nil;do{try UpdateInstaller.check(old,is:AppVersion("1.1")!)}catch{problem=error as? UpdateProblem}
        try check(problem == .untrusted,"app of another version")
        let marked=[new,new.appendingPathComponent("Contents/Info.plist")],mark="0081;00000000;Test;"
        for file in marked{try check(setxattr(file.path,"com.apple.quarantine",mark,mark.utf8.count,0,0)==0,"mark")}
        UpdateInstaller.removeMark(from:new)
        try check(marked.allSatisfy{getxattr($0.path,"com.apple.quarantine",nil,0,0,0)<0},"a checked copy has no mark")
        let previous=try UpdateInstaller.swap(old,new,folder:folder)
        try UpdateInstaller.check(old,is:AppVersion("1.1")!);try UpdateInstaller.check(previous,is:AppVersion("1.0")!)
        try check(UpdateInstaller(app:old)==nil && UpdateInstaller()==nil,"only a published copy has updates")
        try check(UpdateInstaller.requirement("a\" or anchor apple","TEAM")==nil,"requirement text")
        try Data("abc".utf8).write(to:folder.appendingPathComponent("file"))
        let checksum=try UpdateInstaller.checksum(of:folder.appendingPathComponent("file"))
        try check(checksum=="ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad","checksum")
    }
    /// The real program for agents, with this side of the app.
    static func agents(_ root:URL)async throws{
        let open=root.appendingPathComponent("open"),closed=root.appendingPathComponent("open-not"),manager=FileManager.default
        for folder in [open,closed]{try manager.createDirectory(at:folder,withIntermediateDirectories:false);try Data("x".utf8).write(to:folder.appendingPathComponent("file"))}
        try manager.createSymbolicLink(at:open.appendingPathComponent("link"),withDestinationURL:closed.appendingPathComponent("file"))
        let folders=[AgentFiles.real(open.path)!]
        func allowed(_ path:String)->Bool{(try? AgentFiles.allowed(path,in:folders)) != nil}
        try check(allowed(open.path+"/file") && allowed(closed.path+"/../open/file"),"a file in an allowed folder")
        for path in [open.path,closed.path+"/file",open.path+"/link",open.path+"/../open-not/file",open.path+"/missing","file",""]{try check(!allowed(path),"not allowed: \(path)")}

        let staged=root.appendingPathComponent("staged"),original=open.appendingPathComponent("file")
        let name=try AgentFiles.stage(original.path,in:folders,to:staged)
        try Data("changed".utf8).write(to:original)
        let copy=try Data(contentsOf:staged)
        try check(name=="file" && copy==Data("x".utf8),"a queued file keeps its original contents and name")
        let other=root.appendingPathComponent("other")
        try manager.linkItem(at:closed.appendingPathComponent("file"),to:open.appendingPathComponent("hard"))
        for item in ["link","hard"]{
            let denied=try? AgentFiles.stage(open.appendingPathComponent(item).path,in:folders,to:other)
            try check(denied==nil && !manager.fileExists(atPath:other.path),"no copy of an outside file")
        }
        let socket=root.appendingPathComponent("a").path
        let server=AgentServer(path:socket){request in
            if request["op"] as? String=="devices"{return [["id":"p","name":"Phone","platform":"ios","online":true]]}
            guard request["text"] as? String==String(repeating:"✓",count:200_000),request["device"] as? String=="p" else{throw LocalError.message("Wrong question.")}
            return ["sent":["Phone"],"problems":["PC is offline."]]
        }
        try server.start();try server.start()
        let rights=try manager.attributesOfItem(atPath:socket)[.posixPermissions] as? Int
        try check(rights==0o600,"only the user can ask")
        func ask(_ text:String)throws->[String:Any]?{
            let agent=Process(),input=Pipe(),output=Pipe()
            agent.executableURL=URL(fileURLWithPath:ProcessInfo.processInfo.environment["SENDCOPY_MCP"] ?? "");agent.environment=["SENDCOPY_AGENT_SOCKET":socket]
            agent.standardInput=input;agent.standardOutput=output;try agent.run()
            let question:[String:Any]=["jsonrpc":"2.0","id":1,"method":"tools/call","params":["name":"send_text","arguments":["text":text,"device":"phone"]]]
            input.fileHandleForWriting.write(try JSONSerialization.data(withJSONObject:question)+Data("\n".utf8))
            let line=output.fileHandleForReading.availableData
            try input.fileHandleForWriting.close();agent.waitUntilExit()
            return (try JSONSerialization.jsonObject(with:line) as? [String:Any])?["result"] as? [String:Any]
        }
        func says(_ result:[String:Any]?)->String?{(result?["content"] as? [[String:Any]])?.first?["text"] as? String}
        let sent=try ask(String(repeating:"✓",count:200_000)),refused=try ask("x")
        try check(says(sent)=="Sent to Phone. PC is offline.","an agent sends a long text")
        try check(says(refused)=="Wrong question." && refused?["isError"] as? Bool==true,"an agent hears why not")
        server.stop();let alone=try ask("x")
        try check(!manager.fileExists(atPath:socket) && says(alone)?.contains("open the SendCopy app")==true,"nobody answers when it is off")

        let file=root.appendingPathComponent("claude/settings.json"),claude=ClaudeDesktop(file:file)
        try claude.connect("/a/sendcopy-mcp");try check(claude.isConnected(to:"/a/sendcopy-mcp") && !claude.isConnected(to:"/b"),"Claude without settings")
        try Data(#"{"preferences":{"a":[1,2.5,true]},"mcpServers":{"other":{"command":"x","env":{"KEY":"1"}}}}"#.utf8).write(to:file)
        let before=try JSONSerialization.jsonObject(with:Data(contentsOf:file)) as? NSDictionary
        try claude.connect("/a/sendcopy-mcp");try check(claude.isConnected(to:"/a/sendcopy-mcp"),"Claude connects")
        try claude.disconnect();let after=try JSONSerialization.jsonObject(with:Data(contentsOf:file)) as? NSDictionary
        try check(before != nil && after==before,"the other settings of Claude stay")
        for damaged in ["{\"mcpServers\":","[]","{\"mcpServers\":[]}"]{
            try Data(damaged.utf8).write(to:file)
            let changed=(try? claude.connect("/a")) != nil,kept=try Data(contentsOf:file)
            try check(!changed && kept==Data(damaged.utf8),"damaged settings of Claude stay as they are")
        }
    }
}
