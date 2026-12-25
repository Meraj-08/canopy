//! Canopy Linux desktop client: X11 & Wayland session detection, AT-SPI2 background actions,
//! XShape / wlr-layer-shell click-through `draw` overlay, xdg-desktop-portal ScreenCast/RemoteDesktop
//! state machine, XRandR/X11 monitor & window parser, privacy-masked pixel pipeline, and key mappers.

pub mod atspi;
pub mod backend;
pub mod executor;
pub mod keysyms;
#[cfg(target_os = "linux")]
pub mod native;
pub mod overlay_linux;
pub mod pixels;
pub mod portal;
pub mod x11_proto;
