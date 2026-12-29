import Foundation
import Testing
@testable import MonitorKit

@MainActor
struct ModelTests {
    let relay = FakeRelay()
    let store = MemoryStore()

    private func model() -> MonitorModel {
        let relay = relay
        return MonitorModel(store: store, calendar: istanbul, clock: { now }) { _, _ in relay }
    }

    private func connected() -> MonitorModel {
        store.saved = "token"
        store.address = "https://relay.example"
        return model()
    }

    @Test func onlyAnAcceptedTokenIsSaved() async {
        let model = model()
        #expect(!model.isConnected && model.address == RelayAddress.sendCopy)
        await relay.set(failure: .wrongToken)
        await model.connect(address: "https://relay.example", token: "wrong")
        #expect(!model.isConnected && store.saved == nil && store.address == nil && model.problem == StatisticsError.wrongToken.errorDescription)
        await relay.set(failure: nil)
        await model.connect(address: "https://relay.example/", token: " right\n")
        #expect(model.isConnected && store.saved == "right" && store.address == "https://relay.example" && model.problem == nil && model.snapshot != nil)
        #expect(self.model().isConnected, "The next start of the app connects by itself.")
        model.disconnect()
        #expect(!model.isConnected && store.saved == nil && model.snapshot == nil)
    }

    @Test func tokenWithoutItsAddressGoesNowhere() async {
        store.saved = "token of another relay"
        let model = model()
        await model.refresh()
        #expect(!model.isConnected && model.address == RelayAddress.sendCopy)
        #expect(await relay.asked.isEmpty)
    }

    @Test func tokenOfTheRetiredRelayGoesToTheNewOne() {
        store.saved = "token"
        store.address = "https://sendcopy-production.up.railway.app"
        var asked: [URL] = []
        let relay = relay
        let model = MonitorModel(store: store, calendar: istanbul, clock: { now }) { url, _ in
            asked.append(url)
            return relay
        }
        #expect(model.isConnected && model.address == RelayAddress.sendCopy)
        #expect(asked.map(\.absoluteString) == [RelayAddress.sendCopy])
    }

    @Test(arguments: [("relay.example", "token"), ("https://relay.example", " "), ("https://relay.example", "to ken"), ("https://relay.example", "tökén")])
    func wrongInputNeverReachesTheRelay(address: String, token: String) async {
        let model = model()
        await model.connect(address: address, token: token)
        #expect(!model.isConnected && model.problem != nil)
        #expect(await relay.asked.isEmpty)
    }

    @Test func keychainProblemIsShown() async {
        store.failure = .unreadable
        store.address = "https://old.example"
        let model = model()
        #expect(!model.isConnected && model.problem != nil)
        await model.connect(address: "https://relay.example", token: "token")
        #expect(!model.isConnected && model.problem != nil && store.address == "https://old.example")
    }

    @Test func lastNumbersStayDuringAProblem() async {
        let model = connected()
        await model.refresh()
        await relay.set(failure: .unreachable("No network."))
        await model.refresh()
        #expect(model.snapshot != nil && model.problem?.contains("No network.") == true)
        await relay.set(failure: nil)
        await model.refresh()
        #expect(model.problem == nil)
    }

    @Test func eachSectionReadsOnlyWhatItShows() async {
        let model = connected()
        await model.refresh()
        model.section = .groups
        model.selectedGroup = 1
        await model.refresh()
        #expect(model.groupActivity?.total.count == 2 && model.activity?.total.count == 5)
        model.selectedGroup = 2
        #expect(model.groupActivity == nil, "The numbers of another group are never shown.")
        model.showTransfers(TransferFilter(groupId: 1))
        await model.refresh()
        #expect(await relay.asked == ["stats 0", "stats 0", "stats 1", "stats 0", "transfers 0"])
    }

    @Test func numbersKeepTheirPeriodUntilNewOnesAreHere() async {
        let model = connected()
        model.section = .groups
        model.selectedGroup = 1
        await model.refresh()
        #expect(model.shownPeriod == .month && model.isLogShort)
        model.period = .year
        #expect(model.shownPeriod == .month && model.snapshot != nil && model.groupActivity == nil)
        await model.refresh()
        #expect(model.shownPeriod == .year && model.groupActivity != nil)
    }

    @Test func answerForAnEarlierPeriodIsDropped() async {
        let model = connected()
        await relay.set { await MainActor.run { model.period = .week } }
        await model.refresh()
        #expect(model.snapshot == nil)
        await relay.set { await MainActor.run { model.disconnect() } }
        await model.refresh()
        #expect(model.snapshot == nil && !model.isConnected)
    }

    @Test func pagesStayWhenNewTransfersArrive() async {
        let model = connected()
        model.section = .transfers
        await relay.set(log: Array(1...8))
        await model.refresh()
        #expect(model.transfers.items.map(\.id) == [8, 7, 6] && model.transfers.hasMore)
        await model.loadMore()
        #expect(model.transfers.items.map(\.id) == [8, 7, 6, 5, 4, 3])
        await relay.set(log: Array(1...10))
        await model.refresh()
        #expect(model.transfers.items.map(\.id) == Array((3...10).reversed()) && model.transfers.hasMore)
        await model.loadMore()
        await model.loadMore()
        #expect(model.transfers.items.map(\.id) == Array((1...10).reversed()) && !model.transfers.hasMore)
        // More new transfers than a page has would leave a gap.
        await relay.set(log: Array(1...20))
        await model.refresh()
        #expect(model.transfers.items.map(\.id) == [20, 19, 18] && model.transfers.hasMore)
    }

    @Test func pageOfAnEarlierFilterIsDropped() async {
        let model = connected()
        model.section = .transfers
        await relay.set(log: Array(1...8))
        await model.refresh()
        await relay.set { await MainActor.run { model.transfers.filter.kind = .text } }
        await model.loadMore()
        #expect(model.transfers.items.isEmpty && !model.transfers.isLoaded && !model.transfers.isLoadingMore)
        model.period = .day
        await model.refresh()
        #expect(model.transfers.items.count == 3 && model.transfers.isLoaded)
    }
}
