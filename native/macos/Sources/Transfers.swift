import Foundation

/// One transfer that is running, waiting, or stopped with a problem. It is saved before it starts,
/// because its ID is what lets both devices continue after an interruption.
struct TransferJob:Codable,Equatable,Identifiable {
    enum Direction:String,Codable{case send,receive}
    private(set) var id:String
    let server:String;let direction:Direction
    private(set) var path:String
    let name:String
    /// Device ID and name of the other side.
    var target="",peer=""
    let bundle:Bool
    /// The agent follows this ID even when the relay needs a new transfer ID.
    var agentID:String?
    var isStaged:Bool{bundle || agentID != nil}
    /// It goes to the device that used a one-time code, which counts for one transfer.
    var isOneTime=false
    /// The core gives a file its final name when it is complete. Until a clipboard bundle is in the history, that file is the only copy.
    var isDownloaded:Bool{
        guard bundle,direction == .receive,let size=try? FileManager.default.attributesOfItem(atPath:path)[.size] as? Int else{return false}
        return size>0
    }
    /// The content is safe here; only the confirmation to the sender is missing.
    var saved=false
    /// Why the transfer stopped. It then waits for Retry or Discard.
    var problem:String?=nil
    var title:String{bundle ? "Clipboard":name}

    enum Outcome:Equatable{
        /// Connection trouble: continues without the user.
        case wait
        /// Stays in the list until the user decides.
        case hold(TransferJob)
        /// Over; only the message and a place among the recent transfers are left.
        case drop(End)
    }
    /// How a transfer ended. The note is for the list of recent transfers, which already shows the title.
    struct End:Equatable{var result=PastTransfer.Result.done;var note:String?=nil;var message:String?=nil}
    /// The content is safe, but the sender could not be told.
    var unconfirmed:End{let note="\(peer) may not know that it arrived.";return End(note:note,message:"\(title) saved. \(note)")}
    /// The user gave it up while it did not run.
    var discarded:End{
        if saved{return unconfirmed}
        guard let problem else{return End(result:.cancelled)}
        // The advice to retry is of no use any more.
        return End(result:.failed,note:problem.components(separatedBy:" Retry ")[0])
    }
    private func failed(_ note:String)->Outcome{.drop(End(result:.failed,note:note,message:"\(title): \(note)"))}
    func held(_ problem:String)->TransferJob{var job=self;job.problem=problem;return job}
    /// Decides what happens to this transfer after an error, so that one failure never blocks the others.
    func outcome(of error:Error)->Outcome{
        guard let e=error as? CoreFailure else{return .hold(held(error.localizedDescription))}
        switch (e.code,e.reason){
        case ("transport",_),("disconnected",_),("timeout",_),("retry_later",_),("busy",_):return .wait
        case ("delivery_unknown",_):return .hold(held("No answer from \(peer). Retry continues where it stopped."))
        // Nothing is left to do here. For example, the user moved the file before the sender could be told.
        case _ where saved:return .drop(unconfirmed)
        case ("integrity",_) where direction == .send,(_,"conflict") where direction == .send:
            // The relay accepts only the first version of the file under this ID.
            let problem="\(title) has changed since the transfer started."
            guard !isOneTime else{let note="\(problem) Create a new code to send it again.";return .drop(End(result:.failed,note:note,message:note))}
            var next=held("\(problem) Retry sends the new version.");next.id=UUID().uuidString.lowercased();return .hold(next)
        case (_,"declined"),(_,"peer_cancelled"),(_,"not_accepted"),(_,"expired"),(_,"unavailable"),(_,"removed"),(_,"not_authorized"):
            guard isOneTime else{break}
            return failed("\(e.message) Create a new code to send it again.")
        default:break
        }
        switch (e.code,e.reason){
        case (_,"cancelled"):return .drop(End(result:.cancelled,message:"\(title): transfer cancelled."))
        case (_,"declined"),(_,"peer_cancelled"),(_,"not_accepted"),(_,"expired"),(_,"unavailable"),(_,"removed"):
            // The relay has closed this ID for good.
            guard direction == .send else{return failed(e.message)}
            var next=held(e.message);next.id=UUID().uuidString.lowercased();return .hold(next)
        case (_,"destination_exists"):
            let old=URL(fileURLWithPath:path)
            var next=self;next.path=FileRules.destination(for:name,in:old.deletingLastPathComponent()).path
            next.problem="\(old.lastPathComponent) already exists. Retry saves a second copy.";return .hold(next)
        default:return .hold(held(e.message))
        }
    }
}
/// A transfer that is over. The list of recent transfers shows what happened to it.
struct PastTransfer:Codable,Equatable,Identifiable {
    enum Result:String,Codable{case done,cancelled,failed}
    let id:String;let direction:TransferJob.Direction;let title,peer:String;let ended:Date;let result:Result;let note:String?
    var agentID:String?
    #if DEBUG
    init(screenshotID:String,direction:TransferJob.Direction,title:String,peer:String,minutesAgo:Double){
        id=screenshotID;self.direction=direction;self.title=title;self.peer=peer
        ended=Date().addingTimeInterval(-minutesAgo*60);result = .done;note=nil
    }
    #endif
    init(_ job:TransferJob,_ end:TransferJob.End,at ended:Date){
        id=job.id;agentID=job.agentID;direction=job.direction;title=job.title;peer=job.peer;self.ended=ended;result=end.result;note=end.note
    }
}
extension Array where Element==PastTransfer {
    static var limit:Int{50}
    mutating func add(_ transfer:PastTransfer){self=Array(([transfer]+filter{$0.id != transfer.id}).prefix(Self.limit))}
}
extension Array where Element==TransferJob {
    /// Transfers that may start now. Receiving never waits. Files to one device go one after another,
    /// but a device that has not answered yet does not hold up the others.
    func startable(running:Set<String>,server:String)->[TransferJob]{
        var occupied=Set(filter{running.contains($0.id) && $0.direction == .send}.map(\.target))
        return filter{job in
            guard job.problem==nil,job.server==server,!running.contains(job.id) else{return false}
            return job.direction == .receive || occupied.insert(job.target).inserted
        }
    }
}

