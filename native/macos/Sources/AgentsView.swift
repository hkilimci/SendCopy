#if !SENDCOPY_STORE
import AppKit
import SwiftUI

struct AgentSection:View{
    @ObservedObject var model:AppModel
    @State private var inClaude=false
    @State private var changedClaude=false
    @State private var problem:String?
    var body:some View{
        Section{
            Toggle(isOn:$model.agentsAllowed){Text("Let AI agents send to my devices");Text("Claude and other agents on this Mac can send text and files to your group while SendCopy is open.")}
            if model.agentsAllowed{
                LabeledContent{Button("Add folder…",action:model.addAgentFolders)}label:{Text("Folders for files");Text("Agents can send files only from these folders. Without one they can send only text.")}
                ForEach(model.agentFolders,id:\.self){folder in
                    LabeledContent{Button("Remove"){model.removeAgentFolder(folder)}}label:{Label((folder as NSString).abbreviatingWithTildeInPath,systemImage:"folder").lineLimit(1).truncationMode(.middle)}
                }
                if !AgentProgram.isInPlace{Text("Move SendCopy to the Applications folder before you connect an agent.").font(.caption).foregroundStyle(.red)}
                else{
                    if NSWorkspace.shared.urlForApplication(withBundleIdentifier:ClaudeDesktop.bundle) != nil{
                        LabeledContent{Button(inClaude ? "Disconnect":"Connect",action:toggleClaude)}label:{
                            Text("Claude")
                            Text(changedClaude ? "Quit Claude and open it again to finish.":inClaude ? "Connected. Ask Claude to send something to your phone.":"Adds SendCopy to the Claude app on this Mac.")
                        }
                    }
                    LabeledContent{
                        Menu("Copy command"){
                            Button("Claude Code"){copy("claude mcp add --scope user")}
                            Button("Codex"){copy("codex mcp add")}
                        }.fixedSize()
                    }label:{Text("Agents in Terminal");Text("Run the command once in Terminal.")}
                }
                if let problem{Text(problem).font(.caption).foregroundStyle(.red)}
            }
        }header:{Text("AI agents")}footer:{Text("Agents cannot read your clipboard, your history or the words of your group.").font(.caption).foregroundStyle(.secondary)}
        .onAppear{inClaude=ClaudeDesktop().isConnected(to:AgentProgram.path)}
    }
    private func toggleClaude(){
        do{
            if inClaude{try ClaudeDesktop().disconnect()}else{try ClaudeDesktop().connect(AgentProgram.path)}
            inClaude.toggle();changedClaude=true;problem=nil
        }catch{problem=error.localizedDescription}
    }
    private func copy(_ agent:String){ClipboardAccess.writePrivate(AgentProgram.command(agent));model.tell("Command copied. Paste it in Terminal.")}
}
#endif
