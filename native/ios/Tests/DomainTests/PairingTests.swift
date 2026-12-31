import Testing
@testable import Domain

struct PairingWordsTests {
    private func words(_ words: String...) -> PairingWords { PairingWords(words) }

    @Test func eachWordGetsItsOwnBox() {
        var words = PairingWords()
        #expect(words.type("Riv", in: 0) == nil && words == self.words("riv", "", "", ""))
        #expect(words.type("River ", in: 0) == 1 && words == self.words("river", "", "", ""))
        #expect(words.type("stone-c", in: 1) == 2 && words == self.words("river", "stone", "c", ""))
        #expect(!words.isComplete)
        #expect(words.type("", in: 1) == nil && words == self.words("river", "", "c", ""))
    }

    @Test func pastedCodeFillsAllBoxes() {
        var pasted = words("x", "", "", "")
        #expect(pasted.type(" Cloud-lamp-river-stone\n", in: 2) == 3)
        #expect(pasted.code == "cloud-lamp-river-stone" && pasted.isComplete)
        var rest = words("a", "b", "c", "")
        #expect(rest.type("d e f", in: 3) == 3 && rest == words("a", "b", "c", "d"))
        var empty = words("a", "b", "", "")
        #expect(empty.type(" ", in: 1) == nil && empty == words("a", "", "", ""))
    }

    @Test func digitsAreReadAndShownInTwoGroups() {
        #expect(SixDigits.normalize(" 123-456 7") == "123456")
        #expect(SixDigits.normalize("12a٣") == "12")
        #expect(SixDigits.spaced("012345") == "012 345")
    }
}

struct GroupTextTests {
    private var text = GroupText()

    @Test mutating func textGoesToTheGroupOnce() {
        #expect(text.next("a") == "a")
        #expect(text.next("a") == nil)
        #expect(text.next("b") == "b")
        #expect(text.next("a") == "a")
        #expect(text.next(" ") == nil && text.next(nil) == nil)
    }

    @Test mutating func textThatDidNotArriveCanBeCopiedAgain() {
        _ = text.next("a")
        text.failed("a")
        #expect(text.next("a") == "a")
        #expect(text.next("b") == "b")
        text.failed("a")
        #expect(text.next("b") == nil)
    }

    @Test mutating func textOfTheGroupDoesNotGoBack() {
        text.received("a")
        #expect(text.next("a") == nil)
        #expect(text.next("b") == "b")
    }

    @Test mutating func textThatDoesNotFitIntoAMessageStaysHere() {
        // The limit counts bytes and not characters.
        for (letter, count) in [("x", 400_001), ("ğ", 200_001)] { #expect(text.next(String(repeating: letter, count: count)) == nil) }
        #expect(text.next(String(repeating: "x", count: 400_000))?.count == 400_000)
    }
}
