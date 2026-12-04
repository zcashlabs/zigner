//! Process-wide Rust setup: logging and the panic hook.
//!
//! Called from both `JNI_OnLoad` and the FRB `init_app`, whichever runs first.
//! Nothing else may install a panic hook or a logger; in particular FRB's
//! default user utilities (which log at `Trace`, set `RUST_BACKTRACE` and
//! chain a payload-printing hook) are never set up.

use std::sync::Once;

static INIT: Once = Once::new();

#[cfg(test)]
static INSTALLS: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

pub(crate) fn init() {
    INIT.call_once(|| {
        #[cfg(test)]
        INSTALLS.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        // The default hook prints the panic payload before `catch_unwind` runs.
        std::panic::set_hook(Box::new(panic_hook));
        #[cfg(debug_assertions)]
        flutter_rust_bridge::setup_log_to_console(log::LevelFilter::Debug);
        #[cfg(not(debug_assertions))]
        log::set_max_level(log::LevelFilter::Off);
    });
}

/// Never prints the payload. Debug builds log only where the panic happened.
fn panic_hook(info: &std::panic::PanicHookInfo<'_>) {
    #[cfg(debug_assertions)]
    if let Some(location) = info.location() {
        log::error!("Rust panic at {}:{}", location.file(), location.line());
        #[cfg(test)]
        eprintln!("Rust panic at {}:{}", location.file(), location.line());
    }
    #[cfg(not(debug_assertions))]
    let _ = info;
}

#[cfg(test)]
mod tests {
    use std::process::Command;

    const CHILD: &str = "ZIGNER_RUNTIME_INIT_CHILD";
    const MARKER: &str = "zigner-panic-marker-7f3a";

    /// Runs in a child process so the hook never affects the other tests.
    #[test]
    fn child_process_body() {
        if std::env::var_os(CHILD).is_none() {
            return;
        }
        let threads = (0..8)
            .map(|_| std::thread::spawn(super::init))
            .collect::<Vec<_>>();
        for thread in threads {
            thread.join().unwrap();
        }
        assert_eq!(super::INSTALLS.load(std::sync::atomic::Ordering::SeqCst), 1);
        let caught = std::panic::catch_unwind(|| panic!("{MARKER}"));
        assert!(caught.is_err());
        println!("CHILD_DONE");
    }

    #[test]
    fn hook_is_installed_once_and_never_prints_the_payload() {
        let output = Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "runtime_init::tests::child_process_body",
                "--nocapture",
                "--test-threads=1",
            ])
            .env(CHILD, "1")
            .output()
            .unwrap();
        let stdout = String::from_utf8_lossy(&output.stdout);
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(output.status.success(), "{stdout}\n{stderr}");
        assert!(stdout.contains("CHILD_DONE"), "{stdout}");
        assert!(stderr.contains("Rust panic at"), "{stderr}");
        assert!(
            !stdout.contains(MARKER) && !stderr.contains(MARKER),
            "{stderr}"
        );
    }

    #[test]
    fn frb_default_user_utils_are_never_called() {
        let needle = ["setup_default", "_user_utils"].concat();
        let src = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
        let mut stack = vec![src];
        while let Some(dir) = stack.pop() {
            for entry in std::fs::read_dir(dir).unwrap() {
                let path = entry.unwrap().path();
                if path.is_dir() {
                    stack.push(path);
                } else if path.extension().is_some_and(|e| e == "rs") {
                    let text = std::fs::read_to_string(&path).unwrap();
                    assert!(!text.contains(&needle), "{}", path.display());
                }
            }
        }
    }

    #[test]
    fn unwinding_is_pinned_for_both_profiles() {
        let manifest = include_str!("../Cargo.toml");
        for profile in ["[profile.dev]", "[profile.release]"] {
            let section = manifest.split(profile).nth(1).unwrap();
            let section = section.split("\n[").next().unwrap();
            assert!(section.contains("panic = \"unwind\""), "{profile}");
        }
    }
}
