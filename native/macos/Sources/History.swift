import AppKit
import ImageIO

/// Stores each entry in its own encrypted file, so a copy writes one entry and a
/// small index instead of the whole history. Not thread safe: use one queue.
final class HistoryStore: @unchecked Sendable {
    private let vault:Vault
    private var stored:Set<UUID>=[]
    /// Entries that exist but could not be decrypted or decoded. They stay on disk until the history is cleared.
    private(set) var unreadable:[UUID]=[]
    private var folder:URL{vault.root.appendingPathComponent("entries",isDirectory:true)}
    init(vault:Vault){self.vault=vault}
    /// Older versions saved no texts. They are here and not in the entries, so that reading a picture does not write it again.
    private struct Index:Codable{let ids:[UUID];let pins:[Int:UUID];var pictureTexts:[UUID:String]?}
    private func name(_ id:UUID)->String{"entries/"+id.uuidString}
    func load()throws->ClipHistory{
        if let index=try vault.load(Index.self,name:"index"){
            var entries:[ClipEntry]=[];unreadable=[]
            for id in index.ids{do{if let entry=try vault.load(ClipEntry.self,name:name(id),binary:true){entries.append(entry.with(pictureText:index.pictureTexts?[id]))}}catch{unreadable.append(id)}}
            stored=Set(index.ids);try removeOrphans();try vault.remove("history")
            return ClipHistory(entries:entries,pins:index.pins)
        }
        guard let old=try vault.load(ClipHistory.self,name:"history") else{return ClipHistory()}
        // Move the single-file format over; delete it only after the new files read back.
        try save(old)
        for entry in old.entries{guard try vault.load(ClipEntry.self,name:name(entry.id),binary:true)==entry else{throw LocalError.message("History migration could not be verified.")}}
        try vault.remove("history")
        return old
    }
    func save(_ history:ClipHistory)throws{
        let ids=history.entries.map(\.id)+unreadable,current=Set(ids)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true,attributes:[.posixPermissions:0o700])
        for entry in history.entries where !stored.contains(entry.id){try vault.save(entry,name:name(entry.id),binary:true);stored.insert(entry.id)}
        let texts=Dictionary(uniqueKeysWithValues:history.entries.compactMap{entry in entry.pictureText.map{(entry.id,$0)}})
        try vault.save(Index(ids:ids,pins:history.pins,pictureTexts:texts),name:"index")
        for id in stored.subtracting(current){try vault.remove(name(id));stored.remove(id)}
        if ids.isEmpty{try removeOrphans()}
    }
    /// The next save deletes the unreadable entries.
    func forgetUnreadable(){unreadable=[]}
    private func removeOrphans()throws{
        for file in (try? FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)) ?? []{
            guard let id=UUID(uuidString:file.deletingPathExtension().lastPathComponent),stored.contains(id) else{try FileManager.default.removeItem(at:file);continue}
        }
    }
}

/// Search, filter and selection of one history list. The panel and the main window each have their own.
@MainActor
final class HistoryBrowser:ObservableObject {
    static let filters=["All","Text","Image","Rich text","File"]
    @Published var search=""{didSet{refresh()}}
    @Published var filter="All"{didSet{refresh()}}
    @Published var selection:UUID?
    @Published private(set) var shown:[ClipEntry]=[]
    /// ⌘1–9 slot of each numbered row.
    @Published private(set) var slots:[UUID:Int]=[:]
    private var history=ClipHistory()
    var selected:ClipEntry?{shown.first{$0.id==selection} ?? shown.first}
    func update(_ history:ClipHistory){
        let index=shown.firstIndex{$0.id==selection}
        self.history=history;refresh()
        // After a deletion the next item is selected, so that the user can go on from there.
        if !history.entries.contains(where:{$0.id==selection}){selection=shown.isEmpty ? nil:shown[min(index ?? 0,shown.count-1)].id}
    }
    func reset(){search="";filter="All";selection=shown.first?.id}
    func isPinned(_ id:UUID)->Bool{history.slot(of:id) != nil}
    func entry(slot:Int)->ClipEntry?{
        if let id=history.pins[slot]{return history.entries.first{$0.id==id}}
        return shown.first{slots[$0.id]==slot}
    }
    func move(_ step:Int){
        guard !shown.isEmpty else{return}
        let i=shown.firstIndex{$0.id==selection} ?? 0
        selection=shown[max(0,min(shown.count-1,i+step))].id
    }
    private func refresh(){
        let visible=history.entries.filter{(filter=="All"||$0.kind==filter)&&(search.isEmpty||$0.searchText.localizedCaseInsensitiveContains(search)||$0.pictureText?.localizedCaseInsensitiveContains(search)==true||$0.origin.localizedCaseInsensitiveContains(search))}
        (shown,slots)=history.numbered(visible)
    }
}

/// Decodes small previews once, away from the main thread.
enum Thumbnails {
    private static let cache:NSCache<NSString,NSImage>={let c=NSCache<NSString,NSImage>();c.totalCostLimit=48*1024*1024;return c}()
    private static func key(_ entry:ClipEntry,_ pixels:Int)->NSString{"\(entry.id)-\(pixels)" as NSString}
    static func cached(_ entry:ClipEntry,pixels:Int)->NSImage?{cache.object(forKey:key(entry,pixels))}
    static func image(_ entry:ClipEntry,pixels:Int)async->NSImage?{
        if let hit=cached(entry,pixels:pixels){return hit}
        guard let data=entry.parts.first(where:{$0.format=="png"})?.data else{return nil}
        guard let made=await Task.detached(priority:.userInitiated,operation:{decode(data,pixels:pixels)}).value else{return nil}
        let image=NSImage(cgImage:made,size:NSSize(width:made.width,height:made.height))
        cache.setObject(image,forKey:key(entry,pixels),cost:made.bytesPerRow*made.height)
        return image
    }
    /// Checks the declared dimensions before decoding, because the data can come from another device.
    static func decode(_ data:Data,pixels:Int)->CGImage?{
        guard data.starts(with:[137,80,78,71,13,10,26,10]),let source=CGImageSourceCreateWithData(data as CFData,[kCGImageSourceShouldCache:false] as CFDictionary),
              let info=CGImageSourceCopyPropertiesAtIndex(source,0,nil) as? [CFString:Any],
              let w=info[kCGImagePropertyPixelWidth] as? Int,let h=info[kCGImagePropertyPixelHeight] as? Int,
              w>0,h>0,w<=8192,h<=8192,w*h<=16_000_000 else{return nil}
        return CGImageSourceCreateThumbnailAtIndex(source,0,[kCGImageSourceCreateThumbnailFromImageAlways:true,kCGImageSourceThumbnailMaxPixelSize:pixels,kCGImageSourceShouldCacheImmediately:true] as CFDictionary)
    }
}
