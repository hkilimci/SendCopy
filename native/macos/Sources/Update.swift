// The Mac App Store updates its own copies and does not allow an app to replace itself.
#if !SENDCOPY_STORE
import AppKit
import CryptoKit
import Foundation
import Security

/// A version such as `1.4.2`. A tag can start with `v`. Tags of test versions, such as `1.5.0-beta`, are not versions.
struct AppVersion:Comparable,CustomStringConvertible{
    let parts:[Int]
    init?(_ text:String){
        let fields=(text.hasPrefix("v") ? text.dropFirst():Substring(text)).split(separator:".",omittingEmptySubsequences:false)
        let parts=fields.compactMap{$0.allSatisfy{$0.isASCII && $0.isNumber} ? Int($0):nil}
        guard (1...4).contains(fields.count),parts.count==fields.count else{return nil}
        self.parts=parts
    }
    var description:String{parts.map(String.init).joined(separator:".")}
    /// `1.2` and `1.2.0` are the same version.
    private var full:[Int]{parts+Array(repeating:0,count:4-parts.count)}
    static func ==(a:AppVersion,b:AppVersion)->Bool{a.full==b.full}
    static func <(a:AppVersion,b:AppVersion)->Bool{a.full.lexicographicallyPrecedes(b.full)}
}

enum UpdateProblem:LocalizedError,Equatable{
    case offline,busy(Date?),unreadable,download,damaged,untrusted,incompatible,install,incomplete
    var errorDescription:String?{
        switch self{
        case .offline:return "GitHub cannot be reached. Check the internet connection."
        case .busy(let end):return "GitHub accepts no more requests from this network for now. Try again "+(end.map{"after \($0.formatted(date:.omitted,time:.shortened))."} ?? "later.")
        case .unreadable:return "GitHub gave an answer that SendCopy does not understand."
        case .download:return "The download failed. Try again."
        case .damaged:return "The download is damaged. Try again."
        case .untrusted:return "The download is not signed by the developer of SendCopy, so it was not installed."
        case .incompatible:return "The new version does not run on this Mac."
        case .install:return "The new version could not be installed. This version stays."
        case .incomplete:return "The new version could not be installed. Download SendCopy again from its page on GitHub."
        }
    }
}

/// A published version for this Mac.
struct Release:Equatable{
    static let latest=URL(string:"https://api.github.com/repos/hkilimci/SendCopy/releases/latest")!
    #if arch(arm64)
    static let architecture="arm64"
    #else
    static let architecture="x86_64"
    #endif
    let version:AppVersion
    let page:URL
    let image:URL
    let size:Int
    /// Lowercase hexadecimal SHA-256 of the disk image.
    let checksum:String

    private struct Answer:Decodable{
        struct Asset:Decodable{let name:String;let size:Int;let digest:String?;let browser_download_url:URL}
        let tag_name:String;let draft:Bool;let prerelease:Bool;let html_url:URL;let assets:[Asset]
    }
    /// Nil when the release has nothing for this Mac.
    static func read(_ data:Data)throws->Release?{
        guard let answer=try? JSONDecoder().decode(Answer.self,from:data) else{throw UpdateProblem.unreadable}
        guard !answer.draft,!answer.prerelease,let version=AppVersion(answer.tag_name),
              let asset=answer.assets.first(where:{$0.name.hasSuffix("-macos-\(architecture).dmg")}),
              let digest=asset.digest?.lowercased(),digest.hasPrefix("sha256:"),
              answer.html_url.scheme=="https",asset.browser_download_url.scheme=="https" else{return nil}
        let checksum=String(digest.dropFirst(7))
        guard checksum.count==64,checksum.allSatisfy(\.isHexDigit) else{return nil}
        return Release(version:version,page:answer.html_url,image:asset.browser_download_url,size:asset.size,checksum:checksum)
    }
    /// Asks GitHub. The request says only which program asks.
    static func newest()async throws->Release?{
        var request=URLRequest(url:latest,cachePolicy:.reloadIgnoringLocalCacheData,timeoutInterval:30)
        request.setValue("application/vnd.github+json",forHTTPHeaderField:"Accept")
        request.setValue("SendCopy",forHTTPHeaderField:"User-Agent")
        let session=URLSession(configuration:.ephemeral);defer{session.finishTasksAndInvalidate()}
        let answer:(Data,URLResponse)
        do{answer=try await session.data(for:request)}
        catch let error as URLError{throw error.code == .cancelled ? CancellationError():UpdateProblem.offline}
        guard let response=answer.1 as? HTTPURLResponse else{throw UpdateProblem.unreadable}
        switch response.statusCode{
        case 200:return try read(answer.0)
        // There is no release yet.
        case 404:return nil
        case 403,429:throw UpdateProblem.busy(response.value(forHTTPHeaderField:"X-RateLimit-Reset").flatMap(TimeInterval.init).map(Date.init(timeIntervalSince1970:)))
        default:throw UpdateProblem.unreadable
        }
    }
}

