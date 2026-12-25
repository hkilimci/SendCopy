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
    /// `command` keeps short commands in order, `events` waits for relay events,
    /// and `own` gives a transfer its own thread.
    enum Lane{case command,events,own}
    private let commands=CoreThread(),events=CoreThread()
    /// Another device can close a connection while the core writes to it. The core then gets an error, and the signal must not end the app.
    init(){signal(SIGPIPE,SIG_IGN)}
    deinit{commands.finish();events.finish()}
    private func run(_ lane:Lane,_ job:@escaping ()->Void){
        switch lane{
        case .command:commands.async(job)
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
            run(lane){do{guard let core=self.core else{throw LocalError.message("Rust ABI 3 library unavailable.")}
                continuation.resume(returning:try self.decode(core.call(requestJSON)))
            }catch{continuation.resume(throwing:error)}}
        }
    }
    func connect(server:String,identity:Secrets.Identity,name:String)async throws{
        let _:Any=try await withCheckedThrowingContinuation{(continuation:CheckedContinuation<Any,Error>) in
            run(.command){do{guard let core=self.core else{throw LocalError.message("Rust ABI 3 library unavailable.")}
                let config=try self.json(["server":server,"deviceId":identity.id,"deviceName":name,"platform":"macos"])
                continuation.resume(returning:try self.decode(core.connect(configurationJSON:config,seed:identity.seed)))
            }catch{continuation.resume(throwing:error)}}
        }
    }
    /// Asks a running transfer to stop. Its own command then reports the outcome.
    func cancel(_ id:String){_=core?.cancel(id)}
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
struct Peer:Identifiable{
    let id:String;let name:String;let platform:String;let online:Bool
    /// How the relay allows the transfer: "paired" inside the group, "known" for a known device.
    var route="paired"
    init(id:String,name:String,platform:String,online:Bool,route:String){self.id=id;self.name=name;self.platform=platform;self.online=online;self.route=route}
    init?(_ v:[String:Any]){
        guard let id=v["deviceId"] as? String else{return nil};self.id=id;name=v["deviceName"] as? String ?? id;platform=v["platform"] as? String ?? "";online=v["isConnected"] as? Bool ?? false
    }
}
/// What happens when a known device sends something. Each device decides this for itself.
enum DeviceRule:String,CaseIterable{
    case ask,allow,oneTimeCode
    var label:String{switch self{case .ask:return "Ask before receiving";case .allow:return "Always allow";case .oneTimeCode:return "One-time code only"}}
}
/// A saved device outside the group.
struct KnownDevice:Identifiable,Equatable{
    let id:String;let name:String;let platform:String;let online:Bool
    /// What this Mac does when the device sends something.
    let rule:DeviceRule
    /// What the device does when this Mac sends something. It is nil until the device has saved this Mac too.
    let remoteRule:DeviceRule?
    let tag:String
    init?(_ v:[String:Any]){
        guard let id=v["knownDeviceId"] as? String else{return nil}
        self.id=id;name=v["knownDeviceName"] as? String ?? id;platform=v["knownDevicePlatform"] as? String ?? "";online=v["isConnected"] as? Bool ?? false
        // Older entries can carry "deny", which now also means that only a code works.
        rule=DeviceRule(rawValue:v["action"] as? String ?? "") ?? .oneTimeCode
        remoteRule=(v["remoteAction"] as? String).map{DeviceRule(rawValue:$0) ?? .oneTimeCode}
        tag=v["tag"] as? String ?? ""
    }
    /// The device takes content from this Mac without a code.
    var reachable:Bool{remoteRule == .ask || remoteRule == .allow}
    var peer:Peer{Peer(id:id,name:name,platform:platform,online:online,route:"known")}
}
/// A device that exchanged a one-time code with this Mac and can be saved.
struct Contact:Identifiable,Equatable{
    let device:String;let name:String;let platform:String;let fingerprint:String;let met:String
    /// A new code brings back a suggestion that the user has dismissed.
    var id:String{"\(device)|\(met)"}
    init?(_ v:[String:Any]){
        guard let device=v["deviceId"] as? String else{return nil}
        self.device=device;name=v["deviceName"] as? String ?? device;platform=v["platform"] as? String ?? "";fingerprint=v["fingerprint"] as? String ?? "";met=v["metAt"] as? String ?? ""
    }
}
/// A device that entered the name of this group and waits for a member.
struct JoinRequest:Identifiable,Equatable{
    let id:String;let name:String;let platform:String
    init?(_ v:[String:Any]){guard let id=v["deviceId"] as? String else{return nil};self.id=id;name=v["deviceName"] as? String ?? id;platform=v["platform"] as? String ?? ""}
}
struct Incoming:Identifiable{
    let id:String;let name:String;let sender:String;let senderId:String;let route:String;let size:Int;let raw:[String:Any]
    var bundle:Bool{name=="sendcopy-clipboard.scclip"}
    /// False when the sender is in this group, or is a known device that is always allowed.
    let needsApproval:Bool
    init?(_ v:[String:Any]){
        guard let id=v["transferId"] as? String,UUID(uuidString:id) != nil,let name=v["fileName"] as? String,let size=v["fileSize"] as? Int,size>0 else{return nil}
        self.id=id;self.name=name;self.size=size;sender=v["senderDeviceName"] as? String ?? "Device";senderId=v["senderDeviceId"] as? String ?? "";route=v["route"] as? String ?? "";needsApproval=v["needsApproval"] as? Bool ?? true;raw=v
    }
}
