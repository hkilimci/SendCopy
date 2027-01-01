import AppKit
import CryptoKit

/// Two Macs and a phone against a real relay: `SENDCOPY_TEST_BACKEND` names its program.
struct TestFailure:Error{}
func check(_ v:@autoclosure ()->Bool,_ note:String)throws{if !v(){FileHandle.standardError.write(Data("FAIL: \(note)\n".utf8));throw TestFailure()}}

@MainActor
final class TestMac{
    let model:AppModel,root:URL,board=NSPasteboard.withUniqueName()
    private let key=SymmetricKey(size:.bits256),seed=SendCopyCore.generateSeed()!
    init(_ name:String,_ relay:String,_ folder:URL)throws{
        root=folder.appendingPathComponent(name)
        let vault=try Vault(root:root,key:key),seed=seed,received=root.appendingPathComponent("in")
        try FileManager.default.createDirectory(at:received,withIntermediateDirectories:true)
        UserDefaults.standard.set(received.path,forKey:"sendcopy.receiveFolder")
        model=AppModel(Storage(open:{(vault,seed)},board:board))
        model.rename(name);model.ownRelay=true;model.ownServer=relay
        UserDefaults.standard.set(true,forKey:"sendcopy.autoConnect")
        model.start()
    }
    func until(_ what:String,_ done:()->Bool)async throws{
        let end=Date().addingTimeInterval(20)
        while !done(){
            guard Date()<end else{try check(false,"\(model.deviceName): \(what). Notice: \(model.notice ?? "-"), meeting: \(String(describing:model.meeting))");return}
            try await Task.sleep(nanoseconds:20_000_000)
        }
    }
    /// Commands of the user are refused while another one runs.
    func act(_ action:()->Void)async throws{try await until("idle"){!model.busy};action();try await until("done"){!model.busy}}
    var texts:[String]{model.history.entries.compactMap{$0.parts.first{$0.format=="text"}}.map{String(decoding:$0.data,as:UTF8.self)}}
}

