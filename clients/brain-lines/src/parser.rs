//! Deterministic line-by-line parser for Canopy Action-Line DSL.
//!
//! Grammar examples:
//! - `click 0.52 0.34`
//! - `double_click 0.52 0.34`
//! - `right_click 0.52 0.34`
//! - `drag 0.1 0.2 0.6 0.7`
//! - `scroll 0.5 0.5 0 -120`
//! - `type "Hello Canopy"`
//! - `chord cmd+shift+p`
//! - `ax.invoke @btn_save`
//! - `ax.set_value @input_title "Quarterly Plan"`
//! - `draw.circle @c1 0.5 0.5 0.08 "Click here"`
//! - `draw.arrow @a1 0.2 0.2 0.5 0.5 "Next"`
//! - `draw.box @b1 0.1 0.1 0.3 0.2 "Sidebar"`
//! - `draw.highlight @h1 0.2 0.4 0.5 0.06`
//! - `draw.label @l1 0.4 0.3 "Step 1"`
//! - `draw.clear`
//! - `app.open "Google Chrome"`
//! - `wait 500`
//! - `undo`
//! - `say "Opening your notes now"`
//! - `ask_confirm "Send email to team@example.com?"`
//! - `done "Saved and exported PDF"`

use crate::{LineCommand, MouseButton, ParseError};
use canopy_protocol::NormRect;

/// Tokenizes a single DSL line supporting double-quoted strings with `\"`, `\\`, `\n`, `\t`.
pub fn tokenize_line(line: &str) -> Result<Vec<String>, String> {
    let mut tokens = Vec::new();
    let mut chars = line.chars().peekable();

    while let Some(&ch) = chars.peek() {
        if ch.is_whitespace() {
            chars.next();
            continue;
        }
        if ch == '#' && tokens.is_empty() {
            break; // comment line
        }
        if ch == '"' {
            chars.next();
            let mut s = String::new();
            let mut closed = false;
            while let Some(c) = chars.next() {
                if c == '"' {
                    closed = true;
                    break;
                }
                if c == '\\' {
                    match chars.next() {
                        Some('"') => s.push('"'),
                        Some('\\') => s.push('\\'),
                        Some('n') => s.push('\n'),
                        Some('t') => s.push('\t'),
                        Some(other) => {
                            s.push('\\');
                            s.push(other);
                        }
                        None => return Err("Unterminated escape sequence".into()),
                    }
                } else {
                    s.push(c);
                }
            }
            if !closed {
                return Err("Unterminated quoted string".into());
            }
            tokens.push(s);
        } else {
            let mut tok = String::new();
            while let Some(&c) = chars.peek() {
                if c.is_whitespace() {
                    break;
                }
                tok.push(c);
                chars.next();
            }
            tokens.push(tok);
        }
    }
    Ok(tokens)
}

fn parse_norm(s: &str, name: &str) -> Result<f64, String> {
    let v: f64 = s
        .parse()
        .map_err(|_| format!("invalid float for {}: '{}'", name, s))?;
    if !v.is_finite() || !(0.0..=1.0).contains(&v) {
        return Err(format!("{} must be in [0.0, 1.0], got {}", name, v));
    }
    Ok(v)
}

fn parse_i32(s: &str, name: &str) -> Result<i32, String> {
    s.parse::<i32>()
        .map_err(|_| format!("invalid integer for {}: '{}'", name, s))
}

fn require_args(tokens: &[String], min: usize, verb: &str) -> Result<(), String> {
    if tokens.len() < min {
        Err(format!("'{}' requires at least {} argument(s)", verb, min - 1))
    } else {
        Ok(())
    }
}