/// Replaces this copy of the app with a newer one. Only a copy with the signature of the developer can do it,
/// and only a disk image and an app with the same signature are accepted.
struct UpdateInstaller{
    let app:URL
    /// The identifier and the team that signed this copy.
    let identifier:String,team:String

    /// Nil for a copy that was built on this Mac and not published.
    init?(app:URL=Bundle.main.bundleURL){
        var code:SecStaticCode?,information:CFDictionary?
        guard SecStaticCodeCreateWithPath(app as CFURL,[],&code)==errSecSuccess,let code,
              SecCodeCopySigningInformation(code,SecCSFlags(rawValue:kSecCSSigningInformation),&information)==errSecSuccess,
              let values=information as? [String:Any],
              let identifier=values[kSecCodeInfoIdentifier as String] as? String,let team=values[kSecCodeInfoTeamIdentifier as String] as? String,
              let requirement=Self.requirement(identifier,team),
              // macOS checked the resources when it started the app.
              Self.accepts(code,requirement,SecCSFlags(rawValue:kSecCSDoNotValidateResources)) else{return nil}
        self.app=app;self.identifier=identifier;self.team=team
    }

    /// False on a disk image, for a copy that macOS runs from a hidden place, and in a folder that the user cannot change.
    var canReplace:Bool{
        let files=FileManager.default
        return !app.path.contains("/AppTranslocation/") && files.isWritableFile(atPath:app.path) && files.isWritableFile(atPath:app.deletingLastPathComponent().path)
    }

    /// The new copy is in place, and the previous one waits in `folder` until the new one runs.
    struct Installed{let previous:URL,folder:URL}

    func install(_ release:Release,progress:@escaping @Sendable (Double)->Void)async throws->Installed{
        let files=FileManager.default
        // On the volume of the app, so that both copies can change places in one step.
        guard let folder=try? files.url(for:.itemReplacementDirectory,in:.userDomainMask,appropriateFor:app,create:true) else{throw UpdateProblem.install}
        do{
            let image=folder.appendingPathComponent("SendCopy.dmg")
            try await UpdateDownload.run(release.image,to:image,progress:progress)
            guard try Self.checksum(of:image)==release.checksum else{throw UpdateProblem.damaged}
            try verify(image,as:identifier+".dmg")
            let copy=folder.appendingPathComponent("SendCopy.app",isDirectory:true)
            try await Self.copyApp(from:image,to:copy)
            try verify(copy,as:identifier)
            try Self.check(copy,is:release.version)
            Self.removeMark(from:copy)
            try Task.checkCancellation()
            return Installed(previous:try Self.swap(app,copy,folder:folder),folder:folder)
        }catch{
            // After an incomplete exchange the folder has the only good copy.
            if error as? UpdateProblem != .incomplete{try? files.removeItem(at:folder)}
            throw error
        }
    }
    func finish(_ installed:Installed){try? FileManager.default.removeItem(at:installed.folder)}
    /// Puts the previous copy back.
    func revert(_ installed:Installed)throws{
        _=try Self.swap(app,installed.previous,folder:installed.folder)
        finish(installed)
    }

