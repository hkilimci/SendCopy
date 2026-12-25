import Domain
import Foundation
import Handover
import SessionTesting
import Testing

struct HandoverTests {
    private let folder = TemporaryFolder()
    private var inbox: Inbox { Inbox(folder["group/inbox"]) }

    @Test func shareReachesTheAppCompleteAndStaysUntilItIsDeleted() throws {
        let draft = try inbox.draft()
        #expect(draft.isEmpty)
        draft.add(text: "look")
        draft.add(text: "https://example.com", html: "<b>look</b>")
        let photo = folder.write("photo")
        try draft.add(file: photo, name: "../photo.jpg", isImage: true)
        try draft.add(data: Data([1]), name: "b", isImage: false)
        #expect(inbox.next() == nil && !draft.isEmpty)
        try draft.finish()
        try FileManager.default.removeItem(at: photo)

        for _ in 1...2 {
            let content = try #require(inbox.next())
            #expect(content.text == "look\nhttps://example.com" && content.html == "<b>look</b>")
            #expect(content.files.map(\.name) == ["../photo.jpg", "b"] && content.files.map(\.isImage) == [true, false])
            #expect(try content.files.map { try Data(contentsOf: $0.url) } == [Data("abc".utf8), Data([1])])
        }
        try FileManager.default.removeItem(at: #require(inbox.next()?.folder))
        #expect(inbox.next() == nil)
    }

    @Test func shareThatTheAppHasTakenIsNotOfferedAgain() throws {
        for text in ["one", "two"] {
            let draft = try inbox.draft()
            draft.add(text: text)
            try draft.finish()
        }
        let first = try #require(inbox.next()), name = try #require(first.folder).lastPathComponent
        let second = try #require(inbox.next(skipping: [name]))
        #expect(Set([first.text, second.text]) == ["one", "two"])
        #expect(inbox.next(skipping: [name, try #require(second.folder).lastPathComponent]) == nil && folder.list("group/inbox").count == 2)
    }

    @Test func leftoversAreDeletedAfterSomeTime() throws {
        try inbox.draft().add(data: Data([1]), name: "a", isImage: false)
        _ = folder.write("group/inbox/broken/description.json")
        #expect(inbox.next() == nil && folder.list("group/inbox").count == 1)
        #expect(inbox.next(now: Date() + 3700) == nil && folder.list("group/inbox").isEmpty)
        let discarded = try inbox.draft()
        discarded.discard()
        #expect(folder.list("group/inbox").isEmpty)
    }

    @Test func ownFilesAndLinksAreRefused() throws {
        let draft = try inbox.draft()
        let secret = folder.write("group/secret")
        try FileManager.default.createSymbolicLink(at: folder["link"], withDestinationURL: secret)
        try FileManager.default.createSymbolicLink(at: folder["way"], withDestinationURL: folder["group"])
        for path in ["group/secret", "x/../group/secret", "link", "way/secret", "group"] {
            #expect(throws: (any Error).self, "\(path)") { try draft.add(file: folder[path], name: "a", isImage: false) }
        }
        #expect(draft.isEmpty)
    }

    @Test func publishedFileNeverReplacesAnother() throws {
        let visible = VisibleFolder(folder["Documents"])
        let source = folder.write("source")
        #expect(try visible.publish(source, name: "a.tar.gz") == StoredFile(path: "a.tar.gz"))
        try Data("mine".utf8).write(to: folder["Documents/a.tar.gz"])
        #expect(try visible.publish(source, name: "a.tar.gz").path == "a.tar 2.gz")
        #expect(try visible.publish(source, name: "a.tar.gz").path == "a.tar 3.gz")
        #expect(try ["none", "none"].map { try visible.publish(source, name: $0).path } == ["none", "none 2"])
        #expect(try String(contentsOf: folder["Documents/a.tar.gz"], encoding: .utf8) == "mine")
        #expect(FileManager.default.fileExists(atPath: source.path) && FileManager.default.fileExists(atPath: visible.url(of: StoredFile(path: "none")).path))
    }
}
