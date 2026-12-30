import AppKit
import Carbon

/// Keyboard commands of the quick paste panel. The search field keeps focus, so
/// the panel intercepts these before the field editor sees them. The two delete keys (⌦ and ⌘⌫) belong to the field while it
/// has text to delete. ⌫ alone always does, because somebody who clears the search would otherwise delete items too.
enum PanelKey:Equatable {
    case up,down,paste,pastePlain,copy,preview,cancel,delete(forward:Bool),quick(Int)
    private static let digits=[kVK_ANSI_1,kVK_ANSI_2,kVK_ANSI_3,kVK_ANSI_4,kVK_ANSI_5,kVK_ANSI_6,kVK_ANSI_7,kVK_ANSI_8,kVK_ANSI_9]
    init?(keyCode:UInt16,modifiers:NSEvent.ModifierFlags){
        let code=Int(keyCode),mods=modifiers.intersection([.command,.shift,.option,.control])
        switch (code,mods){
        case (kVK_UpArrow,[]):self = .up
        case (kVK_DownArrow,[]):self = .down
        case (kVK_Return,[]),(kVK_ANSI_KeypadEnter,[]):self = .paste
        case (kVK_Return,.shift),(kVK_ANSI_KeypadEnter,.shift):self = .pastePlain
        case (kVK_Return,.command),(kVK_ANSI_KeypadEnter,.command):self = .copy
        case (kVK_Tab,[]):self = .preview
        case (kVK_Escape,[]):self = .cancel
        case (kVK_ForwardDelete,[]):self = .delete(forward:true)
        case (kVK_Delete,.command):self = .delete(forward:false)
        case (_,.command):
            guard let i=Self.digits.firstIndex(of:code) else{return nil};self = .quick(i)
        default:return nil
        }
    }
}

/// A key panel that does not activate SendCopy: the app being pasted into stays frontmost.
final class QuickPanel:NSPanel {
    var onKey:((NSEvent)->Bool)?
    override var canBecomeKey:Bool{true}
    override func sendEvent(_ event:NSEvent){
        if event.type == .keyDown,onKey?(event)==true{return}
        super.sendEvent(event)
    }
    override func performKeyEquivalent(with event:NSEvent)->Bool{
        if event.type == .keyDown,onKey?(event)==true{return true}
        return super.performKeyEquivalent(with:event)
    }
}

@MainActor
enum DirectPaste {
    #if SENDCOPY_STORE
    static var allowed:Bool{false}
    static func request(){}
    static func openSettings()async{}
    static func send(to target:NSRunningApplication,while isReady:()->Bool)async->Bool{false}
    #else
    /// Accessibility comes first: a running app hears at once when the user allows it there. The answer to the
    /// second question can stay "no" until SendCopy starts again.
    static var allowed:Bool{AXIsProcessTrusted() || CGPreflightPostEventAccess()}
    /// Shows the system prompt if macOS has not asked yet, and puts SendCopy into the list.
    static func request(){_=AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String:true] as CFDictionary)}
    static func openSettings()async{
        guard !allowed else{return}
        // macOS ties the permission to the signature. An entry of a copy with another signature looks allowed in
        // the list, but does not count for this one, and switching it off and on does not change that.
        if let id=Bundle.main.bundleIdentifier{await Task.detached{for service in ["Accessibility","PostEvent"]{forget(service,of:id)}}.value}
        request()
        if let url=URL(string:"x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"){NSWorkspace.shared.open(url)}
    }
    private nonisolated static func forget(_ service:String,of id:String){
        let tool=Process();tool.executableURL=URL(fileURLWithPath:"/usr/bin/tccutil");tool.arguments=["reset",service,id]
        tool.standardOutput=FileHandle.nullDevice;tool.standardError=FileHandle.nullDevice
        // Without this step a new entry still works for everybody who has no old one.
        if (try? tool.run()) != nil{tool.waitUntilExit()}
    }
    /// Sends Command-V once `target` is frontmost again. Never posts into any other app, and nothing if `isReady` says no
    /// by then: something else can have come to the clipboard.
    static func send(to target:NSRunningApplication,while isReady:()->Bool)async->Bool{
        if NSWorkspace.shared.frontmostApplication?.processIdentifier != target.processIdentifier{target.activate(options:[])}
        for _ in 0..<25{
            // Also gives the window server time to return key focus after the panel closes.
            try? await Task.sleep(nanoseconds:40_000_000)
            guard !target.isTerminated else{return false}
            if NSWorkspace.shared.frontmostApplication?.processIdentifier==target.processIdentifier{return isReady() && post()}
        }
        return false
    }
    private static func post()->Bool{
        // V moves on layouts such as Turkish F and Dvorak.
        let source=CGEventSource(stateID:.privateState),key=KeyLayout.code(for:"v",command:true) ?? CGKeyCode(kVK_ANSI_V)
        guard let down=CGEvent(keyboardEventSource:source,virtualKey:key,keyDown:true),
              let up=CGEvent(keyboardEventSource:source,virtualKey:key,keyDown:false) else{return false}
        down.flags = .maskCommand;up.flags = .maskCommand
        down.post(tap:.cgSessionEventTap);up.post(tap:.cgSessionEventTap)
        return true
    }
    #endif
}
