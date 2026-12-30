//! Events are hints, not a log. They are kept in a bounded queue that never
//! blocks or closes the connection: when it overflows, the hints are dropped and
//! the reader gets one `core-resync` event instead.
use bytes::Bytes;
use serde_json::{json, Value};
use std::{collections::VecDeque, sync::Mutex};
use tokio::sync::Notify;

/// Emitted when events may have been missed. The host reads its state again:
/// devices, requests to join and pending offers.
pub const RESYNC: &str = "core-resync";
/// Emitted once when the connection is lost. The core reconnects on its own.
pub const OFFLINE: &str = "core-offline";

const CAPACITY: usize = 256;
/// Texts that the host has not taken yet. More are refused, so their sender
/// learns that they did not arrive.
const MOST_TEXTS: usize = 64;

#[derive(Debug)]
pub struct Event {
    pub name: String,
    pub data: Value,
    pub(crate) chunk: Option<Bytes>,
}

impl Event {
    pub(crate) fn new(name: &str, data: Value) -> Self { Self { name: name.into(), data, chunk: None } }

    /// A text of another device. It is content and gets lost if it is dropped.
    fn is_text(&self) -> bool { self.name == "text" || self.name == "text-waiting" || self.name == "code" }
}

#[derive(Default)]
pub(crate) struct EventQueue {
    items: Mutex<VecDeque<Event>>,
    pub ready: Notify,
}

impl EventQueue {
    pub fn push(&self, event: Event) {
        {
            let mut items = self.items.lock().expect("event queue lock");
            // One pending hint is as good as many.
            if event.chunk.is_none() && items.iter().any(|queued| queued.name == event.name && queued.data == event.data) { return; }
            if items.len() >= CAPACITY {
                items.retain(Event::is_text);
                items.push_back(Event::new(RESYNC, json!({"cause":"overflow"})));
            }
            items.push_back(event);
        }
        self.ready.notify_one();
    }

    /// False if there is no room, because the host does not take its texts.
    pub fn push_text(&self, event: Event) -> bool {
        {
            let mut items = self.items.lock().expect("event queue lock");
            if items.iter().filter(|queued| queued.is_text()).count() >= MOST_TEXTS { return false; }
            items.push_back(event);
        }
        self.ready.notify_one();
        true
    }

    pub fn pop(&self) -> Option<Event> { self.items.lock().expect("event queue lock").pop_front() }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn event(name: &str, n: usize) -> Event { Event::new(name, json!({"n":n})) }

    #[test]
    fn overflow_becomes_one_resync_and_keeps_texts_and_newer_events() {
        let queue = EventQueue::default();
        assert!(queue.push_text(event("text", 0)));
        for n in 1..CAPACITY { queue.push(event("old", n)); }
        queue.push(event("new", 0));
        let names: Vec<String> = std::iter::from_fn(|| queue.pop()).map(|event| event.name).collect();
        assert_eq!(names, ["text", RESYNC, "new"]);
    }

    #[test]
    fn repeated_hints_are_merged_and_texts_are_not() {
        let queue = EventQueue::default();
        for _ in 0..5 { queue.push(event("devices-changed", 0)); }
        assert!(queue.pop().is_some() && queue.pop().is_none());
        for _ in 0..MOST_TEXTS { assert!(queue.push_text(event("text", 0))); }
        assert!(!queue.push_text(event("text", 0)), "nobody takes them");
        assert_eq!(std::iter::from_fn(|| queue.pop()).count(), MOST_TEXTS);
    }
}