pub fn parse_line(line: &str, line_number: usize) -> Result<Option<LineCommand>, ParseError> {
    let err = |msg: String| ParseError {
        line_number,
        message: msg,
    };
    let tokens = tokenize_line(line).map_err(err)?;
    if tokens.is_empty() {
        return Ok(None);
    }

    let verb = tokens[0].to_ascii_lowercase();
    let cmd = match verb.as_str() {
        "click" => {
            require_args(&tokens, 3, "click").map_err(err)?;
            LineCommand::Click {
                nx: parse_norm(&tokens[1], "nx").map_err(err)?,
                ny: parse_norm(&tokens[2], "ny").map_err(err)?,
                button: MouseButton::Left,
                double: false,
            }
        }
        "double_click" | "dblclick" => {
            require_args(&tokens, 3, "double_click").map_err(err)?;
            LineCommand::Click {
                nx: parse_norm(&tokens[1], "nx").map_err(err)?,
                ny: parse_norm(&tokens[2], "ny").map_err(err)?,
                button: MouseButton::Left,
                double: true,
            }
        }
        "right_click" | "rclick" => {
            require_args(&tokens, 3, "right_click").map_err(err)?;
            LineCommand::Click {
                nx: parse_norm(&tokens[1], "nx").map_err(err)?,
                ny: parse_norm(&tokens[2], "ny").map_err(err)?,
                button: MouseButton::Right,
                double: false,
            }
        }
        "drag" => {
            require_args(&tokens, 5, "drag").map_err(err)?;
            LineCommand::Drag {
                x1: parse_norm(&tokens[1], "x1").map_err(err)?,
                y1: parse_norm(&tokens[2], "y1").map_err(err)?,
                x2: parse_norm(&tokens[3], "x2").map_err(err)?,
                y2: parse_norm(&tokens[4], "y2").map_err(err)?,
            }
        }
        "scroll" => {
            require_args(&tokens, 5, "scroll").map_err(err)?;
            LineCommand::Scroll {
                nx: parse_norm(&tokens[1], "nx").map_err(err)?,
                ny: parse_norm(&tokens[2], "ny").map_err(err)?,
                dx: parse_i32(&tokens[3], "dx").map_err(err)?,
                dy: parse_i32(&tokens[4], "dy").map_err(err)?,
            }
        }
        "type" => {
            require_args(&tokens, 2, "type").map_err(err)?;
            LineCommand::TypeText {
                text: tokens[1].clone(),
            }
        }
        "key" | "chord" => {
            require_args(&tokens, 2, &verb).map_err(err)?;
            let keys: Vec<String> = tokens[1]
                .split('+')
                .map(|k| k.trim().to_string())
                .filter(|k| !k.is_empty())
                .collect();
            if keys.is_empty() {
                return Err(err("empty key chord".into()));
            }
            LineCommand::KeyChord { keys }
        }
        "ax.invoke" => {
            require_args(&tokens, 2, "ax.invoke").map_err(err)?;
            LineCommand::AxInvoke {
                target_ref: tokens[1].clone(),
            }
        }
        "ax.set_value" => {
            require_args(&tokens, 3, "ax.set_value").map_err(err)?;
            LineCommand::AxSetValue {
                target_ref: tokens[1].clone(),
                value: tokens[2].clone(),
            }
        }
        "ax.focus" => {
            require_args(&tokens, 2, "ax.focus").map_err(err)?;
            LineCommand::AxFocus {
                target_ref: tokens[1].clone(),
            }
        }
        "draw.circle" => {
            require_args(&tokens, 5, "draw.circle").map_err(err)?;
            LineCommand::DrawCircle {
                id: tokens[1].clone(),
                cx: parse_norm(&tokens[2], "cx").map_err(err)?,
                cy: parse_norm(&tokens[3], "cy").map_err(err)?,
                radius: parse_norm(&tokens[4], "radius").map_err(err)?,
                label: tokens.get(5).cloned(),
            }
        }
        "draw.arrow" => {
            require_args(&tokens, 6, "draw.arrow").map_err(err)?;
            LineCommand::DrawArrow {
                id: tokens[1].clone(),
                x1: parse_norm(&tokens[2], "x1").map_err(err)?,
                y1: parse_norm(&tokens[3], "y1").map_err(err)?,
                x2: parse_norm(&tokens[4], "x2").map_err(err)?,
                y2: parse_norm(&tokens[5], "y2").map_err(err)?,
                label: tokens.get(6).cloned(),
            }
        }
        "draw.box" => {
            require_args(&tokens, 6, "draw.box").map_err(err)?;
            LineCommand::DrawBox {
                id: tokens[1].clone(),
                rect: NormRect::new(
                    parse_norm(&tokens[2], "x").map_err(err)?,
                    parse_norm(&tokens[3], "y").map_err(err)?,
                    parse_norm(&tokens[4], "w").map_err(err)?,
                    parse_norm(&tokens[5], "h").map_err(err)?,
                ),
                label: tokens.get(6).cloned(),
            }
        }
        "draw.highlight" => {
            require_args(&tokens, 6, "draw.highlight").map_err(err)?;
            LineCommand::DrawHighlight {
                id: tokens[1].clone(),
                rect: NormRect::new(
                    parse_norm(&tokens[2], "x").map_err(err)?,
                    parse_norm(&tokens[3], "y").map_err(err)?,
                    parse_norm(&tokens[4], "w").map_err(err)?,
                    parse_norm(&tokens[5], "h").map_err(err)?,
                ),
            }
        }
        "draw.label" => {
            require_args(&tokens, 5, "draw.label").map_err(err)?;
            LineCommand::DrawLabel {
                id: tokens[1].clone(),
                x: parse_norm(&tokens[2], "x").map_err(err)?,
                y: parse_norm(&tokens[3], "y").map_err(err)?,
                text: tokens[4].clone(),
            }
        }
        "draw.clear" => LineCommand::DrawClear,
        "app.open" => {
            require_args(&tokens, 2, "app.open").map_err(err)?;
            LineCommand::AppOpen {
                app: tokens[1].clone(),
            }
        }
        "app.switch" => {
            require_args(&tokens, 2, "app.switch").map_err(err)?;
            LineCommand::AppSwitch {
                app: tokens[1].clone(),
            }
        }
        "wait" => {
            require_args(&tokens, 2, "wait").map_err(err)?;
            let ms = tokens[1]
                .parse::<u64>()
                .map_err(|_| err(format!("invalid wait ms '{}'", tokens[1])))?;
            if ms > 60_000 {
                return Err(err("wait duration capped at 60000ms".into()));
            }
            LineCommand::WaitMs { ms }
        }
        "undo" => LineCommand::Undo,
        "say" => {
            require_args(&tokens, 2, "say").map_err(err)?;
            LineCommand::Say {
                text: tokens[1].clone(),
            }
        }
        "ask_confirm" => {
            require_args(&tokens, 2, "ask_confirm").map_err(err)?;
            LineCommand::AskConfirm {
                prompt: tokens[1].clone(),
            }
        }
        "done" => {
            let summary = tokens.get(1).cloned().unwrap_or_else(|| "Completed".into());
            LineCommand::Done { summary }
        }
        other => return Err(err(format!("unknown Canopy action verb '{}'", other))),
    };

    Ok(Some(cmd))
}

pub fn parse_script(script: &str) -> Result<Vec<LineCommand>, ParseError> {
    let mut out = Vec::new();
    for (idx, line) in script.lines().enumerate() {
        if let Some(cmd) = parse_line(line, idx + 1)? {
            out.push(cmd);
        }
    }
    Ok(out)
}