@main
struct Live{
    @MainActor static func main()async throws{
        guard let program=ProcessInfo.processInfo.environment["SENDCOPY_TEST_BACKEND"] else{print("skipped: set SENDCOPY_TEST_BACKEND");return}
        let folder=FileManager.default.temporaryDirectory.appendingPathComponent("sendcopy-live-"+UUID().uuidString)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:false)
        let port=Int.random(in:20_000..<40_000),relay="http://127.0.0.1:\(port)",server=Process()
        server.executableURL=URL(fileURLWithPath:program);server.currentDirectoryURL=folder
        server.environment=["HOST":"127.0.0.1","PORT":"\(port)","DB_PATH":folder.appendingPathComponent("relay.db").path]
        server.standardOutput=FileHandle.nullDevice;server.standardError=FileHandle.nullDevice
        try server.run()
        defer{server.terminate();try? FileManager.default.removeItem(at:folder)}
        // The settings of this program, not those of the app.
        let settings=ProcessInfo.processInfo.processName;UserDefaults.standard.removePersistentDomain(forName:settings);defer{UserDefaults.standard.removePersistentDomain(forName:settings)}
        try await Task.sleep(nanoseconds:800_000_000)
        do{try await run(relay,folder)}catch{UserDefaults.standard.removePersistentDomain(forName:settings);server.terminate();try? FileManager.default.removeItem(at:folder);exit(1)}
        print("Two Macs and a phone meet, send and leave through a real relay.")
    }

    @MainActor static func run(_ relay:String,_ folder:URL)async throws{
        let office=try TestMac("Office",relay,folder),home=try TestMac("Home",relay,folder)
        for mac in [office,home]{try await mac.until("connected"){mac.model.connected}}

        // The words and the number.
        try await office.act{office.model.createGroup()}
        try await office.until("the words of the group"){office.model.group?.code != nil}
        office.model.showsGroupCode=true
        try await office.until("a QR code"){office.model.groupCode?.qr.hasPrefix("SENDCOPY1:")==true}
        try check(QRCode.image(office.model.groupCode!.qr) != nil,"the QR code can be drawn")
        _=home.model.pairingWords.enter(office.model.groupCode!.words,at:0)
        try await home.act{home.model.join()}
        try check(home.model.pairingWords==PairingWords(),"the words are gone after joining")
        try await office.until("a request"){!office.model.joinRequests.isEmpty}
        try await office.act{office.model.open(office.model.joinRequests[0])}
        try await home.until("a number"){if case .showNumber=home.model.meeting?.step{return true};return false}
        guard case .showNumber(let number)=home.model.meeting?.step else{throw TestFailure()}
        try await office.until("the question for the number"){office.model.meeting?.step == .enterNumber}
        try check(office.model.meeting?.device=="Home" && office.model.joinRequests.isEmpty,"the host sees who it is")
        try await office.act{office.model.enter(number:number)}
        try await office.until("a right number"){office.model.meeting?.isAccepted==true}
        try await home.until("the last question"){home.model.meeting?.step == .confirm}
        try check(home.model.group==nil,"nobody is in a group before the last yes")
        try await home.act{home.model.confirmNumber()}
        for (mac,other) in [(office,"Home"),(home,"Office")]{try await mac.until("the other Mac online"){mac.model.peers.map(\.name)==[other] && mac.model.peers[0].online && mac.model.meeting==nil}}
        try await office.until("a card for the new device"){office.model.joined.map(\.name)==["Home"]}
        try check(office.model.joined[0].addedBy==nil && !office.model.showsGroupCode,"the one who added it can take it back, and the window is closed")

        // Copied text goes to the group, and it does not come back.
        office.model.shareCopies=true
        office.board.clearContents();office.board.setString("Merhaba ev",forType:.string)
        try await home.until("the copied text"){home.texts.first=="Merhaba ev" && home.board.string(forType:.string)=="Merhaba ev"}
        try check(home.model.history.entries[0].origin=="Office","the text says where it comes from")
        // Clipboard content and a file, without a question.
        home.model.send(ClipEntry(parts:[ClipPart(format:"text",data:Data("zengin".utf8)),ClipPart(format:"html",data:Data("<b>zengin</b>".utf8))]),to:home.model.peers[0])
        try await office.until("rich text"){office.model.history.entries.first?.parts.count==2}
        let file=folder.appendingPathComponent("rapor.txt"),content=Data((0..<700_000).map{UInt8($0%251)});try content.write(to:file)
        home.model.send([file],to:home.model.peers[0])
        try await office.until("the file"){office.model.history.entries.first?.files.first != nil}
        let received=office.model.history.entries[0].files[0]
        let arrived=try Data(contentsOf:received);try check(arrived==content && received.path==office.root.appendingPathComponent("in/rapor.txt").path,"the file is complete")
        try await home.until("a finished transfer"){home.model.transfers.isEmpty && home.model.recentTransfers.first?.result == .done}

        let manual=home.model.recentTransfers[0].id
        home.model.agentsAllowed=true
        home.model.allowAgentFolders([folder])
        let hidden=try? await home.model.answer(agent:["op":"transfer","id":manual])
        try check(hidden==nil,"an agent cannot query a manual transfer")
        let report=folder.appendingPathComponent("report.txt")
        try content.write(to:report)
        let reply=try await home.model.answer(agent:["op":"send_file","path":report.path,"device":home.model.peers[0].id])
        guard let id=(reply as? [String:Any])?["id"] as? String else{throw TestFailure()}
        try Data("new version".utf8).write(to:report)
        try await home.until("the agent transfer"){home.model.transfers.isEmpty}
        let status=try await home.model.answer(agent:["op":"transfer","id":id])
        let reportData=try Data(contentsOf:office.root.appendingPathComponent("in/report.txt"))
        try check((status as? [String:Any])?["state"] as? String=="done" && reportData==content,"only the staged copy goes to the group")
        try check(!FileManager.default.fileExists(atPath:home.root.appendingPathComponent("staging/"+id).path),"the private copy is removed")
        _=try await home.model.answer(agent:["op":"create_code","text":"agent share"])
        try check(home.model.oneTime?.isForAgent==true,"an agent code is pending")
        home.model.agentsAllowed=false
        try check(home.model.oneTime==nil,"disabling agents cancels their unused code")

        // A phone joins with the QR code and sends a verification code.
        let phone=try Phone(relay,folder)
        office.model.showsGroupCode=true
        try await office.until("a new QR code"){office.model.groupCode != nil}
        try phone.call(["op":"enter_code","code":office.model.groupCode!.qr])
        try await office.until("the phone"){office.model.peers.contains{$0.name=="Phone" && $0.online}}
        try await home.until("the card with the name of who added it"){home.model.joined.first{$0.name=="Phone"}?.addedBy=="Office"}
        try check(!office.model.showsGroupCode,"the window with the QR code closes by itself")
        let row=office.model.peers.first{$0.name=="Phone"}!;try check(row.isPhone && !row.sendsCodes,"codes are off at first")
        try phone.call(["op":"rename","deviceName":"Phone","platform":"ios"])
        try await office.until("an iPhone can also send codes"){office.model.peers.contains{$0.id==row.id && $0.platform=="ios" && $0.isPhone}}
        try await office.act{office.model.set(codes:true,from:row)}
        try await office.until("codes allowed"){office.model.peers.first{$0.isPhone}?.sendsCodes==true}
        var shown:ReceivedCode?;office.model.showCode={shown=$0}
        let before=office.texts,sent=try await phone.send(code:"482913",to:phone.device("Office"))
        try check(sent=="received","the code arrives")
        try await office.until("the code"){shown?.code=="482913"}
        try check(office.board.string(forType:.string)=="482913" && shown?.source=="Banka" && office.texts==before && ClipboardAccess.read(office.board)==nil,"a verification code is only on the clipboard")

        // Undo, and a one-time code for a device outside the group.
        try await office.act{office.model.undo(office.model.joined.first{$0.name=="Phone"}!)}
        try await office.until("no phone any more"){office.model.peers.map(\.name)==["Home"] && home.model.peers.map(\.name)==["Office"]}
        try await office.act{office.model.share(ClipEntry(files:[file]))}
        try await office.until("a one-time code"){office.model.oneTime != nil}
        let share=office.model.oneTime!;try check(share.code.count==6 && share.qr.hasPrefix("SENDCOPY1:"),"a one-time code has both forms")
        try phone.call(["op":"enter_code","code":share.code])
        try await office.until("the question for the number"){office.model.meeting?.step == .enterNumber && office.model.meeting?.purpose == .transfer}
        try await office.act{office.model.enter(number:try! phone.number())}
        try await phone.confirm()
        try await office.until("the content on its way"){office.model.oneTime==nil && office.model.transfers.first?.isOneTime==true}
        let got=folder.appendingPathComponent("phone.txt");try await phone.receive(to:got)
        try await office.until("the end of the transfer"){office.model.transfers.isEmpty && office.model.recentTransfers.first?.result == .done}
        let theirs=try Data(contentsOf:got);try check(theirs==content,"the phone has the file")

        // The words change after a removal, and an open window shows the new ones. Closing the main window ends every code.
        office.model.showsGroupCode=true
        try await office.until("the words of now"){office.model.groupCode != nil && office.model.groupCode?.words==office.model.group?.code}
        try check(!office.model.canShare,"one code at a time")
        office.model.hideCodes();try check(!office.model.showsGroupCode && office.model.canShare,"the window is closed")
        try await office.act{office.model.share(ClipEntry(files:[file]))}
        try await office.until("another one-time code"){office.model.oneTime != nil}
        let old=office.model.oneTime!.code;office.model.hideCodes();try check(office.model.oneTime==nil,"nobody can use a code that nobody sees")
        do{try phone.call(["op":"enter_code","code":old]);try phone.call(["op":"cancel_meeting"])}catch{}

        // A saved device is asked about, because this Mac decides that.
        try await office.until("a suggestion"){office.model.suggestions.map(\.name)==["Phone"]}
        try await office.act{office.model.save(office.model.suggestions[0])}
        try await phone.save("Office")
        try await office.until("a saved phone"){office.model.known.first?.rule == .ask && office.model.known.first?.peer.online==true}
        try await phone.text("frag mich",to:"Office")
        try await office.until("a waiting text"){office.model.waitingTexts.first?.sender=="Phone"}
        try check(!office.texts.contains("frag mich"),"nothing comes before the yes")
        office.model.answer(office.model.waitingTexts[0],accept:true)
        try await office.until("the accepted text"){office.texts.first=="frag mich" && office.model.waitingTexts.isEmpty}

        // Removing, and starting again as a new device.
        try await office.act{office.model.removePeer(office.model.peers[0])}
        try await home.until("no group"){home.model.group==nil && home.model.notice?.contains("removed this Mac from the group")==true}
        home.model.disconnect();try await home.until("offline"){!home.model.connected && !home.model.busy}
        try Data("damaged".utf8).write(to:home.root.appendingPathComponent("core/state.sealed"))
        home.model.connect();try await home.until("the question"){home.model.question == .startAgain && !home.model.busy}
        try check(!home.model.connected && !home.texts.isEmpty,"the history stays")
        home.model.question=nil;home.model.connect(reset:true);try await home.until("connected as a new device"){home.model.connected}
        office.model.stop();home.model.stop();phone.core.close()
        try check(office.board.string(forType:.string) != "482913","the code does not stay on the clipboard")
    }
}

