import Foundation
import Testing
@testable import Domain

/// Names, addresses, images and shared content that come from outside the app.
struct UntrustedInputTests {
    @Test(arguments: [
        ("report.pdf", "report.pdf"), ("../../a.txt", "a.txt"), (#"..\..\a.ipa"#, "a.ipa"), ("/var/mobile/a.db", "a.db"),
        ("..", "Received file"), ("", "Received file"), ("folder/", "Received file"),
        (".hidden", "_.hidden"), (" .hidden", "_.hidden"), ("a:b?.txt", "a_b?.txt"), ("a.ipa. . ", "a.ipa"),
        ("invoice\u{202E}fdp.app", "invoicefdp.app"), ("a\nb\u{0}.txt", "ab.txt"), ("a\r\nb.txt", "ab.txt"), ("aile 👨‍👩‍👧.jpg", "aile 👨‍👩‍👧.jpg"),
    ])
    func nameFromAnotherDeviceIsSafe(name: String, expected: String) { #expect(ReceivedFile.safeName(name) == expected) }

    @Test func longNameKeepsItsExtensionAndFitsInBytes() {
        func repeated(_ text: String, _ count: Int) -> String { String(repeating: text, count: count) }
        let emoji = ReceivedFile.safeName(repeated("😀", 200) + ".jpeg")
        #expect((236...240).contains(emoji.utf8.count) && emoji.hasSuffix("😀.jpeg"))
        #expect(ReceivedFile.safeName(repeated("ğ", 200) + ".pdf") == repeated("ğ", 118) + ".pdf")
        for name in [repeated("a", 300), "a." + repeated("b", 300), "." + repeated("b", 300)] { #expect(ReceivedFile.safeName(name).utf8.count == 240) }
    }

    @Test func eachRelayHasOneSpelling() {
        for same in ["https://relay.example.com", " HTTPS://Relay.Example.com:443/ ", "https://relay.example.com/?a=b#c"] {
            #expect(RelayAddress.normalize(same) == "https://relay.example.com")
        }
        #expect(RelayAddress.normalize("wss://relay.example.com:8443/a/") == "wss://relay.example.com:8443/a")
    }

    @Test func theRelayOfSendCopyKeepsItsSavedName() {
        for same in ["https://sendcopy-production.up.railway.app", "https://relay.sendcopy.cc/"] { #expect(RelayAddress.normalize(same) == RelayAddress.sendCopy) }
        #expect(RelayAddress.toConnect(RelayAddress.sendCopy) == "https://relay.sendcopy.cc")
        #expect(RelayAddress.toConnect("https://relay.example.com") == "https://relay.example.com")
    }

    @Test(arguments: ["http://localhost:3000", "ws://127.0.0.1:3000", "http://[::1]:3000"])
    func thisPhoneIsReachedWithoutTls(address: String) { #expect(RelayAddress.normalize(address) == address) }

    @Test(arguments: [
        "http://relay.example.com", "http://192.168.1.2:3000", "http://127.evil.com", "http://127.0.0.1.evil.com", "http://localhost.evil.com", "ftp://localhost",
        "https://user:secret@relay.example.com", "https://relay.example.com:70000", "relay.example.com", "https://", "", "not an address", "https://a b.com",
    ])
    func otherAddressesAreRefused(address: String) { #expect(RelayAddress.normalize(address) == nil) }

    @Test func imageThatDeclaresAHugeSizeIsRefused() {
        func png(_ width: UInt32, _ height: UInt32) -> Data {
            func bytes(_ value: UInt32) -> [UInt8] { (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * UInt32($0))) } }
            return Data([0x89, 0x50, 0x4E, 0x47, 13, 10, 26, 10, 0, 0, 0, 13, 0x49, 0x48, 0x44, 0x52] + bytes(width) + bytes(height))
        }
        #expect(PngImage.isSafe(png(4000, 4000)))
        for (width, height) in [(0, 1), (1, 8193), (4001, 4000), (UInt32.max, 1), (UInt32.max, UInt32.max)] { #expect(!PngImage.isSafe(png(width, height))) }
        #expect(!PngImage.isSafe(png(1, 1).prefix(23)))
        #expect(!PngImage.isSafe(Data([0]) + png(1, 1).dropFirst()))
        // A slice of other data does not start at index 0.
        #expect(PngImage.isSafe((Data([7, 7]) + png(4, 4)).dropFirst(2)))
    }

    @Test func sharedTextKeepsItsFormatting() {
        let now = Date(timeIntervalSince1970: 0)
        #expect(SharedContent(text: "a", html: "<b>a</b>", rtf: Data([1])).textEntry(origin: "", now: now)?.parts.map(\.format) == [.text, .html, .rtf])
        #expect(SharedContent(text: "a", html: " ").textEntry(origin: "", now: now)?.kind == .text)
        #expect(SharedContent(text: " \n").textEntry(origin: "", now: now) == nil)
        #expect(SharedContent(text: " ").isEmpty)
        let file = SharedFile(url: URL(fileURLWithPath: "/a"), name: "a", isImage: false)
        #expect(!SharedContent(files: [file]).isEmpty)
        let content = SharedContent(text: "a", files: [file, file])
        #expect(content.itemCount == 3 && content.outgoing(origin: "", now: now).count == 3)
    }

    @Test func filesThatTheRelayRefusesAreFoundBeforeSending() {
        #expect(SharedFile.problem(size: 0) != nil && SharedFile.problem(size: 1) == nil && SharedFile.problem(size: 1 << 36) == nil)
    }
}
