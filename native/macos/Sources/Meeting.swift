import Foundation

/// Two devices meet once and know each other's key after that. The core does the work, and this says what the user has to do for it.
struct Meeting:Equatable{
    enum Purpose:String{case join,transfer}
    enum Step:Equatable{
        case waiting
        /// The user types this number on the other device.
        case showNumber(String)
        case enterNumber
        case confirm,finishing
    }
    let purpose:Purpose;let isHost:Bool;let step:Step
    /// Name of the other device, as soon as it has told it.
    let device:String
    /// The one-time code that was used, for its host.
    let code:String?
    /// The user has typed the number, so the other device has to confirm it now.
    var isAccepted=false
    /// Nil when it is over, or for a stage that this version does not know.
    init?(_ v:[String:Any]){
        guard let purpose=Purpose(rawValue:v["purpose"] as? String ?? "") else{return nil}
        switch v["stage"] as? String{
        case "waiting":step = .waiting
        case "show-number":step = .showNumber(v["number"] as? String ?? "")
        case "enter-number":step = .enterNumber
        case "confirm":step = .confirm
        case "finishing":step = .finishing
        default:return nil
        }
        self.purpose=purpose;isHost=v["role"] as? String=="host";device=v["deviceName"] as? String ?? "the other device";code=v["code"] as? String
    }
    /// The meeting goes on. The number was right if it comes after the question for it.
    mutating func follow(_ before:Meeting?){isAccepted=isHost && step == .finishing && (before?.step == .enterNumber || before?.isAccepted==true)}
    /// Something waits for the user of this Mac.
    var needsUser:Bool{switch step{case .enterNumber,.confirm,.showNumber:return true;case .waiting,.finishing:return false}}
    var canCancel:Bool{step != .finishing || isHost}
    var title:String{
        switch step{
        case .waiting:return purpose == .join && !isHost ? "Waiting for the other device…":"Connecting to the other device…"
        case .showNumber(let number):return Self.spaced(number)
        case .enterNumber:return "Type the number that \(device) shows"
        case .confirm:return "Did the other device accept the number?"
        case .finishing:return isAccepted ? "The number is right. Confirm it on the other device now.":"Connecting the devices…"
        }
    }
    var detail:String?{
        switch step{
        case .waiting:return purpose == .join && !isHost ? "Open the request in SendCopy on a device of the group.":nil
        case .showNumber:return "Type this number on the other device. It shows that nobody is in between."
        case .enterNumber:return "It is on the screen of the other device."
        case .confirm:return "Say yes only if you see it there."
        case .finishing:return nil
        }
    }
    static let numberLength=6
    /// Keeps digits only, so "123 456" works for a number and for a code.
    static func digits(_ input:String)->String{String(input.filter{$0.isASCII && $0.isNumber}.prefix(numberLength))}
    static func spaced(_ number:String)->String{number.count==numberLength ? "\(number.prefix(3)) \(number.suffix(3))":number}
}

/// The code of the group, while its window is open.
struct GroupCode:Equatable{let qr:String;let words:String;let expires:Date}

/// A device that has just come into the group.
struct Newcomer:Identifiable,Equatable{
    let id:String;let name:String
    /// Nil if this Mac has added it. Then the user can take it back.
    let addedBy:String?
    init?(_ v:[String:Any]){
        guard let id=v["deviceId"] as? String else{return nil}
        self.id=id;name=v["deviceName"] as? String ?? "A new device";addedBy=v["addedBy"] as? String
    }
}

/// A question that has to be answered before SendCopy goes on.
enum Question:Equatable{
    /// The core cannot read its state.
    case startAgain
    /// The relay does not let this Mac leave the group.
    case forgetGroup
}

/// A verification code from the messages of a phone.
struct ReceivedCode:Equatable{
    /// Seconds on the clipboard.
    static let lifetime=60.0
    let code:String
    /// Who sent the message, and the phone that got it.
    let source:String;let device:String
    init?(_ v:[String:Any]){
        guard let code=v["code"] as? String,!code.isEmpty else{return nil}
        self.code=code;device=v["deviceName"] as? String ?? "a phone"
        let names=[v["source"],v["app"]].compactMap{$0 as? String}.filter{!$0.isEmpty};source=names.first ?? "a message"
    }
    var notice:String{"\(code) from \(source) is on the clipboard. (\(device))"}
}
