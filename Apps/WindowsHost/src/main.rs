#![cfg_attr(all(windows, not(debug_assertions)), windows_subsystem = "windows")]

#[cfg(windows)]
fn main() {
    nearview_host_windows::native::run();
}

#[cfg(not(windows))]
fn main() {
    eprintln!("Nearview Host requires Windows 10 or 11.");
}
