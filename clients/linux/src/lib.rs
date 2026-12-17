//! Canopy Linux desktop client: X11 & Wayland session detection, AT-SPI2 background actions,
//! XShape / wlr-layer-shell click-through `draw` overlay, and X11 keysym / evdev keycode mapping.

pub mod atspi;
pub mod backend;
pub mod keysyms;
pub mod overlay_linux;
