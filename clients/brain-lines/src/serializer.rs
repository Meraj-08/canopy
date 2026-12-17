//! Canonical serializer for `LineCommand` with round-trip parity guarantees.

use crate::{LineCommand, MouseButton};

fn quote(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 2);
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\t' => out.push_str("\\t"),
            c => out.push(c),
        }
    }
    out.push('"');
    out
}

pub fn format_command(cmd: &LineCommand) -> String {
    match cmd {
        LineCommand::Click { nx, ny, button, double } => {
            let verb = match (button, double) {
                (MouseButton::Right, _) => "right_click",
                (_, true) => "double_click",
                _ => "click",
            };
            format!("{} {:.4} {:.4}", verb, nx, ny)
        }
        LineCommand::Drag { x1, y1, x2, y2 } => {
            format!("drag {:.4} {:.4} {:.4} {:.4}", x1, y1, x2, y2)
        }
        LineCommand::Scroll { nx, ny, dx, dy } => {
            format!("scroll {:.4} {:.4} {} {}", nx, ny, dx, dy)
        }
        LineCommand::TypeText { text } => format!("type {}", quote(text)),
        LineCommand::KeyChord { keys } => format!("chord {}", keys.join("+")),
        LineCommand::AxInvoke { target_ref } => format!("ax.invoke {}", target_ref),
        LineCommand::AxSetValue { target_ref, value } => {
            format!("ax.set_value {} {}", target_ref, quote(value))
        }
        LineCommand::AxFocus { target_ref } => format!("ax.focus {}", target_ref),
        LineCommand::DrawCircle { id, cx, cy, radius, label } => match label {
            Some(l) => format!("draw.circle {} {:.4} {:.4} {:.4} {}", id, cx, cy, radius, quote(l)),
            None => format!("draw.circle {} {:.4} {:.4} {:.4}", id, cx, cy, radius),
        },
        LineCommand::DrawArrow { id, x1, y1, x2, y2, label } => match label {
            Some(l) => format!("draw.arrow {} {:.4} {:.4} {:.4} {:.4} {}", id, x1, y1, x2, y2, quote(l)),
            None => format!("draw.arrow {} {:.4} {:.4} {:.4} {:.4}", id, x1, y1, x2, y2),
        },
        LineCommand::DrawBox { id, rect, label } => match label {
            Some(l) => format!(
                "draw.box {} {:.4} {:.4} {:.4} {:.4} {}",
                id, rect.x, rect.y, rect.width, rect.height, quote(l)
            ),
            None => format!(
                "draw.box {} {:.4} {:.4} {:.4} {:.4}",
                id, rect.x, rect.y, rect.width, rect.height
            ),
        },
        LineCommand::DrawHighlight { id, rect } => format!(
            "draw.highlight {} {:.4} {:.4} {:.4} {:.4}",
            id, rect.x, rect.y, rect.width, rect.height
        ),
        LineCommand::DrawLabel { id, x, y, text } => {
            format!("draw.label {} {:.4} {:.4} {}", id, x, y, quote(text))
        }
        LineCommand::DrawClear => "draw.clear".into(),
        LineCommand::AppOpen { app } => format!("app.open {}", quote(app)),
        LineCommand::AppSwitch { app } => format!("app.switch {}", quote(app)),
        LineCommand::WaitMs { ms } => format!("wait {}", ms),
        LineCommand::Undo => "undo".into(),
        LineCommand::Say { text } => format!("say {}", quote(text)),
        LineCommand::AskConfirm { prompt } => format!("ask_confirm {}", quote(prompt)),
        LineCommand::Done { summary } => format!("done {}", quote(summary)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::parser::parse_script;

    #[test]
    fn full_script_parses_and_roundtrips() {
        let script = r#"
# Canopy routine example
app.open "Google Chrome"
draw.circle @c1 0.5000 0.2500 0.0600 "Address bar"
ax.set_value @url_bar "https://github.com/Meraj-08/canopy"
chord cmd+enter
wait 400
draw.arrow @a1 0.1000 0.2000 0.4500 0.5000 "Click Star"
click 0.4500 0.5000
say "Starred repository!"
done "Completed"
"#;
        let parsed = parse_script(script).expect("parse");
        assert_eq!(parsed.len(), 9);
        let serialized: Vec<String> = parsed.iter().map(format_command).collect();
        let reparsed = parse_script(&serialized.join("\n")).expect("reparse");
        assert_eq!(parsed, reparsed);
    }

    #[test]
    fn rejects_out_of_bounds_coordinates() {
        let err = parse_script("click 1.5 0.2").unwrap_err();
        assert_eq!(err.line_number, 1);
        assert!(err.message.contains("[0.0, 1.0]"));
    }
}
