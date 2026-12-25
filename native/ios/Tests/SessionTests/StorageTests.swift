import Domain
import Foundation
import SessionTesting
import Testing
@testable import Session

struct StorageTests {
    private let folder = TemporaryFolder()
    private let secrets = MemorySecrets()
    private func open() throws -> Vault { try Vault.open(folder["data"], secrets) }
    private func clip(_ text: String) -> ClipEntry { ClipEntry(text: text, origin: "Phone", now: Date(timeIntervalSince1970: 0)) }
    private func history(_ entries: ClipEntry...) -> ClipHistory { ClipHistory(entries: entries, pins: []) }

    @Test func filesAreEncryptedAndBoundToTheirName() throws {
        let secret = Data("private clipboard ✓".utf8)
        try open().save("a", secret)
        #expect(try open().load("a") == secret)
        #expect(try open().load("missing") == nil)
        let file = folder["data/a.enc"]
        #expect(try Data(contentsOf: file).range(of: secret) == nil)

        try FileManager.default.copyItem(at: file, to: folder["data/b.enc"])
        #expect(throws: (any Error).self) { try open().load("b") }
        var damaged = try Data(contentsOf: file)
        damaged[damaged.count - 1] ^= 1
        try damaged.write(to: file)
        #expect(throws: (any Error).self) { try open().load("a") }
    }

    @Test func missingKeyNeverReplacesExistingData() throws {
        try open().save("a", Data([1]))
        secrets.removeAll()
        #expect(throws: SessionError("The key of the saved data is missing.")) { try open() }
        #expect(secrets.values.isEmpty)
    }

    /// iOS deletes the folder of a deleted app, but not its Keychain.
    @Test func reinstalledAppStartsNew() throws {
        _ = try open()
        let identity = try DeviceIdentity.loadOrCreate(secrets) { Data(count: 32) }
        secrets.write("pairing:x", Data([1]))
        _ = try open()
        #expect(try DeviceIdentity.loadOrCreate(secrets) { Data(count: 32) }.id == identity.id)
        try FileManager.default.removeItem(at: folder["data"])
        _ = try open()
        #expect(Set(secrets.values.keys) == ["vault-key"])
    }

    @Test func identityIsCreatedOnceAndDoesNotShowItsSeed() throws {
        struct Second: Error {}
        let seed = Data(repeating: 171, count: 32)
        let identity = try DeviceIdentity.loadOrCreate(secrets) { seed }
        let again = try DeviceIdentity.loadOrCreate(secrets) { throw Second() }
        #expect(identity.id == again.id && again.seed == seed)
        var output = ""
        dump(identity, to: &output)
        #expect(!output.contains("seed") && "\(identity)" == "DeviceIdentity(\(identity.id))")
    }

