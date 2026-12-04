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

/// Runs `work` on a fresh `zigner-secret` thread and joins it. A panic, or a
/// failure to spawn or join the thread, fails closed with
/// [`ErrorCode::Internal`].
pub(crate) fn run<T, F>(work: F) -> Result<T, ErrorCode>
where
    F: FnOnce() -> Result<T, ErrorCode> + Send + 'static,
    T: Send + 'static,
{
    let handle = std::thread::Builder::new()
        .name("zigner-secret".to_owned())
        .stack_size(STACK_SIZE)
        .spawn(move || catch_unwind(AssertUnwindSafe(work)))
        .map_err(|_| ErrorCode::Internal)?;
    match handle.join() {
        Ok(Ok(result)) => result,
        _ => Err(ErrorCode::Internal),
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
