#if !SENDCOPY_STORE
import AppKit

/// Answers `sendcopy-mcp`, the program inside this app that AI agents on this Mac run. Each question is a
/// connection of its own: one line of JSON comes in, and one goes back.
final class AgentServer:@unchecked Sendable{
    typealias Answer=([String:Any])async throws->Any
    private static let limit=4<<20
    private let path:String,answer:Answer
    private let queue=DispatchQueue(label:"sendcopy.agents"),readers=DispatchQueue(label:"sendcopy.agents.readers",attributes:.concurrent)
    private var source:DispatchSourceRead?
    init(path:String,answer:@escaping Answer){self.path=path;self.answer=answer}
    deinit{stop()}
    func start()throws{
        stop()
        var address=sockaddr_un();address.sun_family=sa_family_t(AF_UNIX)
        let name=Array(path.utf8)
        guard name.count<MemoryLayout.size(ofValue:address.sun_path) else{throw LocalError.message("The folder of SendCopy has a name that is too long for AI agents.")}
        withUnsafeMutableBytes(of:&address.sun_path){$0.copyBytes(from:name)}
        // An earlier start can have left it behind.
        unlink(path)
        let listener=socket(AF_UNIX,SOCK_STREAM,0)
        let bound=withUnsafePointer(to:&address){$0.withMemoryRebound(to:sockaddr.self,capacity:1){Darwin.bind(listener,$0,socklen_t(MemoryLayout<sockaddr_un>.size))}}
        guard bound==0,chmod(path,0o600)==0,listen(listener,16)==0 else{
            let problem=String(cString:strerror(errno));if listener>=0{close(listener)}
            throw LocalError.message("AI agents cannot connect: \(problem).")
        }
        _=fcntl(listener,F_SETFD,FD_CLOEXEC)
        let source=DispatchSource.makeReadSource(fileDescriptor:listener,queue:queue)
        source.setEventHandler{[weak self] in let client=accept(listener,nil,nil);if client>=0{self?.serve(client)}}
        source.setCancelHandler{close(listener)}
        source.resume();self.source=source
    }
    func stop(){if let source{source.cancel();unlink(path)};source=nil}
    private func serve(_ client:Int32){
        var user=uid_t(),group=gid_t(),wait=timeval(tv_sec:10,tv_usec:0),on:Int32=1
        guard getpeereid(client,&user,&group)==0,user==getuid() else{close(client);return}
        _=fcntl(client,F_SETFD,FD_CLOEXEC)
        setsockopt(client,SOL_SOCKET,SO_NOSIGPIPE,&on,socklen_t(MemoryLayout<Int32>.size))
        for option in [SO_RCVTIMEO,SO_SNDTIMEO]{setsockopt(client,SOL_SOCKET,option,&wait,socklen_t(MemoryLayout<timeval>.size))}
        let answer=answer
        readers.async{
            guard let request=Self.request(client) else{close(client);return}
            Task{
                var reply:[String:Any]
                do{reply=["ok":true,"value":try await answer(request)]}catch{reply=["ok":false,"message":error.localizedDescription]}
                if !JSONSerialization.isValidJSONObject(reply){reply=["ok":false,"message":"Invalid answer."]}
                let line=((try? JSONSerialization.data(withJSONObject:reply)) ?? Data())+Data("\n".utf8)
                try? FileHandle(fileDescriptor:client,closeOnDealloc:false).write(contentsOf:line)
                close(client)
            }
        }
    }
    private static func request(_ client:Int32)->[String:Any]?{
        var line=Data(),part=[UInt8](repeating:0,count:64<<10)
        while line.last != 0x0A{
            let count=read(client,&part,part.count)
            guard count>0,line.count+count<=limit else{return nil}
            line.append(contentsOf:part[..<count])
        }
        return (try? JSONSerialization.jsonObject(with:line)) as? [String:Any]
    }
}

