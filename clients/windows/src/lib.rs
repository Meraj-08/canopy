//! Canopy Windows desktop client: UI Automation (UIA) background actions,
//! Win32 click-through layered overlay (`draw` support), DXGI capture with privacy blackout,
//! low-level human takeover hooks, window z-order tracker, and raw Win32 FFI bindings.

pub mod backend;
pub mod capture_dxgi;
pub mod executor;
pub mod hooks_win32;
#[cfg(windows)]
pub mod native;
pub mod overlay_win32;
pub mod uia;
pub mod win32_ffi;
pub mod win_keys;
pub mod winlist;
