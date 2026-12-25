import Foundation

@main
struct SwiftSmoke {
    static func main() {
        guard let core = SendCopyCore(), let seed = SendCopyCore.generateSeed() else {
            fatalError("Cannot initialize native core")
        }
        precondition(seed.count == 32)
        precondition(!core.cancel("none"))
        guard let progress = core.progress(), let data = progress.data(using: .utf8),
              let value = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            fatalError("Invalid progress JSON")
        }
        precondition(value["ok"] as? Bool == true)
        precondition(core.call("{\"op\":\"lan_addresses\"}")?.contains("\"ok\":true") == true)
    }
}
