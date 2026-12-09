use std::{
    sync::{
        atomic::{AtomicBool, AtomicU64, Ordering::SeqCst},
        Condvar, Mutex,
    },
    time::Duration,
};

pub(super) struct NatTestWorker<'a> {
    epoch: &'a AtomicU64,
    running: AtomicBool,
    // Serialize a probe's final epoch check and write with a network reset.
    cache_lock: Mutex<()>,
    changed: Condvar,
}

impl<'a> NatTestWorker<'a> {
    pub(super) const fn new(epoch: &'a AtomicU64) -> Self {
        Self {
            epoch,
            running: AtomicBool::new(false),
            cache_lock: Mutex::new(()),
            changed: Condvar::new(),
        }
    }

    pub(super) fn invalidate(&self, clear: impl FnOnce()) {
        let _guard = self.cache_lock.lock().unwrap();
        clear();
        self.epoch.fetch_add(1, SeqCst);
        self.changed.notify_all();
    }

    pub(super) fn publish(&self, epoch: u64, write: impl FnOnce()) -> bool {
        let _guard = self.cache_lock.lock().unwrap();
        if self.epoch.load(SeqCst) != epoch {
            return false;
        }
        write();
        true
    }

    pub(super) fn try_start(&self) -> bool {
        self.running
            .compare_exchange(false, true, SeqCst, SeqCst)
            .is_ok()
    }

    // Called by the worker that won try_start(). A reset wakes a sleeping worker
    // and gives the new route a fresh backoff schedule.
    pub(super) fn run(&self, mut probe: impl FnMut(u64) -> bool) {
        loop {
            let epoch = self.epoch.load(SeqCst);
            let mut delay_secs = 0;
            while self.epoch.load(SeqCst) == epoch && !probe(epoch) {
                delay_secs = (delay_secs * 2 + 1).min(300);
                let guard = self.cache_lock.lock().unwrap();
                drop(
                    self.changed
                        .wait_timeout_while(guard, Duration::from_secs(delay_secs), |_| {
                            self.epoch.load(SeqCst) == epoch
                        })
                        .unwrap(),
                );
            }
            if self.epoch.load(SeqCst) != epoch {
                continue;
            }
            // A reset could have tried to start a worker just before this release.
            if !self.release_and_reclaim_if_changed(epoch) {
                return;
            }
        }
    }

    fn release_and_reclaim_if_changed(&self, epoch: u64) -> bool {
        self.running.store(false, SeqCst);
        self.epoch.load(SeqCst) != epoch && self.try_start()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    #[test]
    fn handoff_during_probe_discards_old_result_and_retests_on_the_same_worker() {
        let epoch = AtomicU64::new(0);
        let worker = NatTestWorker::new(&epoch);
        let cache = Cell::new(1);
        let mut attempts = Vec::new();
        assert!(worker.try_start());
        worker.run(|generation| {
            attempts.push(generation);
            if generation == 0 {
                worker.invalidate(|| cache.set(0));
                assert!(!worker.try_start());
                assert!(!worker.publish(generation, || cache.set(1)));
                assert_eq!(cache.get(), 0);
            } else {
                assert!(worker.publish(generation, || cache.set(2)));
            }
            true
        });
        assert_eq!(attempts, [0, 1]);
        assert_eq!(cache.get(), 2);
        assert!(!worker.publish(0, || cache.set(1)));
        assert_eq!(cache.get(), 2);
    }

    #[test]
    fn reset_in_the_release_window_reclaims_one_worker_for_the_new_epoch() {
        let epoch = AtomicU64::new(0);
        let worker = NatTestWorker::new(&epoch);
        assert!(worker.try_start());
        worker.invalidate(|| {});
        assert!(!worker.try_start());
        assert!(worker.release_and_reclaim_if_changed(0));
        assert!(!worker.try_start());
        assert!(!worker.release_and_reclaim_if_changed(1));
        assert!(worker.try_start());
    }
}
