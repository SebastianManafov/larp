//! Optional RAM tier for already-validated decoded disk-cache payloads.

use std::{
    collections::{HashMap, VecDeque},
    hash::Hash,
    sync::Arc,
    time::{Duration, Instant},
};

const HEADROOM: u64 = 8 << 30;

pub(super) fn capacity(raw: Option<&str>) -> Option<u64> {
    let mb = raw?.trim().parse::<u64>().ok()?.min(8192);
    (mb != 0).then_some(mb << 20)
}

pub(super) fn eligible(len: usize) -> bool {
    (4096..=8 << 20).contains(&len)
}

struct Entry<L> {
    location: L,
    path: Box<str>,
    bytes: Arc<[u8]>,
}

pub(super) struct Cache<K, L> {
    entries: HashMap<K, Entry<L>>,
    fifo: VecDeque<K>,
    /// Payload bytes retained by the cache. Active readers may temporarily
    /// retain a reference after eviction, bounded by the workers and entry cap.
    bytes: u64,
    ceiling: u64,
    limit: u64,
    sampled: Option<Instant>,
    hits: u64,
    hit_bytes: u64,
}

impl<K: Hash + Eq + Copy, L: Eq> Cache<K, L> {
    pub(super) fn new(ceiling: u64) -> Self {
        Self {
            entries: HashMap::new(), fifo: VecDeque::new(), bytes: 0, ceiling,
            limit: 0, sampled: None, hits: 0, hit_bytes: 0,
        }
    }

    pub(super) fn refresh(&mut self, now: Instant, available: impl FnOnce() -> Option<u64>) {
        if self.sampled.is_some_and(|last| now.saturating_duration_since(last) < Duration::from_secs(1)) {
            return;
        }
        self.sampled = Some(now);
        // The OS counters already include resident cache allocations.
        self.limit = available().map_or(0, |room| self.ceiling.min(room.saturating_add(self.bytes).saturating_sub(HEADROOM)));
        self.trim(self.limit);
    }

    fn trim(&mut self, limit: u64) {
        while self.bytes > limit {
            let key = self.fifo.pop_front().expect("cache bytes imply FIFO entries");
            let entry = self.entries.remove(&key).expect("FIFO entry is indexed");
            self.bytes -= entry.bytes.len() as u64;
        }
    }

    pub(super) fn get(&mut self, key: K, location: L, path: &str) -> Option<Arc<[u8]>> {
        let entry = self.entries.get(&key)?;
        if entry.location != location || &*entry.path != path {
            return None;
        }
        self.hits += 1;
        self.hit_bytes += entry.bytes.len() as u64;
        Some(Arc::clone(&entry.bytes))
    }

    pub(super) fn can_insert(&self, key: K, len: usize) -> bool {
        eligible(len) && len as u64 <= self.limit && !self.entries.contains_key(&key)
    }

    pub(super) fn insert(&mut self, key: K, location: L, path: &str, bytes: Arc<[u8]>) {
        let n = bytes.len() as u64;
        if !self.can_insert(key, bytes.len()) {
            return;
        }
        self.trim(self.limit - n);
        self.entries.insert(key, Entry { location, path: path.into(), bytes });
        self.fifo.push_back(key);
        self.bytes += n;
    }

    pub(super) fn report(&mut self) -> (u64, u64, u64, u64) {
        (std::mem::take(&mut self.hits), std::mem::take(&mut self.hit_bytes), self.bytes, self.limit)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn disabled_by_default_and_explicit_budget_is_capped() {
        for setting in [None, Some("bad"), Some("0")] {
            assert_eq!(capacity(setting), None);
        }
        assert_eq!(capacity(Some(" 256 ")), Some(256 << 20));
        assert_eq!(capacity(Some("16000")), Some(8 << 30));
    }

    #[test]
    fn validates_identity_limits_residency_and_preserves_live_readers() {
        let now = Instant::now();
        let mut cache = Cache::new(8192);
        cache.refresh(now, || Some(HEADROOM + 8192));
        for n in 1..=2 {
            cache.insert(n, n, "archive", vec![n; 4096].into());
        }
        assert!(cache.get(1, 2, "archive").is_none());
        assert!(cache.get(1, 1, "other").is_none());
        let held = cache.get(1, 1, "archive").unwrap();
        cache.insert(3, 3, "archive", vec![3; 4096].into());
        assert!(cache.get(1, 1, "archive").is_none());
        assert_eq!(held[0], 1);
        assert_eq!(cache.report(), (1, 4096, 8192, 8192));
        cache.refresh(now + Duration::from_secs(1), || Some(HEADROOM - 4096));
        assert_eq!(cache.report(), (0, 0, 4096, 4096));
        cache.refresh(now + Duration::from_secs(2), || None);
        assert_eq!(cache.report(), (0, 0, 0, 0));
    }
}
