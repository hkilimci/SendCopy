import ServiceManagement

/// Starts SendCopy when the user logs in. macOS keeps this choice, not SendCopy: the user can also change it in System Settings.
@MainActor
enum LoginItem {
    enum State{
        case off,on
        /// SendCopy is in the list, but the user switched it off in System Settings. Only the user can switch it on there again.
        case blocked
    }
    static var state:State{
        switch SMAppService.mainApp.status{
        case .enabled:return .on
        case .requiresApproval:return .blocked
        default:return .off
        }
    }
    static func set(_ on:Bool)throws{
        if on{try SMAppService.mainApp.register()}else{try SMAppService.mainApp.unregister()}
    }
    static func openSettings(){SMAppService.openSystemSettingsLoginItems()}
}