/// Another client of the core, as the Android app is one.
final class Phone:@unchecked Sendable{
    let core=SendCopyCore()!
    init(_ relay:String,_ folder:URL)throws{
        let config=try JSONSerialization.data(withJSONObject:["server":relay,"stateDirectory":folder.appendingPathComponent("phone").path,"deviceName":"Phone","platform":"android"])
        _=try Self.value(core.connect(configurationJSON:String(decoding:config,as:UTF8.self),seed:SendCopyCore.generateSeed()!))
    }
    private static func value(_ answer:String?)throws->Any{
        let v=try JSONSerialization.jsonObject(with:Data((answer ?? "{}").utf8)) as? [String:Any]
        guard v?["ok"] as? Bool==true else{FileHandle.standardError.write(Data("phone: \(answer ?? "-")\n".utf8));throw TestFailure()}
        return v?["value"] ?? NSNull()
    }
    /// The threads of Swift tasks have too small a stack for the core.
    private func onThread(_ request:[String:Any],_ done:@escaping(Result<Any,Error>)->Void)throws{
        let data=try JSONSerialization.data(withJSONObject:request)
        let thread=Thread{done(Result{try Self.value(self.core.call(String(decoding:data,as:UTF8.self)))})}
        thread.stackSize=8<<20;thread.start()
    }
    @discardableResult func call(_ request:[String:Any])throws->Any{
        let ready=DispatchSemaphore(value:0);var answer:Result<Any,Error>!
        try onThread(request){answer=$0;ready.signal()};ready.wait();return try answer.get()
    }
    /// For commands that wait for a Mac of this process.
    private func away(_ request:[String:Any])async throws->Any{
        try await withCheckedThrowingContinuation{done in do{try onThread(request){done.resume(with:$0)}}catch{done.resume(throwing:error)}}
    }
    func device(_ name:String)throws->String{
        let all=try call(["op":"devices"]) as? [String:Any],group=(all?["group"] as? [String:Any])?["members"] as? [[String:Any]] ?? []
        let lists=group+(all?["saved"] as? [[String:Any]] ?? [])+(all?["contacts"] as? [[String:Any]] ?? [])
        guard let id=lists.first(where:{$0["deviceName"] as? String==name})?["deviceId"] as? String else{throw TestFailure()};return id
    }
    private func wait(_ what:String,_ done:()throws->Bool)async throws{
        let end=Date().addingTimeInterval(20)
        while try !done(){try check(Date()<end,"phone: \(what)");try await Task.sleep(nanoseconds:20_000_000)}
    }
    func number()throws->String{(try call(["op":"meeting"]) as? [String:Any])?["number"] as? String ?? ""}
    func confirm()async throws{try await wait("the last question"){(try call(["op":"meeting"]) as? [String:Any])?["stage"] as? String=="confirm"};try call(["op":"confirm_number"])}
    func send(code:String,to device:String)async throws->String?{(try await away(["op":"send_code","deviceId":device,"code":code,"source":"Banka","app":"Messages"]) as? [String:Any])?["state"] as? String}
    func text(_ text:String,to name:String)async throws{let id=try device(name);let answer=try await away(["op":"send_text","deviceId":id,"text":text]) as? [String:Any];try check(answer?["state"] as? String=="waiting","the text waits for an answer")}
    func save(_ name:String)async throws{_=try await away(["op":"save_device","deviceId":device(name),"rule":"allow"])}
    func receive(to file:URL)async throws{
        var id:String?
        try await wait("an offer"){let offer=(try call(["op":"pending_offers"]) as? [[String:Any]])?.first;id=offer?["transferId"] as? String;return id != nil && offer?["needsApproval"] as? Bool==false}
        let receipt=try await away(["op":"receive_file","transferId":id!,"destination":file.path]) as? [String:Any]
        try check(receipt?["confirmation"] as? String=="confirmed","the phone confirms")
    }
}
