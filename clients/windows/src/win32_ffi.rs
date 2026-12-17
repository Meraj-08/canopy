//! Native Win32 `user32.dll` FFI bindings (`#[cfg(target_os = "windows")]`) with safe cross-compile stubs.
//! Zero external crate dependencies — links directly to `user32` on Windows targets.

#[cfg(target_os = "windows")]
mod native {
    use std::ffi::c_void;

    #[repr(C)]
    pub struct Point {
        pub x: i32,
        pub y: i32,
    }

    #[link(name = "user32")]
    extern "system" {
        pub fn SetCursorPos(x: i32, y: i32) -> i32;
        pub fn GetCursorPos(lp_point: *mut Point) -> i32;
        pub fn GetForegroundWindow() -> *mut c_void;
        pub fn SetWindowDisplayAffinity(hwnd: *mut c_void, dw_affinity: u32) -> i32;
    }

    pub fn move_cursor(x: i32, y: i32) -> bool {
        unsafe { SetCursorPos(x, y) != 0 }
    }

    pub fn cursor_position() -> Option<(i32, i32)> {
        let mut pt = Point { x: 0, y: 0 };
        let ok = unsafe { GetCursorPos(&mut pt as *mut Point) != 0 };
        if ok { Some((pt.x, pt.y)) } else { None }
    }

    pub fn exclude_window_from_capture(hwnd: usize) -> bool {
        unsafe { SetWindowDisplayAffinity(hwnd as *mut c_void, 0x0000_0011) != 0 }
    }

    pub fn foreground_hwnd() -> usize {
        unsafe { GetForegroundWindow() as usize }
    }
}

#[cfg(not(target_os = "windows"))]
mod native {
    pub fn move_cursor(_x: i32, _y: i32) -> bool {
        false
    }

    pub fn cursor_position() -> Option<(i32, i32)> {
        None
    }

    pub fn exclude_window_from_capture(_hwnd: usize) -> bool {
        false
    }

    pub fn foreground_hwnd() -> usize {
        0
    }
}

pub use native::{cursor_position, exclude_window_from_capture, foreground_hwnd, move_cursor};

pub fn is_native_windows_host() -> bool {
    cfg!(target_os = "windows")
}
