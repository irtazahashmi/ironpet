//! Runs a call of the system on its own thread and waits for it at most a set time. A system call that hangs (a picture, an app that
//! does not answer Accessibility) gives the caller an error in time and leaves the channel free for other calls. A thread that never
//! returns counts as stuck. With `max_stuck` of them, further calls fail at once and start nothing, so a hung system cannot pile up
//! threads.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::Arc;
use std::time::Duration;

/// Why `Bounded::run` gave no result.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Unfinished {
    /// The work did not return in time, or earlier work is still stuck.
    Hung,
    /// The thread could not be started.
    NoThread,
}

pub struct Bounded {
    timeout: Duration,
    max_stuck: usize,
    /// How many threads have not returned.
    stuck: Arc<AtomicUsize>,
}

impl Bounded {
    pub fn new(timeout: Duration, max_stuck: usize) -> Self {
        Self { timeout, max_stuck, stuck: Arc::default() }
    }

    pub fn timeout(&self) -> Duration {
        self.timeout
    }

    /// A shorter wait, for tests.
    pub fn with_timeout(mut self, timeout: Duration) -> Self {
        self.timeout = timeout;
        self
    }

    /// How many calls have not returned.
    pub fn stuck(&self) -> usize {
        self.stuck.load(Ordering::SeqCst)
    }

    pub fn max_stuck(&self) -> usize {
        self.max_stuck
    }

    /// Runs `work` on a thread called `name` and waits at most the timeout for its result.
    pub fn run<T: Send + 'static>(&self, name: &str, work: impl FnOnce() -> T + Send + 'static) -> Result<T, Unfinished> {
        self.run_within(name, self.timeout, work)
    }

    /// Like `run`, with a wait of `wait` instead of the timeout (what is left of a call's time).
    pub fn run_within<T: Send + 'static>(&self, name: &str, wait: Duration, work: impl FnOnce() -> T + Send + 'static) -> Result<T, Unfinished> {
        if self.stuck.load(Ordering::SeqCst) >= self.max_stuck {
            return Err(Unfinished::Hung);
        }
        self.stuck.fetch_add(1, Ordering::SeqCst);
        let (tx, rx) = std::sync::mpsc::channel();
        let stuck = self.stuck.clone();
        let spawned = std::thread::Builder::new().name(name.into()).spawn(move || {
            // Counts the thread out even when `work` panics.
            struct Release(Arc<AtomicUsize>);
            impl Drop for Release {
                fn drop(&mut self) {
                    self.0.fetch_sub(1, Ordering::SeqCst);
                }
            }
            let _release = Release(stuck);
            let _ = tx.send(work());
        });
        if spawned.is_err() {
            self.stuck.fetch_sub(1, Ordering::SeqCst);
            return Err(Unfinished::NoThread);
        }
        rx.recv_timeout(wait).map_err(|_| Unfinished::Hung)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn work_that_returns_gives_its_result_and_is_not_counted_as_stuck() {
        let bounded = Bounded::new(Duration::from_secs(5), 2);
        assert_eq!(bounded.run("test", || 7), Ok(7));
        // The thread counts itself out just after it sends.
        for _ in 0..100 {
            if bounded.stuck() == 0 {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(bounded.stuck(), 0);
    }

    #[test]
    fn work_that_never_returns_times_out_and_after_the_limit_calls_fail_at_once() {
        let bounded = Bounded::new(Duration::from_millis(200), 2);
        for n in 0..4 {
            let started = std::time::Instant::now();
            let result = bounded.run("test", || std::thread::sleep(Duration::from_secs(3600)));
            assert_eq!(result, Err(Unfinished::Hung), "call {n}");
            assert!(started.elapsed() < Duration::from_secs(2), "call {n} took {:?}", started.elapsed());
            if n >= 2 {
                assert!(started.elapsed() < Duration::from_millis(100), "call {n} waited");
            }
        }
        assert_eq!(bounded.stuck(), 2);
    }

    #[test]
    fn a_panic_in_the_work_frees_its_place() {
        let bounded = Bounded::new(Duration::from_secs(5), 1);
        assert_eq!(bounded.run("test", || -> u8 { panic!("boom") }), Err(Unfinished::Hung));
        for _ in 0..100 {
            if bounded.stuck() == 0 {
                break;
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        assert_eq!(bounded.stuck(), 0);
        assert_eq!(bounded.run("test", || 1), Ok(1));
    }
}
