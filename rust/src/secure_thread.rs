//! Runs secret work on a dedicated thread whose stack is unmapped afterwards.
//!
//! `std::thread` passes only a stack size to `pthread_create`, so on Android
//! (bionic) the stack is allocated with `mmap` by the runtime and unmapped by
//! `pthread_join`. Once [`run`] returns, no page that held the thread's stack
//! (and the seed-derived values in its frames) is mapped in the process; the
//! kernel zero-fills a page before it is reused.

use std::panic::{catch_unwind, AssertUnwindSafe};

use crate::error_code::ErrorCode;

/// Stack size of the secret thread. See the stack demand test below.
pub(crate) const STACK_SIZE: usize = 4 * 1024 * 1024;

// JNI has one vault worker. FRB may review concurrently, but it never starts a
// second secret thread while that worker owns the slot.
#[cfg(target_os = "android")]
static SECRET_THREAD: std::sync::Mutex<()> = std::sync::Mutex::new(());

/// Runs `work` on a fresh `zigner-secret` thread and joins it. A panic, or a
/// failure to spawn or join the thread, fails closed with
/// [`ErrorCode::Internal`].
pub(crate) fn run<T, F>(work: F) -> Result<T, ErrorCode>
where
    F: FnOnce() -> Result<T, ErrorCode> + Send + 'static,
    T: Send + 'static,
{
    #[cfg(target_os = "android")]
    let _slot = SECRET_THREAD.try_lock().map_err(|_| ErrorCode::Internal)?;
    let probe = unmap_check::Probe::new();
    let recorder = probe.recorder();
    let handle = std::thread::Builder::new()
        .name("zigner-secret".to_owned())
        .stack_size(STACK_SIZE)
        .spawn(move || {
            recorder.record();
            catch_unwind(AssertUnwindSafe(work))
        })
        .map_err(|_| ErrorCode::Internal)?;
    let outcome = match handle.join() {
        Ok(Ok(result)) => result,
        _ => Err(ErrorCode::Internal),
    };
    probe.verify()?;
    outcome
}

/// Self-test builds (and unit tests on Android) prove the claim above: the
/// thread records the `/proc/self/maps` range that holds its stack, and after
/// the join that exact range must be gone, on success and on panic alike.
/// Elsewhere this is a no-op. Bionic unmaps a joined thread's stack; glibc
/// keeps it in a stack cache, so the check is not used on Linux hosts.
#[cfg(any(zigner_selftest, all(test, target_os = "android")))]
mod unmap_check {
    use std::sync::{Arc, Mutex};

    use crate::error_code::ErrorCode;

    pub(super) struct Probe(Arc<Mutex<Option<(usize, usize)>>>);
    pub(super) struct Recorder(Arc<Mutex<Option<(usize, usize)>>>);

    impl Probe {
        pub(super) fn new() -> Self {
            Self(Arc::new(Mutex::new(None)))
        }
        pub(super) fn recorder(&self) -> Recorder {
            Recorder(Arc::clone(&self.0))
        }
        /// Fails closed if the stack was never recorded or is still mapped.
        pub(super) fn verify(self) -> Result<(), ErrorCode> {
            let recorded = *self.0.lock().map_err(|_| ErrorCode::Internal)?;
            let Some(range) = recorded else {
                log::error!("secret thread stack was not recorded");
                return Err(ErrorCode::Internal);
            };
            if mappings()?.contains(&range) {
                log::error!("secret thread stack is still mapped after join");
                return Err(ErrorCode::Internal);
            }
            Ok(())
        }
    }

    impl Recorder {
        /// Call on the secret thread: records the mapping that holds its stack.
        pub(super) fn record(&self) {
            let local = 0u8;
            let address = std::hint::black_box(std::ptr::addr_of!(local)) as usize;
            let found = mappings().ok().and_then(|all| {
                all.into_iter()
                    .find(|&(start, end)| (start..end).contains(&address))
            });
            if let Ok(mut slot) = self.0.lock() {
                *slot = found;
            }
        }
    }

