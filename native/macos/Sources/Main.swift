import AppKit
import SwiftUI
import Carbon
import Combine
import Darwin

@MainActor
final class AppDelegate:NSObject,NSApplicationDelegate,NSWindowDelegate{
    private var statusItem:NSStatusItem?
    private var panel:QuickPanel?
    private var target:NSRunningApplication?
    private var hidden=Date.distantPast
    private var window:NSWindow?
    private var keyMonitor:Any?
    private var model:AppModel?
    private var hotKey:EventHotKeyRef?
    private var handler:EventHandlerRef?
    private var observer:AnyCancellable?,questions:AnyCancellable?
    private let codes=CodeWindow()
    func applicationDidFinishLaunching(_ notification:Notification){
        // Restrict plaintext staging files and other app-created files.
        umask(0o077)
        #if !SENDCOPY_STORE
        if let previous=Updates.previousCopy{
            Task{
                await Updates.waitForPreviousCopy(previous)
                begin()
                model?.tell("SendCopy is now version \(Updates.version?.description ?? "").")
                showMain(.settings)
            }
            return
        }
        #endif
        begin()
    }
    private func begin(){
        let model=AppModel();self.model=model
        #if DEBUG
        if let directory=ProcessInfo.processInfo.environment["SENDCOPY_SCREENSHOT_DIR"] {
            NSApp.appearance=NSAppearance(named:.aqua)
            showMain(.history)
            Task { @MainActor in
                try? await Task.sleep(nanoseconds:2_000_000_000)
                guard let window=self.window else { NSApp.terminate(nil);return }
                window.setContentSize(NSSize(width:960,height:600))
                for (section, filename) in [(AppSection.history,"01_History.png"),(.devices,"02_Devices.png"),(.transfers,"03_Transfers.png"),(.settings,"04_Settings.png")] {
                model.section=section
                try? await Task.sleep(nanoseconds:1_500_000_000)
                let capture=Process()
                let destination=URL(fileURLWithPath:directory).appendingPathComponent(filename)
                let temporary=FileManager.default.temporaryDirectory.appendingPathComponent("sendcopy-window-\(UUID().uuidString).png")
                capture.executableURL=URL(fileURLWithPath:"/usr/sbin/screencapture")
                capture.arguments=["-x","-o","-l",String(window.windowNumber),temporary.path]
                if (try? capture.run()) != nil {
                    capture.waitUntilExit()
                    if capture.terminationStatus==0, let data=try? Data(contentsOf:temporary), let picture=NSImage(data:data), picture.size.width>100 {
                        try? data.write(to:destination)
                        try? FileManager.default.removeItem(at:temporary)
                        continue
                    }
                }
                fputs("Window capture failed. Check macOS Screen Recording permission.\n",stderr)
                }
                NSApp.terminate(nil)
            }
            return
        }
        #endif
        let item=NSStatusBar.system.statusItem(withLength:NSStatusItem.variableLength);self.statusItem=item
        item.button?.image=Logo.image(plain:model.plainIcon)
        model.appearance.apply()
        item.button?.target=self;item.button?.action=#selector(clickStatusItem(_:));item.button?.sendAction(on:.leftMouseDown)
        let panel=QuickPanel(contentRect:NSRect(origin:.zero,size:ClipboardPanel.size(compact:false)),styleMask:[.titled,.closable,.fullSizeContentView,.utilityWindow,.nonactivatingPanel],backing:.buffered,defer:false)
        panel.titleVisibility = .hidden;panel.titlebarAppearsTransparent=true;panel.isMovableByWindowBackground=true
        panel.standardWindowButton(.closeButton)?.isHidden=true;panel.standardWindowButton(.miniaturizeButton)?.isHidden=true;panel.standardWindowButton(.zoomButton)?.isHidden=true
        panel.isReleasedWhenClosed=false;panel.level = .floating;panel.hidesOnDeactivate=false
        panel.collectionBehavior=[.canJoinAllSpaces,.fullScreenAuxiliary];panel.animationBehavior = .none;panel.delegate=self
        panel.onKey={[weak self] event in self?.handle(event) ?? false}
        panel.contentView=NSHostingView(rootView:ClipboardPanel(model:model,list:model.panelList,close:{[weak self] in self?.hide()},quit:{[weak self] in self?.askToQuit(nil)},paste:{[weak self] entry,plain in self?.paste(entry,plain:plain)},openMain:{[weak self] section in self?.showMain(section)},togglePreview:{[weak self] in self?.togglePreview()}))
        self.panel=panel
        let offers=model.$offers.combineLatest(model.$waitingTexts).map{!$0.isEmpty || !$1.isEmpty},devices=model.$joinRequests.combineLatest(model.$meeting).map{!$0.isEmpty || $1?.needsUser==true}
        observer=offers.combineLatest(devices).map{$0 || $1}.removeDuplicates().combineLatest(model.$plainIcon).sink{[weak self] waiting,plain in
            self?.statusItem?.button?.image=Logo.image(attention:waiting,plain:plain)
        }
        questions=model.$question.sink{[weak self] question in if question != nil{DispatchQueue.main.async{self?.showMain(.devices)}}}
        model.showCode={[weak self] in self?.codes.show($0)}
        NSApp.mainMenu=mainMenu()
        installHotKeyHandler()
        activate(model.shortcut)
        model.start()
        // Without this a first launch shows only a menu bar icon.
        if !UserDefaults.standard.bool(forKey:"sendcopy.launched"){UserDefaults.standard.set(true,forKey:"sendcopy.launched");showMain(.history)}
        NSApp.servicesProvider = self
        NSUpdateDynamicServices()
    }
    @objc(sendFinderFiles:userData:error:)
    func sendFinderFiles(_ pasteboard:NSPasteboard,userData:String?,error:AutoreleasingUnsafeMutablePointer<NSString?>?){
        let files = pasteboard.readObjects(forClasses:[NSURL.self],options:[.urlReadingFileURLsOnly:true]) as? [URL] ?? []
        guard let model,!files.isEmpty else{
            error?.pointee = "SendCopy needs at least one file."
            return
        }
        model.selectFiles(files)
        showMain(.devices)
    }
    func applicationShouldHandleReopen(_ sender:NSApplication,hasVisibleWindows:Bool)->Bool{showMain(nil);return false}
    /// The app has a Dock icon and menus only while its main window is open.
    private func showMain(_ section:AppSection?){
        guard let model else{return}
        if let section{model.section=section}
        hide();model.refreshPermission()
        let window=self.window ?? {
            let window=NSWindow(contentRect:NSRect(x:0,y:0,width:880,height:580),styleMask:[.titled,.closable,.miniaturizable,.resizable,.fullSizeContentView],backing:.buffered,defer:false)
            window.title="SendCopy";window.isReleasedWhenClosed=false;window.delegate=self
            window.contentViewController=NSHostingController(rootView:MainView(model:model,recordShortcut:{[weak self] on in self?.recordShortcut(on)},resetShortcut:{[weak self] in self?.resetShortcut()}))
            window.setContentSize(NSSize(width:880,height:580));window.center();window.setFrameAutosaveName("SendCopyMain")
            self.window=window;return window
        }()
        NSApp.setActivationPolicy(.regular);NSApp.activate(ignoringOtherApps:true);window.makeKeyAndOrderFront(nil)
    }
    func windowWillClose(_ notification:Notification){if notification.object as? NSWindow===window{recordShortcut(false);model?.hideCodes();NSApp.setActivationPolicy(.accessory)}}
    func windowDidBecomeKey(_ notification:Notification){if notification.object as? NSWindow===window{model?.refreshPermission()}}
    @objc private func clickStatusItem(_ sender:Any?){
        // Clicking the item can first dismiss the panel through windowDidResignKey.
        guard Date().timeIntervalSince(hidden)>0.3 else{return}
        toggle(quick:false)
    }
    private func toggle(quick:Bool){
        // While a dialog waits for an answer, the panel would open but take no clicks.
        guard let panel,let model,NSApp.modalWindow==nil else{return}
        if panel.isVisible{hide();return}
        let front=NSWorkspace.shared.frontmostApplication
        // Opened over SendCopy's own window there is nothing to paste into, so items are only copied.
        target=front?.processIdentifier==getpid() ? nil:front
        // The menu bar icon always opens the full panel, so every control stays reachable.
        model.present(compact:quick && model.compactPanel);panel.setContentSize(ClipboardPanel.size(compact:model.compact))
        if quick{
            let screen=(NSScreen.screens.first{NSMouseInRect(NSEvent.mouseLocation,$0.frame,false)} ?? NSScreen.main)?.visibleFrame ?? .zero
            panel.setFrameOrigin(NSPoint(x:screen.midX-panel.frame.width/2,y:screen.midY-panel.frame.height/2))
        }else if let button=statusItem?.button,let window=button.window{
            let rect=window.convertToScreen(button.convert(button.bounds,to:nil))
            let screen=window.screen?.visibleFrame ?? NSScreen.main?.visibleFrame ?? rect
            panel.setFrameOrigin(NSPoint(x:max(screen.minX,min(rect.midX-panel.frame.width/2,screen.maxX-panel.frame.width)),y:max(screen.minY,rect.minY-panel.frame.height-6)))
        }else{panel.center()}
        panel.makeKeyAndOrderFront(nil)
    }
    /// Widens the panel to the right, or moves it left when the screen ends.
    private func togglePreview(){
        guard let panel,let model else{return}
        model.previewing.toggle()
        var frame=panel.frame;frame.size.width=ClipboardPanel.width+(model.previewing ? ClipboardPanel.previewWidth:0)
        if let screen=panel.screen?.visibleFrame{frame.origin.x=max(screen.minX,min(frame.minX,screen.maxX-frame.width))}
        panel.setFrame(frame,display:true)
    }
    private func hide(){hidden=Date();panel?.orderOut(nil)}
    /// Not in applicationShouldTerminate: there the question would also stop a log out or a shut down.
    @objc private func askToQuit(_ sender:Any?){
        guard NSApp.modalWindow==nil else{return}
        hide()
        let alert=NSAlert()
        alert.messageText="Quit SendCopy?"
        alert.informativeText="Until you open it again, SendCopy does not record what you copy and receives nothing from other devices."
        alert.addButton(withTitle:"Quit");alert.addButton(withTitle:"Cancel")
        NSApp.activate(ignoringOtherApps:true)
        if alert.runModal() == .alertFirstButtonReturn{NSApp.terminate(nil)}
    }
    func windowDidResignKey(_ notification:Notification){
        if notification.object as? NSWindow===window{recordShortcut(false);return}
        // Alerts and file dialogs take key focus too; keep the panel behind them.
        DispatchQueue.main.async{[weak self] in
            guard let self,let panel=self.panel,panel.isVisible,!panel.isKeyWindow,panel.attachedSheet==nil,NSApp.modalWindow==nil else{return}
            self.hide()
        }
    }
    private func handle(_ event:NSEvent)->Bool{
        // The number of a meeting is typed in the panel too. Return must not paste an item then.
        guard let panel,let model,panel.attachedSheet==nil,!model.isTypingNumber else{return false}
        if let editor=panel.firstResponder as? NSTextView,editor.hasMarkedText(){return false}
        guard let key=PanelKey(keyCode:event.keyCode,modifiers:event.modifierFlags) else{return false}
        if case .delete(let forward)=key,let editor=panel.firstResponder as? NSTextView{
            let marked=editor.selectedRange()
            if marked.length>0 || (forward ? marked.location<(editor.string as NSString).length:marked.location>0){return false}
        }
        switch key{
        case .up:model.panelList.move(-1)
        case .down:model.panelList.move(1)
        case .paste:if let entry=model.panelList.selected{paste(entry,plain:false)}
        case .pastePlain:if let entry=model.panelList.selected{paste(entry,plain:true)}
        case .copy:if let entry=model.panelList.selected,model.copy(entry){hide()}
        case .quick(let i):if let entry=model.panelList.entry(slot:i){paste(entry,plain:false)}
        case .preview:togglePreview()
        // A key that stays down must not empty the history.
        case .delete:if !event.isARepeat,let entry=model.panelList.selected{model.delete(entry)}
        case .cancel:if model.previewing{togglePreview()}else if model.panelList.search.isEmpty{hide()}else{model.panelList.search=""}
        }
        return true
    }
    private func paste(_ entry:ClipEntry,plain:Bool){
        guard let model,model.copy(plain ? entry.plain ?? entry:entry) else{return}
        hide()
        guard DirectPaste.allowed else{
            // Ask once; afterwards Return stays a plain copy until allowed in settings.
            if !UserDefaults.standard.bool(forKey:"sendcopy.askedPaste"){UserDefaults.standard.set(true,forKey:"sendcopy.askedPaste");DirectPaste.request()}
            return
        }
        guard let target else{return}
        let change=NSPasteboard.general.changeCount
        let isUnchanged={NSPasteboard.general.changeCount==change}
        Task{if await !DirectPaste.send(to:target,while:isUnchanged),isUnchanged(){model.tell("Copied. Press ⌘V to paste.")}}
    }
    // The panel's text fields also need the Edit menu for ⌘X, ⌘C, ⌘V and ⌘A.
    private func mainMenu()->NSMenu{
        let app=NSMenu()
        app.addItem(withTitle:"Hide SendCopy",action:#selector(NSApplication.hide(_:)),keyEquivalent:"h")
        app.addItem(.separator());app.addItem(withTitle:"Quit SendCopy",action:#selector(askToQuit(_:)),keyEquivalent:"q").target=self
        let windows=NSMenu(title:"Window")
        windows.addItem(withTitle:"Close",action:#selector(NSWindow.performClose(_:)),keyEquivalent:"w")
        windows.addItem(withTitle:"Minimize",action:#selector(NSWindow.performMiniaturize(_:)),keyEquivalent:"m")
        let edit=NSMenu(title:"Edit")
        edit.addItem(withTitle:"Undo",action:Selector(("undo:")),keyEquivalent:"z")
        edit.addItem(withTitle:"Cut",action:#selector(NSText.cut(_:)),keyEquivalent:"x")
        edit.addItem(withTitle:"Copy",action:#selector(NSText.copy(_:)),keyEquivalent:"c")
        edit.addItem(withTitle:"Paste",action:#selector(NSText.paste(_:)),keyEquivalent:"v")
        edit.addItem(withTitle:"Select All",action:#selector(NSText.selectAll(_:)),keyEquivalent:"a")
        let main=NSMenu();for menu in [app,edit,windows]{let item=NSMenuItem();item.submenu=menu;main.addItem(item)};return main
    }
    private func installHotKeyHandler(){
        var type=EventTypeSpec(eventClass:OSType(kEventClassKeyboard),eventKind:UInt32(kEventHotKeyPressed))
        let context=Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(),{_,_,context in
            guard let context else{return OSStatus(eventNotHandledErr)}
            let owner=Unmanaged<AppDelegate>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async{owner.toggle(quick:true)}
            return noErr
        },1,&type,context,&handler)
    }
    private func deactivateShortcut(){if let hotKey{UnregisterEventHotKey(hotKey)};hotKey=nil}
    @discardableResult private func activate(_ shortcut:Shortcut)->Bool{
        deactivateShortcut()
        let id=EventHotKeyID(signature:0x53435059,id:1)
        let active=handler != nil && RegisterEventHotKey(UInt32(shortcut.keyCode),shortcut.carbonModifiers,id,GetApplicationEventTarget(),0,&hotKey)==noErr
        if !active{hotKey=nil}
        model?.shortcutActive=active
        statusItem?.button?.toolTip="SendCopy — "+(active ? shortcut.label:"shortcut unavailable")
        return active
    }
    /// The current shortcut is released while recording so that it can be pressed again.
    private func recordShortcut(_ on:Bool){
        guard let model,model.recordingShortcut != on else{return}
        model.recordingShortcut=on
        if let keyMonitor{NSEvent.removeMonitor(keyMonitor)};keyMonitor=nil
        if on{
            deactivateShortcut()
            keyMonitor=NSEvent.addLocalMonitorForEvents(matching:.keyDown){[weak self] event in self?.record(event);return nil}
        }else{activate(model.shortcut)}
    }
    private func record(_ event:NSEvent){
        guard let model,!event.isARepeat else{return}
        let shortcut=Shortcut(keyCode:event.keyCode,modifiers:event.modifierFlags)
        if Int(event.keyCode)==kVK_Escape,shortcut.modifiers.isEmpty{recordShortcut(false);return}
        guard shortcut.isUsable else{model.tell("\(shortcut.label) cannot be used. Add ⌃, or ⌘ with ⇧ or ⌥.");return}
        guard activate(shortcut) else{deactivateShortcut();model.tell("\(shortcut.label) is already in use.");return}
        shortcut.save();model.shortcut=shortcut;recordShortcut(false)
    }
    private func resetShortcut(){
        guard let model else{return}
        Shortcut.reset();model.shortcut = .standard
        if !activate(model.shortcut){model.tell("\(model.shortcut.label) is already in use.")}
    }
    func applicationWillTerminate(_ notification:Notification){
        model?.stop();if let hotKey{UnregisterEventHotKey(hotKey)};if let handler{RemoveEventHandler(handler)}
    }
}
@main
struct SendCopyApp {
    @MainActor static func main(){
        let app=NSApplication.shared;app.setActivationPolicy(.accessory)
        let delegate=AppDelegate();app.delegate=delegate
        withExtendedLifetime(delegate){app.run()}
    }
}
