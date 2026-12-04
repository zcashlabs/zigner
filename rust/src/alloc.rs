//! A global allocator that wipes every block before freeing it.
//!
//! Seed-derived values pass through types that do not wipe themselves (for
//! example the Orchard and Sapling key types), so freed heap memory is
//! zeroed for the whole crate.

use core::alloc::{GlobalAlloc, Layout};
use core::mem::MaybeUninit;
use core::sync::atomic::{compiler_fence, Ordering};

use zeroize::Zeroize;

pub struct ZeroizeOnFree<A: GlobalAlloc>(pub A);

// `realloc` keeps the trait default (allocate, copy, `self.dealloc`), never the
// inner `realloc`, so a block that is moved is wiped as well.
unsafe impl<A: GlobalAlloc> GlobalAlloc for ZeroizeOnFree<A> {
    unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
        self.0.alloc(layout)
    }

    unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
        self.0.alloc_zeroed(layout)
    }

    unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
        // The block may be partly uninitialized, so it is never viewed as `[u8]`.
        core::slice::from_raw_parts_mut(ptr.cast::<MaybeUninit<u8>>(), layout.size()).zeroize();
        compiler_fence(Ordering::SeqCst);
        self.0.dealloc(ptr, layout);
    }
}

#[cfg(test)]
mod tests {
    use std::alloc::System;
    use std::sync::atomic::AtomicUsize;

    use super::*;

    /// Asserts, at the moment a block is freed, that it is all zero.
    #[derive(Default)]
    struct RecordingAlloc {
        freed: AtomicUsize,
    }

    unsafe impl GlobalAlloc for RecordingAlloc {
        unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
            System.alloc(layout)
        }

        unsafe fn alloc_zeroed(&self, layout: Layout) -> *mut u8 {
            System.alloc_zeroed(layout)
        }

        unsafe fn dealloc(&self, ptr: *mut u8, layout: Layout) {
            let block = core::slice::from_raw_parts(ptr, layout.size());
            assert!(
                block.iter().all(|&byte| byte == 0),
                "freed block was not wiped"
            );
            self.freed.fetch_add(1, Ordering::SeqCst);
            System.dealloc(ptr, layout);
        }

        unsafe fn realloc(&self, _: *mut u8, _: Layout, _: usize) -> *mut u8 {
            panic!("the inner realloc must never be used");
        }
    }

    unsafe fn fill(ptr: *mut u8, size: usize) {
        for i in 0..size {
            ptr.add(i).write(0xa5);
        }
    }

    #[test]
    fn every_free_path_wipes_the_block() {
        let alloc = ZeroizeOnFree(RecordingAlloc::default());
        unsafe {
            for layout in [
                Layout::from_size_align(64, 8).unwrap(),
                Layout::from_size_align(1000, 1).unwrap(),
                Layout::from_size_align(8192, 4096).unwrap(),
            ] {
                // Plain free.
                let ptr = alloc.alloc(layout);
                assert_eq!(ptr as usize % layout.align(), 0);
                fill(ptr, layout.size());
                alloc.dealloc(ptr, layout);

                // alloc_zeroed.
                let ptr = alloc.alloc_zeroed(layout);
                fill(ptr, layout.size());
                alloc.dealloc(ptr, layout);

                // realloc grow, then shrink: both moved-from blocks are wiped.
                let ptr = alloc.alloc(layout);
                fill(ptr, layout.size());
                let grown = alloc.realloc(ptr, layout, layout.size() * 2);
                assert_eq!(grown as usize % layout.align(), 0);
                assert!(core::slice::from_raw_parts(grown, layout.size())
                    .iter()
                    .all(|&b| b == 0xa5));
                fill(grown, layout.size() * 2);
                let grown_layout =
                    Layout::from_size_align(layout.size() * 2, layout.align()).unwrap();
                let shrunk = alloc.realloc(grown, grown_layout, layout.size() / 2);
                alloc.dealloc(
                    shrunk,
                    Layout::from_size_align(layout.size() / 2, layout.align()).unwrap(),
                );
            }
        }
        assert_eq!(alloc.0.freed.load(Ordering::SeqCst), 3 * 5);
    }
}