    pub(super) fn mappings() -> Result<Vec<(usize, usize)>, ErrorCode> {
        use std::io::Read;
        const MAX_MAP_BYTES: u64 = 8 * 1024 * 1024;
        let mut maps = String::new();
        std::fs::File::open("/proc/self/maps")
            .and_then(|file| file.take(MAX_MAP_BYTES + 1).read_to_string(&mut maps))
            .map_err(|_| ErrorCode::Internal)?;
        if maps.len() as u64 > MAX_MAP_BYTES {
            return Err(ErrorCode::Internal);
        }
        Ok(maps
            .lines()
            .filter_map(|line| {
                let (start, end) = line.split_whitespace().next()?.split_once('-')?;
                Some((
                    usize::from_str_radix(start, 16).ok()?,
                    usize::from_str_radix(end, 16).ok()?,
                ))
            })
            .collect())
    }
}

#[cfg(not(any(zigner_selftest, all(test, target_os = "android"))))]
mod unmap_check {
    use crate::error_code::ErrorCode;

    pub(super) struct Probe;
    pub(super) struct Recorder;

    impl Probe {
        pub(super) fn new() -> Self {
            Self
        }
        pub(super) fn recorder(&self) -> Recorder {
            Recorder
        }
        pub(super) fn verify(self) -> Result<(), ErrorCode> {
            Ok(())
        }
    }

    impl Recorder {
        pub(super) fn record(&self) {}
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    #[test]
    fn results_errors_and_panics_cross_back_as_values() {
        assert_eq!(run(|| Ok(7)), Ok(7));
        assert_eq!(
            run::<(), _>(|| Err(ErrorCode::Digest)),
            Err(ErrorCode::Digest)
        );
        assert_eq!(
            run::<(), _>(|| panic!("synthetic")),
            Err(ErrorCode::Internal)
        );
        assert_eq!(
            std::thread::current().name(),
            Some("secure_thread::tests::results_errors_and_panics_cross_back_as_values")
        );
        assert_eq!(
            run(|| Ok(std::thread::current().name().map(str::to_owned))),
            Ok(Some("zigner-secret".to_owned()))
        );
    }

    /// The success and panic paths both pass the unmapping check, and the
    /// check sees a live stack mapping while the thread runs.
    #[cfg(target_os = "android")]
    #[test]
    fn secret_thread_stack_is_unmapped_after_join() {
        let live = run(|| {
            let local = 0u8;
            let address = std::ptr::addr_of!(local) as usize;
            Ok(unmap_check::mappings()?
                .into_iter()
                .any(|(start, end)| (start..end).contains(&address)))
        });
        assert_eq!(live, Ok(true));
        assert_eq!(
            run::<(), _>(|| panic!("synthetic")),
            Err(ErrorCode::Internal)
        );
        let probe = unmap_check::Probe::new();
        assert_eq!(
            probe.verify(),
            Err(ErrorCode::Internal),
            "unrecorded stack must fail"
        );
    }

    const PAINT: u8 = 0x5a;
    /// Left untouched at the far end of the stack (guard page and margin).
    const BOTTOM_MARGIN: usize = 256 * 1024;
    /// Left untouched just below the painting frame.
    const TOP_MARGIN: usize = 64 * 1024;

    /// Measures the peak stack use of `work` on a [`STACK_SIZE`] thread by
    /// painting the unused stack with a pattern and finding the deepest byte
    /// that changed. Test-only: it writes below the current stack pointer.
    pub(crate) fn peak_stack_use<F: FnOnce() + Send + 'static>(work: F) -> usize {
        std::thread::Builder::new()
            .stack_size(STACK_SIZE)
            .spawn(move || {
                let marker = 0u8;
                let top = std::ptr::addr_of!(marker) as usize;
                let low = top - STACK_SIZE + BOTTOM_MARGIN;
                let high = top - TOP_MARGIN;
                paint(low, high);
                std::hint::black_box(work)();
                let deepest = (low..high)
                    .find(|&address| unsafe { std::ptr::read_volatile(address as *const u8) } != PAINT)
                    .unwrap_or(high);
                top - deepest
            })
            .unwrap()
            .join()
            .unwrap()
    }

    #[inline(never)]
    fn paint(low: usize, high: usize) {
        for address in low..high {
            unsafe { std::ptr::write_volatile(address as *mut u8, PAINT) };
        }
    }

    #[test]
    fn stack_probe_detects_deep_frames() {
        let shallow = peak_stack_use(|| {});
        let deep = peak_stack_use(|| {
            let buffer = std::hint::black_box([1u8; 512 * 1024]);
            std::hint::black_box(&buffer);
        });
        assert!(deep >= shallow + 512 * 1024, "{shallow} {deep}");
    }
}