enum AgentFiles{
    /// Copy from the descriptor we checked. The queue must never reopen the user's path.
    static func stage(_ path:String,in folders:[String],to destination:URL)throws->String{
        let file=try allowed(path,in:folders)
        let refused=LocalError.message("Choose a non-empty regular file in an allowed folder.")
        let source=open(file.path,O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard source>=0 else{throw refused}
        defer{close(source)}
        var info=stat(),name=[CChar](repeating:0,count:Int(MAXPATHLEN))
        guard fstat(source,&info)==0,info.st_mode & S_IFMT == S_IFREG,info.st_nlink==1,info.st_size>0,
              name.withUnsafeMutableBufferPointer({fcntl(source,F_GETPATH,$0.baseAddress!)})==0,
              String(cString:name).utf8.elementsEqual(file.path.utf8) else{throw refused}
        let copy=open(destination.path,O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC,0o600)
        guard copy>=0 else{throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)}
        defer{close(copy)}
        guard fcopyfile(source,copy,nil,copyfile_flags_t(COPYFILE_DATA))==0 else{
            throw POSIXError(POSIXErrorCode(rawValue:errno) ?? .EIO)
        }
        guard try FileRules.check(destination)==info.st_size else{throw refused}
        return file.lastPathComponent
    }
    /// The real place of a file that an agent may send. A link inside an allowed folder does not lead out of it.
    static func allowed(_ path:String,in folders:[String])throws->URL{
        guard path.hasPrefix("/"),!path.utf8.contains(0) else{throw LocalError.message("The path of the file has to be absolute.")}
        // The same answer for a missing file, so an agent cannot look for files outside the folders.
        guard let file=real(path),folders.contains(where:{file.utf8.starts(with:($0=="/" ? $0:$0+"/").utf8)}) else{
            throw LocalError.message("There is no such file in a folder that the user allows. These are allowed: \(folders.joined(separator:", ")).")
        }
        return URL(fileURLWithPath:file)
    }
    static func real(_ path:String)->String?{
        guard let found=realpath(path,nil) else{return nil}
        defer{free(found)};return String(cString:found)
    }
}

/// How agents find the program inside this app.
enum AgentProgram{
    static var path:String{Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/sendcopy-mcp").path}
    /// From a disk image, or from the place where macOS starts a download, the path is gone later.
    static var isInPlace:Bool{!path.hasPrefix("/Volumes/") && !path.contains("/AppTranslocation/")}
    static func command(_ agent:String)->String{"\(agent) sendcopy -- '\(path.replacingOccurrences(of:"'",with:"'\\''"))'"}
}

/// The settings file of Claude Desktop. Claude reads it when it starts.
struct ClaudeDesktop{
    static let bundle="com.anthropic.claudefordesktop"
    var file=FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")
    func isConnected(to program:String)->Bool{
        let servers=(try? read())?["mcpServers"] as? [String:Any]
        return (servers?["sendcopy"] as? [String:Any])?["command"] as? String==program
    }
    func connect(_ program:String)throws{try change{$0["sendcopy"]=["command":program]}}
    func disconnect()throws{try change{$0["sendcopy"]=nil}}
    private func change(_ edit:(inout [String:Any])->Void)throws{
        var settings=try read()
        guard var servers=(settings["mcpServers"] ?? [String:Any]()) as? [String:Any] else{throw Self.unreadable}
        edit(&servers);settings["mcpServers"]=servers
        let target=file.resolvingSymlinksInPath(),manager=FileManager.default
        let rights=(try? manager.attributesOfItem(atPath:target.path))?[.posixPermissions] ?? 0o600
        try manager.createDirectory(at:target.deletingLastPathComponent(),withIntermediateDirectories:true)
        try JSONSerialization.data(withJSONObject:settings,options:[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]).write(to:target,options:.atomic)
        try manager.setAttributes([.posixPermissions:rights],ofItemAtPath:target.path)
    }
    /// Other settings are in the file too, so nothing is written when it is not clear what it says.
    private func read()throws->[String:Any]{
        let data:Data
        do{data=try Data(contentsOf:file)}catch CocoaError.fileReadNoSuchFile{return [:]}
        if data.allSatisfy({[0x09,0x0A,0x0D,0x20].contains($0)}){return [:]}
        guard let settings=(try? JSONSerialization.jsonObject(with:data)) as? [String:Any] else{throw Self.unreadable}
        return settings
    }
    private static let unreadable=LocalError.message("SendCopy cannot read the settings of Claude, so it did not change them.")
}
#endif
