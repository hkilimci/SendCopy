import AppKit
import Foundation
import Security
import CryptoKit

enum LocalError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case let .message(s) = self { return s }; return nil }
}
struct ClipPart: Codable, Equatable { let format: String; let data: Data }
struct ClipEntry: Identifiable, Codable, Equatable {
    let id: UUID
    let created: Date
    let origin: String
    let parts: [ClipPart]
    let files: [URL]
    /// Derived once, because lists read these on every redraw and keystroke.
    let title: String
    let searchText: String
    /// Text that was read in the picture; nil until that happened. The history index holds it, not the entry itself.
    private(set) var pictureText: String?
    static let maxPictureText = 10_000
    var needsReading: Bool { pictureText == nil && kind == "Image" }
    private enum CodingKeys: String, CodingKey { case id, created, origin, parts, files }
    init(parts: [ClipPart] = [], files: [URL] = [], origin: String = "This Mac") {
        self.init(id: UUID(), created: Date(), origin: origin, parts: parts, files: files)
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try c.decode(UUID.self, forKey: .id), created: try c.decode(Date.self, forKey: .created), origin: try c.decode(String.self, forKey: .origin),
                  parts: try c.decode([ClipPart].self, forKey: .parts), files: try c.decode([URL].self, forKey: .files))
    }
    private init(id: UUID, created: Date, origin: String, parts: [ClipPart], files: [URL]) {
        self.id = id; self.created = created; self.origin = origin; self.parts = parts; self.files = files
        let kind = Self.kind(parts, files)
        if !files.isEmpty { title = files.map(\.lastPathComponent).joined(separator: ", "); searchText = title; return }
        let text = Self.text(parts, bytes: 4096) ?? ""
        let start = text.drop { $0.isWhitespace }
        title = start.isEmpty ? (kind == "Image" ? "Clipboard image" : kind) : String(start.prefix(180))
        searchText = text.isEmpty ? title : text
    }
    /// Leading text without decoding a large item completely.
    static func text(_ parts: [ClipPart], bytes: Int) -> String? {
        guard let data = parts.first(where: { $0.format == "text" })?.data else { return nil }
        var text = String(decoding: data.prefix(bytes), as: UTF8.self)
        if data.count > bytes, text.last == "\u{FFFD}" { text.removeLast() }
        return text
    }
    func with(pictureText: String?) -> ClipEntry { var copy = self; copy.pictureText = pictureText.map { String($0.prefix(Self.maxPictureText)) }; return copy }
    var size: Int { parts.reduce(0) { $0 + $1.data.count } }
    var kind: String { Self.kind(parts, files) }
    private static func kind(_ parts: [ClipPart], _ files: [URL]) -> String {
        if !files.isEmpty { return "File" }
        if parts.contains(where: { $0.format == "png" }) { return "Image" }
        if parts.contains(where: { ["rtf","html"].contains($0.format) }) { return "Rich text" }
        return "Text"
    }
    var symbol: String { switch kind { case "File": return "doc"; case "Image": return "photo"; case "Rich text": return "text.document"; default: return "text.alignleft" } }
    /// Coarse age for lists; it changes at most once a minute.
    func age(at now: Date) -> String {
        let minutes = max(0, Int(now.timeIntervalSince(created) / 60))
        if minutes < 1 { return "now" }
        if minutes < 60 { return "\(minutes) min" }
        if minutes < 24 * 60 { return "\(minutes / 60) hr" }
        let days = minutes / (24 * 60)
        return days == 1 ? "1 day" : "\(days) days"
    }
    /// Text-only copy for pasting without formatting; nil when there is no text.
    var plain: ClipEntry? { parts.first(where: { $0.format == "text" }).map { ClipEntry(parts: [$0], origin: origin) } }
    func sameContent(_ other: ClipEntry) -> Bool { parts==other.parts && files==other.files }
}
struct ClipHistory: Codable, Equatable {
    private(set) var entries: [ClipEntry] = []
    /// Items that keep their ⌘1–9 slot; keys are 0-based slots.
    private(set) var pins: [Int: UUID] = [:]
    static let maxBytes = 32*1024*1024
    static let maxEntries = 500
    static let slots = 9
    init(entries: [ClipEntry] = [], pins: [Int: UUID] = [:]) {
        self.entries = entries
        let ids = Set(entries.map(\.id))
        self.pins = pins.filter { (0..<Self.slots).contains($0.key) && ids.contains($0.value) }
    }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(entries: try c.decode([ClipEntry].self, forKey: .entries), pins: try c.decodeIfPresent([Int: UUID].self, forKey: .pins) ?? [:])
    }
    func slot(of id: UUID) -> Int? { pins.first { $0.value == id }?.key }
    mutating func insert(_ e: ClipEntry) {
        guard e.size<=Self.maxBytes, !e.parts.isEmpty || !e.files.isEmpty else {return}
        // The same picture has the same text.
        let e=e.pictureText==nil ? e.with(pictureText:entries.first{$0.sameContent(e)}?.pictureText):e
        // Copying a pinned item again replaces the entry, so its pin moves to the new one.
        for old in entries where old.sameContent(e) { if let slot = slot(of: old.id) { pins[slot] = e.id } }
        entries.removeAll{$0.sameContent(e)}; entries.insert(e,at:0)
        // Pinned items do not use up the limits. Otherwise full pins would push out every new item.
        let pinned=Set(pins.values);var count=0,total=0
        entries=entries.filter{item in
            if pinned.contains(item.id){return true}
            count+=1;total+=item.size;return count<=Self.maxEntries && total<=Self.maxBytes
        }
    }
    /// Pins to `slot`, or to the first free one. Does nothing when every slot is taken.
    mutating func pin(_ id: UUID, slot: Int? = nil) {
        guard entries.contains(where: { $0.id == id }), self.slot(of: id) == nil,
              let target = slot ?? (0..<Self.slots).first(where: { pins[$0] == nil }), (0..<Self.slots).contains(target), pins[target] == nil else { return }
        pins[target] = id
    }
    mutating func setPictureText(_ text: String, of id: UUID) {
        if let i = entries.firstIndex(where: { $0.id == id }) { entries[i] = entries[i].with(pictureText: text) }
    }
    mutating func unpin(_ id: UUID) { pins = pins.filter { $0.value != id } }
    mutating func remove(_ id:UUID){entries.removeAll{$0.id==id};unpin(id)}
    /// Deletes unpinned items copied before `date`. Returns whether anything changed.
    mutating func removeOlder(than date:Date)->Bool{
        let pinned=Set(pins.values),before=entries.count
        entries.removeAll{$0.created<date && !pinned.contains($0.id)};return entries.count != before
    }
    /// Pinned items stay until they are unpinned or deleted.
    mutating func clear(){let pinned=Set(pins.values);entries.removeAll{!pinned.contains($0.id)}}
    /// ⌘1–9 for a visible list. A pinned slot always belongs to its item, even when a filter hides it.
    func numbered(_ visible: [ClipEntry]) -> (rows: [ClipEntry], slots: [UUID: Int]) {
        let slotOf = Dictionary(uniqueKeysWithValues: pins.map { ($0.value, $0.key) })
        var free = (0..<Self.slots).filter { pins[$0] == nil }[...], slots: [UUID: Int] = [:], rest: [ClipEntry] = []
        var numbered: [(Int, ClipEntry)] = []
        for entry in visible {
            if let slot = slotOf[entry.id] ?? free.popFirst() { slots[entry.id] = slot; numbered.append((slot, entry)) } else { rest.append(entry) }
        }
        return (numbered.sorted { $0.0 < $1.0 }.map(\.1) + rest, slots)
    }
}
/// The four words of a pairing code, one for each box.
struct PairingWords:Equatable{
    static let count=4
    private(set) var words=Array(repeating:"",count:count)
    var code:String{words.joined(separator:"-")}
    var isComplete:Bool{!words.contains("")}
    /// Puts typed or pasted text into a box. A space or hyphen ends a word, and the rest goes into the next boxes.
    /// Returns the box for the next word, or nil when the user still types this one.
    mutating func enter(_ text:String,at box:Int)->Int?{
        var parts=text.lowercased().split(omittingEmptySubsequences:false){!$0.isLetter}.map(String.init)
        guard parts.count>1 else{words[box]=parts.first ?? "";return nil}
        let isOpen=parts.last=="";parts.removeAll{$0.isEmpty}
        guard !parts.isEmpty else{words[box]="";return nil}
        // A complete code fills all boxes, wherever it was pasted.
        let first=parts.count>=Self.count ? 0:box,last=min(first+parts.count,Self.count)-1
        for (word,part) in zip(first...last,parts){words[word]=part}
        return min(isOpen ? last+1:last,Self.count-1)
    }
}
/// Copied text on its way to the group. It never sends the same text twice in a row, and never sends back what
/// it received: Universal Clipboard can bring a text from one Mac to the other and would start an endless round.
/// Such a text can arrive late, so for them all recent texts count and not only the last one.
struct GroupText {
    /// The relay takes messages of up to 512 KB.
    static let maxBytes=400_000
    private static let maxRecent=20
    /// The oldest one is first.
    private var recent:[String]=[]
    /// The text of an item that was just copied, if the group should get it. `isRemote` means that Universal Clipboard brought it.
    mutating func next(_ entry:ClipEntry,isRemote:Bool=false)->String?{
        guard entry.files.isEmpty,!entry.parts.contains(where:{$0.format=="png"}),
              let text=entry.parts.first(where:{$0.format=="text"}).flatMap({String(data:$0.data,encoding:.utf8)}),
              !text.isEmpty,text != recent.last,!(isRemote && recent.contains(text)),let size=try? JSONEncoder().encode([text]).count,size<=Self.maxBytes else{return nil}
        add(text);return text
    }
    /// The group did not get this text, so the user can copy it again.
    mutating func failed(_ text:String){recent.removeAll{$0==text}}
    private mutating func add(_ text:String){
        recent.removeAll{$0==text};recent.append(text)
        if recent.count>Self.maxRecent{recent.removeFirst()}
    }
    mutating func received(_ entry:ClipEntry){
        if let text=entry.parts.first(where:{$0.format=="text"}).flatMap({String(data:$0.data,encoding:.utf8)}){add(text)}
    }
}
enum ClipboardAccess {
    static let maxPart=16*1024*1024
    /// Files that one item can hold.
    static let maxFiles=100
    static let formats:[(String,NSPasteboard.PasteboardType)]=[("text",.string),("rtf",.rtf),("html",.html),("png",.png)]
    static let privateTypes=Set(["org.nspasteboard.ConcealedType","org.nspasteboard.TransientType","org.nspasteboard.AutoGeneratedType","com.agilebits.onepassword"])
    /// Universal Clipboard marks what comes from another device of the user.
    static let remoteType=NSPasteboard.PasteboardType("com.apple.is-remote-clipboard")
    /// Pasteboard contents read on the main thread; `entry` may convert images and belongs on another queue.
    struct Snapshot:@unchecked Sendable{var parts:[ClipPart]=[];var files:[URL]=[];var tiff:Data?;var hasTooManyFiles=false;var isRemote=false}
    /// Text for another device of the user, such as a pairing code. No clipboard history should keep it, also not the one of SendCopy.
    /// `onlyHere` also keeps it away from Universal Clipboard.
    /// Returns the change of the clipboard that has it.
    @discardableResult static func writePrivate(_ text:String,to board:NSPasteboard = .general,onlyHere:Bool=false)->Int{
        let item=NSPasteboardItem();item.setString(text,forType:.string);item.setString("",forType:NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        let change=onlyHere ? board.prepareForNewContents(with:.currentHostOnly):board.clearContents()
        board.writeObjects([item]);return change
    }
    static func capture(_ board:NSPasteboard)->ClipEntry?{read(board).flatMap(entry)}
    static func read(_ board:NSPasteboard)->Snapshot?{
        guard let items=board.pasteboardItems,!items.contains(where:{$0.types.contains(where:{privateTypes.contains($0.rawValue)})}) else{return nil}
        if let urls=board.readObjects(forClasses:[NSURL.self],options:[.urlReadingFileURLsOnly:true]) as? [URL],!urls.isEmpty{
            // A part of the files would look complete in the history.
            return urls.count>maxFiles ? Snapshot(hasTooManyFiles:true):Snapshot(files:urls)
        }
        guard let item=items.first else{return nil};var parts:[ClipPart]=[]
        for (format,type) in formats {
            let data:Data?
            if format=="text" || format=="html" {data=item.string(forType:type).map{Data($0.utf8)}}
            else{data=item.data(forType:type)}
            if let data,!data.isEmpty,data.count<=maxPart{parts.append(ClipPart(format:format,data:data))}
        }
        let hasPNG=parts.contains{$0.format=="png"}
        return Snapshot(parts:parts,tiff:hasPNG ? nil:item.data(forType:.tiff),isRemote:items.contains{$0.types.contains(remoteType)})
    }
    static func entry(_ snapshot:Snapshot)->ClipEntry?{
        if !snapshot.files.isEmpty{return ClipEntry(files:snapshot.files)}
        var parts=snapshot.parts
        if let tiff=snapshot.tiff,tiff.count<=maxPart,
           let image=NSBitmapImageRep(data:tiff),image.pixelsWide>0,image.pixelsHigh>0,image.pixelsWide<=8192,image.pixelsHigh<=8192,
           image.pixelsWide*image.pixelsHigh<=16_000_000,let png=image.representation(using:.png,properties:[:]),png.count<=maxPart {
            parts.append(ClipPart(format:"png",data:png))
        }
        guard !parts.isEmpty,parts.reduce(0,{$0+$1.data.count})<=ClipHistory.maxBytes else{return nil}
        return ClipEntry(parts:parts)
    }
    static func restore(_ e:ClipEntry,to board:NSPasteboard)->Bool{
        if !e.files.isEmpty{
            guard e.files.allSatisfy({$0.isFileURL}) else{return false}
            board.clearContents();return board.writeObjects(e.files.map{$0 as NSURL})
        }
        let item=NSPasteboardItem();var wrote=false
        for(format,type)in formats{
            guard let data=e.parts.first(where:{$0.format==format})?.data else{continue}
            if format=="text" || format=="html"{if let s=String(data:data,encoding:.utf8){wrote=item.setString(s,forType:type)||wrote}}
            else{wrote=item.setData(data,forType:type)||wrote}
        }
        guard wrote else{return false};board.clearContents();return board.writeObjects([item])
    }
}
enum Secrets {
    static let service="com.azrapps.sendcopy.native"
    static func query(_ account:String)->[String:Any]{[kSecClass as String:kSecClassGenericPassword,kSecAttrService as String:service,kSecAttrAccount as String:account]}
    static func read(_ account:String)throws->Data?{
        var q=query(account);q[kSecReturnData as String]=true;q[kSecMatchLimit as String]=kSecMatchLimitOne
        var result:CFTypeRef?;let status=SecItemCopyMatching(q as CFDictionary,&result)
        if status==errSecItemNotFound{return nil}
        guard status==errSecSuccess,let data=result as? Data else{throw LocalError.message("Keychain read failed (\(status)).")};return data
    }
    static func write(_ data:Data,account:String)throws{
        let q=query(account);let status=SecItemUpdate(q as CFDictionary,[kSecValueData as String:data] as CFDictionary)
        if status==errSecItemNotFound{
            var item=q;item[kSecValueData as String]=data;let added=SecItemAdd(item as CFDictionary,nil)
            guard added==errSecSuccess else{throw LocalError.message("Keychain write failed (\(added)).")}
        }else if status != errSecSuccess{throw LocalError.message("Keychain update failed (\(status)).")}
    }
    static func remove(_ account:String)throws{
        let status=SecItemDelete(query(account) as CFDictionary)
        guard status==errSecSuccess || status==errSecItemNotFound else{throw LocalError.message("Keychain delete failed (\(status)).")}
    }
    /// The secret of this device. The core makes all its keys from it and encrypts its state with it.
    static func seed()throws->Data{
        if let seed=try read("device-seed"){guard seed.count==32 else{throw LocalError.message("Invalid device key.")};return seed}
        guard let seed=SendCopyCore.generateSeed() else{throw LocalError.message("Rust key generation failed.")}
        try write(seed,account:"device-seed");return seed
    }
}
final class Vault {
    let root:URL;let key:SymmetricKey
    init(root:URL,key:SymmetricKey)throws{self.root=root;self.key=key;try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])}
    static func open()throws->Vault{
        let base=try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
        let root=base.appendingPathComponent("SendCopyNative",isDirectory:true);let key:SymmetricKey
        if let b=try Secrets.read("vault-key"){guard b.count==32 else{throw LocalError.message("Invalid vault key.")};key=SymmetricKey(data:b)}
        else{
            if ["history.enc","index.enc","open-transfers.enc"].contains(where:{FileManager.default.fileExists(atPath:root.appendingPathComponent($0).path)}){throw LocalError.message("Vault key missing; existing data preserved.")}
            key=SymmetricKey(size:.bits256);try Secrets.write(key.withUnsafeBytes{Data($0)},account:"vault-key")
        }
        return try Vault(root:root,key:key)
    }
    /// `binary` avoids the base64 overhead of JSON for clipboard data.
    func save<T:Encodable>(_ v:T,name:String,binary:Bool=false)throws{
        let plist=PropertyListEncoder();plist.outputFormat = .binary
        guard let b=try AES.GCM.seal(binary ? plist.encode(v):JSONEncoder().encode(v),using:key).combined else{throw LocalError.message("Encryption failed.")}
        let path=root.appendingPathComponent(name+".enc");try b.write(to:path,options:.atomic);try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:path.path)
    }
    func load<T:Decodable>(_ type:T.Type,name:String,binary:Bool=false)throws->T?{
        let path=root.appendingPathComponent(name+".enc");guard FileManager.default.fileExists(atPath:path.path) else{return nil}
        let plain=try AES.GCM.open(AES.GCM.SealedBox(combined:Data(contentsOf:path)),using:key)
        return binary ? try PropertyListDecoder().decode(type,from:plain):try JSONDecoder().decode(type,from:plain)
    }
    /// The core keeps its state here. A backup without the key from the Keychain would be worth nothing, and with it a second device with the same keys.
    func coreFolder()throws->URL{
        var folder=root.appendingPathComponent("core",isDirectory:true)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        var values=URLResourceValues();values.isExcludedFromBackup=true;try folder.setResourceValues(values);return folder
    }
    func remove(_ name:String)throws{let path=root.appendingPathComponent(name+".enc");if FileManager.default.fileExists(atPath:path.path){try FileManager.default.removeItem(at:path)}}
    func workdir(_ id:String)throws->URL{
        guard UUID(uuidString:id) != nil else{throw LocalError.message("Invalid transfer ID.")}
        let dir=root.appendingPathComponent("staging",isDirectory:true).appendingPathComponent(id,isDirectory:true)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700]);return dir
    }
}
