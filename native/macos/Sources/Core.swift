import Foundation
struct CoreFailure:LocalizedError{
    let code:String;let message:String
    /// Stable code of a refusal, such as "declined".
    var reason:String?=nil
    var errorDescription:String?{message}
}
/// Rust runs its transfer futures on the calling thread, and their debug build overflows
/// the 512 KB stack of a dispatch queue thread.
private let coreStackSize=8*1024*1024
/// Serial worker with a large stack.
private final class CoreThread:Thread, @unchecked Sendable {
    private let condition=NSCondition()
    private var jobs:[()->Void]=[]
    override init(){super.init();name="sendcopy.core";stackSize=coreStackSize;qualityOfService = .userInitiated;start()}
    func async(_ job:@escaping ()->Void){condition.lock();jobs.append(job);condition.signal();condition.unlock()}
    func finish(){condition.lock();cancel();condition.signal();condition.unlock()}
    override func main(){
        while true{
            condition.lock()
            while jobs.isEmpty && !isCancelled{condition.wait()}
            guard !jobs.isEmpty else{condition.unlock();return}
            let job=jobs.removeFirst();condition.unlock()
            autoreleasepool{job()}
        }
    }
}
/// Immutable handle. Rust runs commands of different lanes at the same time.
final class CoreDriver: @unchecked Sendable {
    private let core=SendCopyCore()
    /// `command` keeps short commands in order, `local` has those that never wait for the relay, `events` waits for events,
    /// and `own` gives a transfer its own thread. A text also gets one, because its receipt can take 15 seconds.
    enum Lane{case command,local,events,own}
    private let commands=CoreThread(),local=CoreThread(),events=CoreThread()
    /// Another device can close a connection while the core writes to it. The core then gets an error, and the signal must not end the app.
    init(){signal(SIGPIPE,SIG_IGN)}
    deinit{commands.finish();local.finish();events.finish()}
    private func run(_ lane:Lane,_ job:@escaping ()->Void){
        switch lane{
        case .command:commands.async(job)
        case .local:local.async(job)
        case .events:events.async(job)
        case .own:
            let thread=Thread{autoreleasepool{job()}}
            thread.name="sendcopy.transfer";thread.stackSize=coreStackSize;thread.qualityOfService = .userInitiated;thread.start()
        }
    }
    private func json(_ value:Any)throws->String{String(decoding:try JSONSerialization.data(withJSONObject:value),as:UTF8.self)}
    private func decode(_ output:String?)throws->Any{
        guard let output,let envelope=try JSONSerialization.jsonObject(with:Data(output.utf8)) as? [String:Any] else{throw LocalError.message("Invalid Rust response.")}
        if envelope["ok"] as? Bool==true{return envelope["value"] ?? NSNull()}
        let e=envelope["error"] as? [String:Any] ?? [:]
        throw CoreFailure(code:e["code"] as? String ?? "unknown",message:e["message"] as? String ?? "Core failed.",reason:e["reason"] as? String)
    }
    @discardableResult func call(_ request:[String:Any],on lane:Lane = .command)async throws->Any{
        let requestJSON=try json(request)
        return try await withCheckedThrowingContinuation{(continuation:CheckedContinuation<Any,Error>) in
            run(lane){do{guard let core=self.core else{throw LocalError.message("Rust ABI 4 library unavailable.")}
                continuation.resume(returning:try self.decode(core.call(requestJSON)))
            }catch{continuation.resume(throwing:error)}}
        }
    }
    /// `reset` starts again as a new device, for a state that the core cannot read.
    func connect(server:String,folder:URL,seed:Data,name:String,reset:Bool)async throws{
        let _:Any=try await withCheckedThrowingContinuation{(continuation:CheckedContinuation<Any,Error>) in
            run(.command){do{guard let core=self.core else{throw LocalError.message("Rust ABI 4 library unavailable.")}
                let config=try self.json(["server":server,"stateDirectory":folder.path,"deviceName":name,"platform":"macos","reset":reset])
                continuation.resume(returning:try self.decode(core.connect(configurationJSON:config,seed:seed)))
            }catch{continuation.resume(throwing:error)}}
        }
    }
    /// Asks a running transfer to stop. Its own command then reports the outcome. False if the core does not run it yet.
    @discardableResult func cancel(_ id:String)->Bool{core?.cancel(id) ?? false}
    func progress()->[String:RunProgress]{
        guard let running=(try? decode(core?.progress())) as? [String:[String:Any]] else{return [:]}
        return running.compactMapValues{v in
            let done=v["bytesProcessed"] as? Double ?? 0,total=v["totalBytes"] as? Double ?? 0,waiting=v["waitingFor"] as? String
            guard total>0 || waiting != nil else{return nil}
            return RunProgress(share:total>0 ? min(1,done/total):0,waitingFor:waiting)
        }
    }
}
/// How far a running transfer is.
struct RunProgress:Equatable{
    var share=0.0
    /// A sentence for the user while the relay does not carry the file and the devices do not reach each other.
    var waitingFor:String?=nil
}
/// File traffic of the group in this month, on a relay that limits it. Text and files that go directly do not count.
struct RelayUsage:Equatable{
    let used:Int64;let limit:Int64;let resets:Date
    init?(_ value:[String:Any]){
        guard let used=value["groupBytes"] as? NSNumber,let limit=value["groupLimit"] as? NSNumber,let resets=value["resetsAt"] as? Double else{return nil}
        self.used=used.int64Value;self.limit=limit.int64Value;self.resets=Date(timeIntervalSince1970:resets/1000)
    }
    var share:Double{limit>0 ? min(1,Double(used)/Double(limit)):1}
    var group:String{
        let size={(bytes:Int64) in ByteCountFormatter.string(fromByteCount:bytes,countStyle:.memory)}
        return "\(size(used)) of \(size(limit))"
    }
    /// The relay counts its days in UTC.
    var reset:String{
        let format=DateFormatter();format.locale=Locale(identifier:"en_US");format.timeZone=TimeZone(identifier:"UTC");format.dateFormat="MMMM d"
        return format.string(from:resets)
    }
    var warning:String{"Your group has used \(group) of relay traffic for this month. Files between devices on the same network do not count."}
}
/// A device that content can be sent to.
struct Peer:Identifiable,Equatable{
    let id:String;let name:String;let platform:String;let online:Bool
    /// The user wants the verification codes of this phone on this Mac.
    var sendsCodes=false
    init(id:String,name:String,platform:String,online:Bool){self.id=id;self.name=name;self.platform=platform;self.online=online}
    init?(_ v:[String:Any]){
        guard let id=v["deviceId"] as? String else{return nil}
        self.id=id;name=v["deviceName"] as? String ?? "New device";platform=v["platform"] as? String ?? "";online=v["isConnected"] as? Bool ?? false;sendsCodes=v["sendsCodes"] as? Bool ?? false
    }
    var isPhone:Bool{platform=="android" || platform=="ios"}
}
/// The group of this Mac.
struct DeviceGroup:Equatable{
    /// The four words. They are nil until the relay has answered.
    let code:String?
    let members:[Peer]
    /// Why nothing is sent until the user does something.
    let problem:String?
    /// Nothing is sent before the core has read who is in the group. That takes a moment after the start.
    let isChecking:Bool
    var isUsable:Bool{problem==nil && !isChecking}
    init?(_ v:[String:Any]?){
        guard let v else{return nil}
        code=v["pairingCode"] as? String;members=(v["members"] as? [[String:Any]] ?? []).compactMap(Peer.init)
        if let warning=v["warning"] as? [String:Any]{
            if let name=warning["deviceName"] as? String{problem="\(name) knows a different version of this group, so nothing is sent. Leave the group on one of the two devices and join again."}
            else{problem="The devices of this group do not agree on its members, so nothing is sent. Leave the group and join again."}
        }else{problem=nil}
        isChecking=problem==nil && v["isStopped"] as? Bool==true
    }
}
/// What happens when a saved device sends something. Each device decides this for itself.
enum DeviceRule:String,CaseIterable{
    case ask,allow,deny
    var label:String{switch self{case .ask:return "Ask before receiving";case .allow:return "Always allow";case .deny:return "One-time code only"}}
}
/// A saved device outside the group.
struct KnownDevice:Identifiable,Equatable{
    let peer:Peer;let rule:DeviceRule;let tag:String
    var id:String{peer.id}
    var name:String{peer.name}
    init?(_ v:[String:Any]){
        guard let peer=Peer(v),let rule=DeviceRule(rawValue:v["rule"] as? String ?? "") else{return nil}
        self.peer=peer;self.rule=rule;tag=v["tag"] as? String ?? ""
    }
    var state:String{peer.online ? peer.platform:"\(peer.platform) · offline, or it has not saved this Mac"}
}
/// A device that exchanged a one-time code with this Mac and can be saved.
struct Contact:Identifiable,Equatable{
    let id:String;let name:String;let platform:String
    init?(_ v:[String:Any]){
        guard let id=v["deviceId"] as? String else{return nil}
        self.id=id;name=v["deviceName"] as? String ?? "A device";platform=v["platform"] as? String ?? ""
    }
}
/// A device that waits for a member, because somebody typed the words of this group on it. Nothing else is known about it yet.
struct JoinRequest:Identifiable,Equatable{
    let id:String
    init?(_ v:[String:Any]){guard let id=v["meetingId"] as? String else{return nil};self.id=id}
}
struct Incoming:Identifiable,Equatable{
    let id:String;let name:String;let sender:String;let senderId:String;let size:Int64
    let bundle:Bool
    /// The core knows the sender and the rules of the user.
    let needsApproval:Bool
    init?(_ v:[String:Any]){
        guard let id=v["transferId"] as? String,UUID(uuidString:id) != nil,let name=v["fileName"] as? String,let size=(v["fileSize"] as? NSNumber)?.int64Value,size>0 else{return nil}
        self.id=id;self.name=name;self.size=size;sender=v["senderDeviceName"] as? String ?? "Device";senderId=v["senderDeviceId"] as? String ?? ""
        bundle=v["content"] as? String=="clipboard";needsApproval=v["needsApproval"] as? Bool ?? true
    }
}
/// A text from a saved device that the user has to accept first.
struct WaitingText:Identifiable,Equatable{
    /// The core keeps as many. The oldest one gives way.
    static let limit=16
    let id:String;let sender:String
    init?(_ v:[String:Any]){guard let id=v["messageId"] as? String else{return nil};self.id=id;sender=v["deviceName"] as? String ?? "another device"}
}
/// What became of a text that this Mac sent.
struct SentText:Equatable{
    enum State:String{case received,waiting,accepted,declined,unconfirmed,offline}
    let device:String;let state:State
    init?(_ v:[String:Any]){
        guard let device=v["deviceId"] as? String,let state=State(rawValue:v["state"] as? String ?? "") else{return nil}
        self.device=device;self.state=state
    }
    /// Nil if the device has it.
    func problem(_ name:String)->String?{
        switch state{
        case .received,.accepted:return nil
        case .waiting:return "\(name) has to accept the text."
        case .declined:return "\(name) declined the text."
        case .unconfirmed:return "\(name) may not have received the text."
        case .offline:return "\(name) is offline."
        }
    }
}
