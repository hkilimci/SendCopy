import SwiftUI

private struct Card<Content:View>:View{
    @ViewBuilder let content:Content
    var body:some View{content.padding(10).frame(maxWidth:.infinity,alignment:.leading).background(Color.accentColor.opacity(0.09),in:RoundedRectangle(cornerRadius:9))}
}

/// What the user has to do while this Mac meets another device.
struct MeetingCard:View{
    @ObservedObject var model:AppModel
    /// Nil shows every meeting.
    var purpose:Meeting.Purpose?=nil
    /// Tells the panel, which otherwise takes some keys for its list.
    var typingChanged:(Bool)->Void={_ in}
    @State private var number=""
    @FocusState private var typing:Bool
    var body:some View{
        if let meeting=model.meeting,purpose==nil || meeting.purpose==purpose{
            Card{
                VStack(alignment:.leading,spacing:8){
                    if case .showNumber(let number)=meeting.step{
                        Text(meeting.title).font(.system(size:34,weight:.semibold,design:.monospaced)).frame(maxWidth:.infinity).accessibilityLabel(number.map(String.init).joined(separator:" "))
                    }else{
                        HStack(spacing:8){
                            if meeting.step == .waiting || meeting.step == .finishing{ProgressView().controlSize(.small)}
                            Text(meeting.title).fontWeight(.medium).fixedSize(horizontal:false,vertical:true)
                        }
                    }
                    if let detail=meeting.detail{Text(detail).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal:false,vertical:true)}
                    if meeting.step == .enterNumber{
                        TextField("Number",text:$number,prompt:Text("123 456")).textFieldStyle(.roundedBorder).font(.system(.title3,design:.monospaced)).focused($typing).onSubmit(send).onAppear{number="";typing=true}
                            .onChange(of:typing,perform:typingChanged).onDisappear{typingChanged(false)}
                    }
                    HStack{
                        Spacer()
                        if meeting.step == .confirm{
                            Button("No"){model.cancelMeeting()}
                            Button("Yes"){model.confirmNumber()}.buttonStyle(.borderedProminent)
                        }else if meeting.canCancel{Button("Cancel"){model.cancelMeeting()}}
                        if meeting.step == .enterNumber{Button("Continue",action:send).buttonStyle(.borderedProminent).disabled(Meeting.digits(number).count<Meeting.numberLength)}
                    }
                }
            }
        }
    }
    private func send(){let digits=Meeting.digits(number);if digits.count==Meeting.numberLength{model.enter(number:digits)}}
}

/// Devices that ask to join this group, and those that have just joined it.
struct JoinCards:View {
    @ObservedObject var model:AppModel
    var body:some View{
        if model.meeting==nil{ForEach(model.joinRequests){request in
            Card{HStack{
                VStack(alignment:.leading,spacing:2){Text("A new device wants to join your group");Text("Open this only if you are adding a device now.").font(.caption).foregroundStyle(.secondary)}
                Spacer()
                Button("Decline"){model.decline(request)}
                Button("Open"){model.open(request)}.buttonStyle(.borderedProminent)
            }}.disabled(model.busy)
        }}
        ForEach(model.joined){device in
            Card{HStack{
                VStack(alignment:.leading,spacing:2){
                    Text("\(device.name) joined your group.").lineLimit(2)
                    if let by=device.addedBy{Text("\(by) added it.").font(.caption).foregroundStyle(.secondary)}
                }
                Spacer()
                if device.addedBy==nil{Button("Undo"){model.undo(device)}.disabled(model.busy)}
                Button("OK"){model.dismiss(device)}
            }}
        }
    }
}

/// Adds a device to the group: a QR code for its camera, or the words for its keyboard.
struct GroupCodeView:View {
    @ObservedObject var model:AppModel
    @State private var copied=false
    var body:some View{
        VStack(spacing:10){
            if let code=model.groupCode{
                QRImage(text:code.qr,label:"QR code of the group")
                // Not selectable, because a normal copy of the words would enter the history.
                Text(code.words).font(.system(.callout,design:.monospaced))
            }else{ProgressView().frame(width:QRImage.side,height:QRImage.side)}
            Text("Scan this with SendCopy on the new device, and it joins at once. Without a camera, enter the four words there. The new device then shows a number that you type here.").font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center).frame(width:260).fixedSize(horizontal:false,vertical:true)
            HStack{
                Button(copied ? "Copied":"Copy words"){if let code=model.groupCode{ClipboardAccess.writePrivate(code.words);copied=true}}.disabled(model.groupCode==nil)
                Button("Done"){model.hideGroupCode()}.keyboardShortcut(.defaultAction)
            }
        }.padding(16)
    }
}
/// A scanner needs dark modules on a light ground, also in the dark appearance.
struct QRImage:View {
    static let side:CGFloat=240
    let text:String;let label:String
    var body:some View{
        if let image=QRCode.image(text){Image(nsImage:image).interpolation(.none).resizable().frame(width:Self.side,height:Self.side).padding(14).background(.white,in:RoundedRectangle(cornerRadius:10)).accessibilityLabel(label)}
    }
}
