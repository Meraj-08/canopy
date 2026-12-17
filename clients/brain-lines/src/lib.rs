//! Canopy Action-Line DSL (`canopy-brain-lines`):
//! Compact, streaming-friendly, line-oriented command language emitted by LLMs and parsed deterministically
//! in microseconds on macOS, Windows, and Linux.

pub mod parser;
pub mod serializer;

use canopy_protocol::NormRect;

#[derive(Debug, Clone, PartialEq)]
pub enum LineCommand {
    Click { nx: f64, ny: f64, button: MouseButton, double: bool },
    Drag { x1: f64, y1: f64, x2: f64, y2: f64 },
    Scroll { nx: f64, ny: f64, dx: i32, dy: i32 },
    TypeText { text: String },
    KeyChord { keys: Vec<String> },
    AxInvoke { target_ref: String },
    AxSetValue { target_ref: String, value: String },
    AxFocus { target_ref: String },
    DrawCircle { id: String, cx: f64, cy: f64, radius: f64, label: Option<String> },
    DrawArrow { id: String, x1: f64, y1: f64, x2: f64, y2: f64, label: Option<String> },
    DrawBox { id: String, rect: NormRect, label: Option<String> },
    DrawHighlight { id: String, rect: NormRect },
    DrawLabel { id: String, x: f64, y: f64, text: String },
    DrawClear,
    AppOpen { app: String },
    AppSwitch { app: String },
    WaitMs { ms: u64 },
    Undo,
    Say { text: String },
    AskConfirm { prompt: String },
    Done { summary: String },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MouseButton {
    Left,
    Right,
    Middle,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParseError {
    pub line_number: usize,
    pub message: String,
}

impl std::fmt::Display for ParseError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "line {}: {}", self.line_number, self.message)
    }
}

impl std::error::Error for ParseError {}