    // MARK: Signature

    static func requirement(_ identifier:String,_ team:String)->String?{
        guard [identifier,team].allSatisfy({!$0.isEmpty && $0.allSatisfy{$0.isASCII && ($0.isLetter || $0.isNumber || $0=="-" || $0==".")}}) else{return nil}
        // The numbers stand for certificates with which Apple lets a developer sign apps outside the App Store.
        return "anchor apple generic and identifier \"\(identifier)\" and certificate 1[field.1.2.840.113635.100.6.2.6]"
            + " and certificate leaf[field.1.2.840.113635.100.6.1.13] and certificate leaf[subject.OU] = \"\(team)\""
    }
    private static func accepts(_ code:SecStaticCode,_ text:String,_ flags:SecCSFlags)->Bool{
        var requirement:SecRequirement?
        guard SecRequirementCreateWithString(text as CFString,[],&requirement)==errSecSuccess,let requirement else{return false}
        return SecStaticCodeCheckValidity(code,flags,requirement)==errSecSuccess
    }
    func verify(_ file:URL,as identifier:String)throws{
        var code:SecStaticCode?
        guard let requirement=Self.requirement(identifier,team),SecStaticCodeCreateWithPath(file as CFURL,[],&code)==errSecSuccess,let code,
              Self.accepts(code,requirement,SecCSFlags(rawValue:kSecCSCheckAllArchitectures|kSecCSStrictValidate|kSecCSCheckNestedCode)) else{throw UpdateProblem.untrusted}
    }

    // MARK: Files

