import AppKit
import Carbon

/// Reads the active keyboard layout; key positions differ between layouts.
enum KeyLayout {
    static func character(_ code:UInt16,shift:Bool=false,command:Bool=false)->String?{
        guard let input=TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw=TISGetInputSourceProperty(input,kTISPropertyUnicodeKeyLayoutData) else{return nil}
        let data=Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        return data.withUnsafeBytes{buffer in
            guard let layout=buffer.bindMemory(to:UCKeyboardLayout.self).baseAddress else{return nil}
            var dead:UInt32=0,length=0,chars=[UniChar](repeating:0,count:4)
            let modifiers=UInt32(((shift ? shiftKey:0)|(command ? cmdKey:0))>>8)&0xff
            let status=UCKeyTranslate(layout,code,UInt16(kUCKeyActionDown),modifiers,UInt32(LMGetKbdType()),
                                      OptionBits(kUCKeyTranslateNoDeadKeysMask),&dead,chars.count,&length,&chars)
            return status==noErr && length>0 ? String(utf16CodeUnits:chars,count:length):nil
        }
    }
    static func code(for text:String,shift:Bool=false,command:Bool=false)->UInt16?{
        (0..<UInt16(128)).first{character($0,shift:shift,command:command)?.lowercased()==text}
    }
}

/// Global shortcut that opens the panel.
struct Shortcut:Equatable {
    let keyCode:UInt16
    let modifiers:NSEvent.ModifierFlags
    private static let allowed:NSEvent.ModifierFlags=[.command,.shift,.option,.control]
    private static let storeKey="sendcopy.shortcut"
    private static let functionKeys=[kVK_F1,kVK_F2,kVK_F3,kVK_F4,kVK_F5,kVK_F6,kVK_F7,kVK_F8,kVK_F9,kVK_F10,kVK_F11,kVK_F12,kVK_F13,kVK_F14,kVK_F15,kVK_F16,kVK_F17,kVK_F18,kVK_F19,kVK_F20]
    private static let names=[kVK_Space:"Space",kVK_Return:"↩",kVK_ANSI_KeypadEnter:"⌤",kVK_Tab:"⇥",kVK_Delete:"⌫",kVK_ForwardDelete:"⌦",kVK_Escape:"⎋",
                              kVK_LeftArrow:"←",kVK_RightArrow:"→",kVK_UpArrow:"↑",kVK_DownArrow:"↓",kVK_Home:"↖",kVK_End:"↘",kVK_PageUp:"⇞",kVK_PageDown:"⇟"]
    init(keyCode:UInt16,modifiers:NSEvent.ModifierFlags){self.keyCode=keyCode;self.modifiers=modifiers.intersection(Self.allowed)}
    /// Control and the key that types a double quote. Shift is added on layouts that need it for the quote.
    static var standard:Shortcut{
        if let code=KeyLayout.code(for:"\""){return Shortcut(keyCode:code,modifiers:.control)}
        return Shortcut(keyCode:KeyLayout.code(for:"\"",shift:true) ?? UInt16(kVK_ANSI_Quote),modifiers:[.control,.shift])
    }
    /// Command alone would take over keys such as ⌘V in every app, and bare keys would block typing.
    var isUsable:Bool{
        if Self.functionKeys.contains(Int(keyCode)){return true}
        return modifiers.contains(.control) || (modifiers.contains(.command) && !modifiers.isDisjoint(with:[.shift,.option]))
    }
    var carbonModifiers:UInt32{
        var value=0
        if modifiers.contains(.command){value|=cmdKey};if modifiers.contains(.shift){value|=shiftKey}
        if modifiers.contains(.option){value|=optionKey};if modifiers.contains(.control){value|=controlKey}
        return UInt32(value)
    }
    var label:String{
        var text=""
        if modifiers.contains(.control){text+="⌃"};if modifiers.contains(.option){text+="⌥"}
        if modifiers.contains(.shift){text+="⇧"};if modifiers.contains(.command){text+="⌘"}
        if let i=Self.functionKeys.firstIndex(of:Int(keyCode)){return text+"F\(i+1)"}
        return text+(Self.names[Int(keyCode)] ?? KeyLayout.character(keyCode)?.uppercased() ?? "Key \(keyCode)")
    }
    static func load(_ defaults:UserDefaults = .standard)->Shortcut{
        guard let saved=defaults.dictionary(forKey:storeKey) as? [String:Int],let code=saved["key"].flatMap(UInt16.init(exactly:)),let raw=saved["modifiers"].flatMap(UInt.init(exactly:)) else{return standard}
        let shortcut=Shortcut(keyCode:code,modifiers:NSEvent.ModifierFlags(rawValue:raw))
        return shortcut.isUsable ? shortcut:standard
    }
    func save(_ defaults:UserDefaults = .standard){defaults.set(["key":Int(keyCode),"modifiers":Int(modifiers.rawValue)],forKey:Self.storeKey)}
    static func reset(_ defaults:UserDefaults = .standard){defaults.removeObject(forKey:storeKey)}
}