    @Test(arguments: [#"{"id":"x","seed":"AQ=="}"#, #"{"id":"private-id","seed":"#, ""])
    func damagedIdentityIsReportedWithoutItsContent(content: String) {
        secrets.write("identity", Data(content.utf8))
        #expect(throws: SessionError("The saved identity is not valid.")) { try DeviceIdentity.loadOrCreate(secrets) { Data(count: 32) } }
    }

    @Test func onlyWorkFoldersAreDeleted() throws {
        let vault = try open()
        try vault.save("a", Data([1]))
        for path in ["", "..", "../a.enc", "/", "."] { vault.removeWorkFolder(path) }
        #expect(try vault.load("a") != nil)
        for id in ["../x", "", "..", "{00000000-0000-0000-0000-000000000001}"] { #expect(throws: SessionError.self) { try vault.createWorkFolder(id) } }

        let used = try vault.createWorkFolder(TransferJob.newId()), unused = try vault.createWorkFolder(TransferJob.newId())
        vault.removeUnusedWorkFolders(used: ["\(used)/content"])
        #expect(folder.list("data/staging") == [used] && used != unused)
        vault.removeWorkFolder("\(used)/content")
        #expect(folder.list("data/staging").isEmpty)
    }

    @Test func ownSecretsAreRecognized() throws {
        let vault = try open()
        try vault.save("a", Data([1]))
        try FileManager.default.createSymbolicLink(at: folder["link"], withDestinationURL: folder["data"])
        for own in ["data/a.enc", "data/../data/a.enc", "link/a.enc"] { #expect(vault.holds(folder[own]), "\(own)") }
        #expect(!vault.holds(folder["other"]) && !vault.holds(folder["database/x"]))
    }

    @Test func historyReturnsWithOrderContentAndPins() async throws {
        let now = Date(timeIntervalSinceReferenceDate: 819_709_200.123456789)
        let rich = ClipEntry(created: now, origin: "Mac ✓", parts: [.text("a"), ClipPart(.html, Data("<b>a</b>".utf8)), ClipPart(.png, Data([1, 2])), ClipPart(.rtf, Data([3]))], files: [])!
        let files = ClipEntry(created: now, origin: "PC", parts: [], files: [StoredFile(path: "ğ.pdf")])!
        var history = history(files, rich, clip("old"))
        history.pin(rich.id)
        try await HistoryStore(open()).save(history)

        let loaded = try await HistoryStore(open()).load()
        #expect(loaded.entries.map(\.id) == history.entries.map(\.id) && loaded.entries.map(\.created) == history.entries.map(\.created))
        #expect(loaded.entries.map(\.origin) == ["PC", "Mac ✓", "Phone"] && zip(history.entries, loaded.entries).allSatisfy { $0.hasSameContent(as: $1) })
        #expect(loaded.pins == [rich.id])
        for name in folder.list("data/entries") { #expect(try Data(contentsOf: folder["data/entries/\(name)"]).range(of: Data("<b>".utf8)) == nil) }
    }

    @Test func textsOfPicturesReturnAndAnOlderIndexHasNone() async throws {
        let picture = ClipEntry(created: Date(timeIntervalSince1970: 0), origin: "Mac", parts: [ClipPart(.png, Data([1]))], files: [])!
        var history = history(clip("a"), picture)
        history.setPictureText("Fatura", of: picture.id)
        try await HistoryStore(open()).save(history)
        #expect(try await HistoryStore(open()).load().entries.map(\.pictureText) == [nil, "Fatura"])

        struct OldIndex: Codable { let ids: [UUID], pins: [UUID] }
        try open().save("index", value: OldIndex(ids: history.entries.map(\.id), pins: [picture.id]))
        let old = try await HistoryStore(open()).load()
        #expect(old.entries.map(\.pictureText) == [nil, nil] && old.entries[1].needsReading && old.pins == [picture.id])
    }

    @Test func deletedAndOrphanedEntriesLeaveTheDisk() async throws {
        var history = history(clip("a"), clip("b"))
        let store = HistoryStore(try open())
        try await store.save(history)
        history.remove(history.entries[1].id)
        try await store.save(history)
        #expect(folder.list("data/entries").count == 1)
        try open().save("entries/orphan", Data([1]))
        #expect(try await HistoryStore(open()).load().entries.map(\.title) == ["a"])
        #expect(folder.list("data/entries").count == 1)
    }

    @Test func unreadableEntryStaysUntilTheUserClearsTheHistory() async throws {
        try await HistoryStore(open()).save(history(clip("a"), clip("b")))
        _ = folder.write("data/entries/\(folder.list("data/entries")[0])")
        let store = HistoryStore(try open())
        var loaded = try await store.load()
        loaded.insert(clip("c"))
        try await store.save(loaded)
        #expect(await store.unreadable.count == 1)
        #expect(folder.list("data/entries").count == 3)
        await store.forgetUnreadable()
        try await store.save(ClipHistory())
        #expect(folder.list("data/entries").isEmpty)
    }

    @Test func transfersReturnWithEveryField() throws {
        var job = TransferJob(server: "s", direction: .receive, path: "p", name: "n", peerId: "x", peerName: "X", started: Date(), route: .oneTime, oneTimeCode: "123456", offer: "{}")
        job.stored = StoredFile(path: "n")
        job.isSaved = true
        try open().save("transfers", value: [job.stopped("why")])
        #expect(try open().load("transfers", as: [TransferJob].self) == [job.stopped("why")])
    }

    @Test func closedConnectionDoesNotEndTheApp() throws {
        let core = try CoreClient()
        defer { core.close() }
        var ends: [Int32] = [0, 0]
        #expect(pipe(&ends) == 0)
        close(ends[0])
        #expect(write(ends[1], "a", 1) == -1 && errno == EPIPE)
        close(ends[1])
    }

    @Test func jsonKeepsItsTypes() throws {
        let text = #"{"a":[1,true,null,"x",1.5,9007199254740993],"b":{"c":false}}"#
        let json = try JSON(parsing: text)
        #expect(json["a"].array == [.int(1), .bool(true), .null, "x", .double(1.5), .int(9_007_199_254_740_993)])
        #expect(json["b"]["c"].flag == false && json["missing"]["field"] == .null)
        #expect(try JSON(parsing: json.encoded) == json)
        #expect(throws: (any Error).self) { try JSON(parsing: "{") }
    }
}
