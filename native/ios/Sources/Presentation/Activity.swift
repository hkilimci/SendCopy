import Session
import Foundation
import Observation

/// A message for the user. The number tells two equal messages apart.
public struct Message: Equatable, Identifiable, Sendable {
    public let id: Int
    public let text: String
}

/// What the app is doing now, and the last message for the user.
@MainActor
@Observable
public final class Activity {
    public private(set) var message: Message?
    /// The longer action that runs now. Buttons that would start another one are off meanwhile.
    public private(set) var current: String?
    @ObservationIgnored private var number = 0

    init() {}

    public func note(_ text: String) {
        number += 1
        message = Message(id: number, text: text)
    }

    /// The screen has shown this message. A newer one stays.
    public func shown(_ message: Message) { if self.message == message { self.message = nil } }

    /// Runs one longer action at a time.
    func run(_ name: String, done: String? = nil, _ action: @escaping @MainActor () async throws -> Void) {
        guard current == nil else { return }
        current = name
        attempt(done: done) { [self] in
            defer { current = nil }
            try await action()
        }
    }

    /// Runs an action that may overlap with others. A failure becomes the message.
    func attempt(done: String? = nil, _ action: @escaping @MainActor () async throws -> Void) {
        Task {
            let before = number
            do {
                try await action()
                // The action may have reported something more important meanwhile.
                if let done, number == before { note(done) }
            } catch { note(error.localizedDescription) }
        }
    }
}

/// Moments at which texts with a time are computed again.
@MainActor
@Observable
final class Ticker {
    private(set) var minute: Date
    private(set) var second: Date
    @ObservationIgnored private let clock: any Clock

    init(_ clock: any Clock) {
        self.clock = clock
        minute = clock.now
        second = clock.now
    }

    func tick() {
        let now = clock.now
        if now >= minute + 30 || now < minute { minute = now }
        // A screen that shows no seconds does not read this, so it is not drawn again.
        if now >= second + 0.4 || now < second { second = now }
    }
}
