#if !SENDCOPY_STORE
import AppKit
import SwiftUI

/// Looks for a new version on GitHub, and installs it when the user asks for it.
@MainActor
final class Updates:ObservableObject{
    enum Status:Equatable{case idle,checking,current,failed(String),downloading(Double),installing}
    @Published private(set) var status=Status.idle
    /// A version that is newer than this one.
    @Published private(set) var release:Release?{didSet{changed(release != nil)}}
    @Published var isAutomatic=UserDefaults.standard.object(forKey:"sendcopy.checksForUpdates") as? Bool ?? true{
        didSet{UserDefaults.standard.set(isAutomatic,forKey:"sendcopy.checksForUpdates")}
    }
    static let version=(Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String).flatMap(AppVersion.init)
    /// Nil for a copy that was not published. It has no updates.
    let installer=UpdateInstaller()
    private var changed:(Bool)->Void={_ in}
    private var work:Task<Void,Never>?
    private var nextCheck=Date.distantPast

    /// Checks soon after the start and then once a day. A Mac can sleep in between, so the time is compared every few minutes.
    func start(changed:@escaping (Bool)->Void){
        guard installer != nil else{return}
        self.changed=changed
        Task{[weak self] in
            var pause:UInt64=10
            while true{
                try? await Task.sleep(nanoseconds:pause*1_000_000_000);pause=600
                guard let self else{return}
                if self.isAutomatic,Date()>=self.nextCheck{self.check(quietly:true)}
            }
        }
    }
    /// Nobody asked for a quiet check, so its problems are not shown. It runs again with the next pause.
    func check(quietly:Bool=false){
        guard work==nil,let version=Self.version else{return}
        if !quietly{status = .checking}
        work=Task{
            defer{work=nil}
            do{
                let newest=try await Release.newest()
                nextCheck=Date().addingTimeInterval(24*3600)
                release=newest.flatMap{$0.version>version ? $0:nil}
                status=quietly || release != nil ? .idle:.current
            }catch{
                // GitHub counts the requests of a network for one hour.
                if quietly{nextCheck=Date().addingTimeInterval(3600)}else{status = .failed(error.localizedDescription)}
            }
        }
    }
    func install(){
        guard work==nil,let installer,let release else{return}
        status = .downloading(0)
        work=Task{
            defer{work=nil}
            do{
                let installed=try await installer.install(release){share in Task{@MainActor in self.show(share)}}
                status = .installing
                relaunch(installer,installed)
            }
            catch is CancellationError{status = .idle}
            catch{status = .failed(error.localizedDescription)}
        }
    }
    func cancel(){work?.cancel()}
    private func show(_ share:Double){
        guard case .downloading=status else{return}
        let next=share<1 ? Status.downloading((share*100).rounded(.down)/100):.installing
        if next != status{status=next}
    }
    /// The new copy waits in `waitForPreviousCopy` until this one has ended.
    private func relaunch(_ installer:UpdateInstaller,_ installed:UpdateInstaller.Installed){
        let options=NSWorkspace.OpenConfiguration()
        options.createsNewApplicationInstance=true
        options.arguments=["-\(Self.previousKey)",String(getpid())]
        NSWorkspace.shared.openApplication(at:installer.app,configuration:options){app,_ in
            let isRunning=app != nil
            Task{@MainActor in
                if isRunning{installer.finish(installed);NSApp.terminate(nil);return}
                var problem=UpdateProblem.install
                do{try installer.revert(installed)}catch{problem = .incomplete}
                self.status = .failed(problem.localizedDescription)
            }
        }
    }

    private static let previousKey="SendCopyPreviousProcess"
    /// The process that installed this copy and started it. Only the arguments of this start have it.
    static var previousCopy:pid_t?{
        let process=UserDefaults.standard.integer(forKey:previousKey)
        return process>1 ? pid_t(exactly:process):nil
    }
    /// Both copies use the same saved data and the same shortcut.
    static func waitForPreviousCopy(_ process:pid_t)async{
        let end=Date().addingTimeInterval(20)
        while kill(process,0)==0,Date()<end{try? await Task.sleep(nanoseconds:100_000_000)}
    }
}

struct UpdateSection:View{
    @ObservedObject var updates:Updates
    @Environment(\.openURL) private var openURL
    var body:some View{
        if let installer=updates.installer{
            Section("Updates"){
                Toggle(isOn:$updates.isAutomatic){Text("Check for updates automatically");Text("SendCopy looks on GitHub when it starts, and then once a day.")}
                if let release=updates.release{
                    LabeledContent{
                        switch updates.status{
                        case .downloading:Button("Cancel",action:updates.cancel)
                        case .installing:ProgressView().controlSize(.small)
                        default:
                            if installer.canReplace{Button("Install and Reopen",action:updates.install).buttonStyle(.borderedProminent)}
                            else{Button("Download…"){openURL(release.page)}}
                        }
                    }label:{
                        Text("SendCopy \(release.version.description) is available")
                        detail(release,installer)
                    }
                    if case .downloading(let share)=updates.status{ProgressView(value:share).progressViewStyle(.linear)}
                }else{
                    LabeledContent{Button("Check Now"){updates.check()}.disabled(updates.status == .checking)}label:{
                        Text("Version \(Updates.version?.description ?? "")")
                        switch updates.status{
                        case .checking:Text("Checking…")
                        case .current:Text("This is the newest version.")
                        case .failed(let problem):Text(problem)
                        default:EmptyView()
                        }
                    }
                }
            }
        }
    }
    @ViewBuilder private func detail(_ release:Release,_ installer:UpdateInstaller)->some View{
        switch updates.status{
        case .downloading(let share):Text("Downloading, \(share.formatted(.percent.precision(.fractionLength(0)))) of \(release.size.formatted(.byteCount(style:.file)))")
        case .installing:Text("Installing. SendCopy opens again by itself.")
        case .failed(let problem):Text(problem)
        default:
            if installer.canReplace{Link("What is new",destination:release.page)}
            else{Text("SendCopy cannot replace itself here. Move it to the Applications folder, or install the new version yourself.")}
        }
    }
}
#endif