    static func checksum(of file:URL)throws->String{
        let handle=try FileHandle(forReadingFrom:file);defer{try? handle.close()}
        var hash=SHA256()
        while let part=try handle.read(upToCount:1<<20),!part.isEmpty{hash.update(data:part)}
        return hash.finalize().map{String(format:"%02x",$0)}.joined()
    }
    /// An older version with a good signature could bring back a mistake that is already corrected.
    static func check(_ app:URL,is version:AppVersion)throws{
        guard let info=NSDictionary(contentsOf:app.appendingPathComponent("Contents/Info.plist")),
              let found=(info["CFBundleShortVersionString"] as? String).flatMap(AppVersion.init),found==version else{throw UpdateProblem.untrusted}
        let system=ProcessInfo.processInfo.operatingSystemVersion
        if let minimum=(info["LSMinimumSystemVersion"] as? String).flatMap(AppVersion.init),
           let current=AppVersion("\(system.majorVersion).\(system.minorVersion).\(system.patchVersion)"),current<minimum{throw UpdateProblem.incompatible}
    }
    /// macOS marks what this app downloads. It would ask about the marked copy and start it from a hidden place, where it could
    /// not update itself again. Only call this after the checks.
    static func removeMark(from app:URL){
        let files=FileManager.default.enumerator(at:app,includingPropertiesForKeys:nil)?.compactMap{$0 as? URL} ?? []
        for file in [app]+files{removexattr(file.path,"com.apple.quarantine",XATTR_NOFOLLOW)}
    }
    /// Copies the only app of the disk image. Nothing in the image is started.
    static func copyApp(from image:URL,to copy:URL)async throws{
        let files=FileManager.default
        // macOS can refuse to read a volume inside the folder for the exchange.
        let volume=files.temporaryDirectory.appendingPathComponent("sendcopy-update-\(UUID().uuidString)",isDirectory:true)
        try files.createDirectory(at:volume,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer{try? files.removeItem(at:volume)}
        do{
            try await run("/usr/bin/hdiutil",["attach",image.path,"-readonly","-nobrowse","-noautoopen","-mountpoint",volume.path,"-quiet"])
            let apps=try files.contentsOfDirectory(at:volume,includingPropertiesForKeys:[.isDirectoryKey,.isSymbolicLinkKey]).filter{
                let kind=try? $0.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
                return $0.pathExtension=="app" && kind?.isDirectory==true && kind?.isSymbolicLink != true
            }
            guard apps.count==1 else{throw UpdateProblem.untrusted}
            // Unlike a normal copy this keeps the signature and the ticket of Apple.
            try await run("/usr/bin/ditto",[apps[0].path,copy.path])
        }catch{
            try? await run("/usr/bin/hdiutil",["detach",volume.path,"-force","-quiet"])
            throw error
        }
        do{try await run("/usr/bin/hdiutil",["detach",volume.path,"-quiet"])}
        catch{try? await run("/usr/bin/hdiutil",["detach",volume.path,"-force","-quiet"])}
    }
    private static func run(_ tool:String,_ arguments:[String])async throws{
        let process=Process()
        process.executableURL=URL(fileURLWithPath:tool);process.arguments=arguments
        process.standardInput=FileHandle.nullDevice;process.standardOutput=FileHandle.nullDevice;process.standardError=FileHandle.nullDevice
        let status:Int32=try await withCheckedThrowingContinuation{next in
            process.terminationHandler={next.resume(returning:$0.terminationStatus)}
            do{try process.run()}catch{process.terminationHandler=nil;next.resume(throwing:UpdateProblem.install)}
        }
        guard status==0 else{throw UpdateProblem.install}
    }
    /// Puts `other` where `app` is, and returns the new place of the previous copy.
    static func swap(_ app:URL,_ other:URL,folder:URL)throws->URL{
        if renamex_np(app.path,other.path,UInt32(RENAME_SWAP))==0{return other}
        // Not every volume can exchange two folders in one step.
        let files=FileManager.default,aside=folder.appendingPathComponent("Previous-\(UUID().uuidString).app",isDirectory:true)
        do{try files.moveItem(at:app,to:aside)}catch{throw UpdateProblem.install}
        do{try files.moveItem(at:other,to:app)}
        catch{
            do{try files.moveItem(at:aside,to:app)}catch{throw UpdateProblem.incomplete}
            throw UpdateProblem.install
        }
        return aside
    }
}

/// One download that can be cancelled and tells how far it is.
private final class UpdateDownload:@unchecked Sendable{
    private let lock=NSLock()
    private var task:URLSessionDownloadTask?,observation:NSKeyValueObservation?,isCancelled=false

    static func run(_ source:URL,to target:URL,progress:@escaping @Sendable (Double)->Void)async throws{
        let settings=URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest=30;settings.timeoutIntervalForResource=1800
        let session=URLSession(configuration:settings);defer{session.finishTasksAndInvalidate()}
        let download=UpdateDownload()
        try await withTaskCancellationHandler{
            try await withCheckedThrowingContinuation{(next:CheckedContinuation<Void,Error>) in
                download.start(session.downloadTask(with:source){file,response,error in
                    download.end()
                    if let error=error as? URLError{next.resume(throwing:error.code == .cancelled ? CancellationError():UpdateProblem.download);return}
                    // The system deletes the file when this returns.
                    guard error==nil,let file,(response as? HTTPURLResponse)?.statusCode==200,(try? FileManager.default.moveItem(at:file,to:target)) != nil else{next.resume(throwing:UpdateProblem.download);return}
                    next.resume()
                },progress)
            }
        }onCancel:{download.cancel()}
    }
    private func start(_ task:URLSessionDownloadTask,_ progress:@escaping @Sendable (Double)->Void){
        let observation=task.progress.observe(\.fractionCompleted){value,_ in progress(value.fractionCompleted)}
        let cancelled=lock.withLock{self.task=task;self.observation=observation;return isCancelled}
        task.resume()
        if cancelled{task.cancel()}
    }
    private func end(){lock.withLock{observation?.invalidate();observation=nil}}
    private func cancel(){lock.withLock{isCancelled=true;return task}?.cancel()}
}
#endif
