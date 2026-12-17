//! Canopy Windows desktop client: UI Automation (UIA) background actions,
//! Win32 click-through layered overlay (`draw` support), DPI-aware capture, and VK input tracking.

pub mod backend;
pub mod overlay_win32;
pub mod uia;
pub mod win_keys;
