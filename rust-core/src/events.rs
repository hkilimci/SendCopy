//! Relay events are hints, not a log. They are kept in a bounded queue that
//! never blocks or closes the connection: when it overflows, the oldest events
//! are dropped and the host gets one `core-resync` event instead.
use serde_json::{json, Value};
use std::{collections::VecDeque, sync::Mutex};
use tokio::sync::Notify;

/// Emitted when events may have been missed. The host reads its state again:
/// devices, pending offers and one-time codes.
pub const RESYNC: &str = "core-resync";
/// Emitted once when the connection is lost. The core reconnects on its own.
pub const OFFLINE: &str = "core-offline";
/// Emitted by the relay when the receiver's list of pending offers changed.
pub(crate) const OFFERS: &str = "transfer-v2-offers";

const CAPACITY: usize = 256;

#[derive(Debug)]
pub struct Event {
    pub name: String,
    pub data: Value,
}

#[derive(Default)]
pub(crate) struct EventQueue {
    items: Mutex<VecDeque<Event>>,
    pub ready: Notify,
    pub offers: Notify,
}

impl EventQueue {
    pub fn push(&self, event: Event) {
        let offers = event.name == OFFERS || event.name == RESYNC;
        {
            let mut items = self.items.lock().expect("event queue lock");
            if items.len() >= CAPACITY {
                items.clear();
                items.push_back(Event { name: RESYNC.into(), data: json!({"cause":"overflow"}) });
            }
            // One pending hint is as good as many.
            if !(offers && items.iter().any(|queued| queued.name == event.name && queued.data == event.data)) {
                items.push_back(event);
            }
        }
        self.ready.notify_one();
        if offers { self.offers.notify_waiters(); }
    }

    pub fn pop(&self) -> Option<Event> {
        self.items.lock().expect("event queue lock").pop_front()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn event(name: &str) -> Event { Event { name: name.into(), data: json!({}) } }

    #[test]
    fn overflow_becomes_one_resync_and_keeps_newer_events() {
        let queue = EventQueue::default();
        for _ in 0..CAPACITY { queue.push(event("old")); }
        queue.push(event("new"));
        let first = queue.pop().unwrap();
        assert_eq!((first.name.as_str(), &first.data["cause"]), (RESYNC, &json!("overflow")));
        assert_eq!(queue.pop().unwrap().name, "new");
        assert!(queue.pop().is_none());
    }

    #[test]
    fn repeated_offer_hints_are_merged() {
        let queue = EventQueue::default();
        for _ in 0..5 { queue.push(event(OFFERS)); }
        assert!(queue.pop().is_some());
        assert!(queue.pop().is_none());
    }
}