/// A code that this Mac shows until another device uses it.
struct OneTimeShare {
    let code:String;let qr:String;let expires:Date;let title:String;let job:TransferJob
    /// No window shows it, because an AI agent tells the code to its user.
    var isForAgent=false
    /// Another device has used the code. The content has to stay until this meeting is over, also while the connection is away.
    var used:Date?=nil
}

/// Permission that the user already gave, so that an offer needs no second question.
struct ReceiveConsent {
    private var sender:String?,until=Date.distantPast
    /// Unfinished transfers under "Receive all". A transfer that the user accepted alone is not here,
    /// so it can never extend an old permission.
    private var open:Set<String>=[]
    /// Covers further files of the sender until a pause of two minutes.
    mutating func receiveAll(_ offer:Incoming){sender=offer.senderId;open=[offer.id]}
    /// Whether the user already agreed to this offer.
    mutating func covers(_ offer:Incoming,at now:Date)->Bool{
        if !offer.needsApproval{return true}
        // Clipboard content always needs its own answer.
        guard !offer.bundle,offer.senderId==sender,!open.isEmpty || now<until else{return false}
        open.insert(offer.id);return true
    }
    /// A received transfer finished, stopped or was discarded.
    mutating func ended(_ id:String,at now:Date){if open.remove(id) != nil{until=now.addingTimeInterval(120)}}
    /// Ends every permission.
    mutating func withdraw(){self=ReceiveConsent()}
}

enum FileRules {
    /// Received parts stay in their folder, so a transfer cannot continue without it.
    static func requireFolder(of path:String)throws{
        let folder=URL(fileURLWithPath:path).deletingLastPathComponent().path;var isFolder:ObjCBool=false
        guard FileManager.default.fileExists(atPath:folder,isDirectory:&isFolder),isFolder.boolValue else{
            throw LocalError.message("The folder \(folder) is not available. Connect its drive or create it again, then retry.")
        }
    }
    /// Returns the size of a file that can be sent.
    static func check(_ file:URL)throws->Int{
        let info=try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard info.isRegularFile==true,info.isSymbolicLink != true,let size=info.fileSize,size>0 else{
            throw LocalError.message("\(file.lastPathComponent) cannot be sent. Choose non-empty files, not folders.")
        }
        return size
    }
    /// Without control characters, and without the direction marks that make one extension look like another.
    private static func visible(_ name:String)->String{
        String(String.UnicodeScalarView(name.unicodeScalars.filter{scalar in
            if scalar.properties.generalCategory == .control{return false}
            switch scalar.value{
            case 0x200E,0x200F,0x061C,0x2028,0x2029,0x202A...0x202E,0x2066...0x2069:return false
            default:return true
            }
        }))
    }
    /// Free path in `folder` for a name chosen by another device.
    static func destination(for name:String,in folder:URL,taken:Set<String>=[])->URL{
        var safe=visible((name as NSString).lastPathComponent).filter{$0 != "/" && $0 != ":"}
        while safe.hasPrefix("."){safe.removeFirst()}
        if safe.isEmpty{safe="Received file"}
        let base=(safe as NSString).deletingPathExtension,ext=(safe as NSString).pathExtension
        var url=folder.appendingPathComponent(safe),n=2
        while taken.contains(url.path) || (try? url.checkResourceIsReachable())==true || FileManager.default.fileExists(atPath:url.path){
            url=folder.appendingPathComponent(ext.isEmpty ? "\(base) \(n)":"\(base) \(n).\(ext)");n+=1
        }
        return url
    }
}
