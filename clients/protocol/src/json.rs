//! Minimal, strict JSON value serializer & parser for Canopy Protocol v2 envelopes.

use std::collections::BTreeMap;
use std::fmt;

#[derive(Debug, Clone, PartialEq)]
pub enum JsonValue {
    Null,
    Bool(bool),
    Number(f64),
    String(String),
    Array(Vec<JsonValue>),
    Object(BTreeMap<String, JsonValue>),
}

impl JsonValue {
    pub fn obj(entries: Vec<(&str, JsonValue)>) -> Self {
        let mut map = BTreeMap::new();
        for (k, v) in entries {
            map.insert(k.to_string(), v);
        }
        JsonValue::Object(map)
    }

    pub fn get(&self, key: &str) -> Option<&JsonValue> {
        match self {
            JsonValue::Object(map) => map.get(key),
            _ => None,
        }
    }

    pub fn as_str(&self) -> Option<&str> {
        match self {
            JsonValue::String(s) => Some(s.as_str()),
            _ => None,
        }
    }

    pub fn as_f64(&self) -> Option<f64> {
        match self {
            JsonValue::Number(n) => Some(*n),
            _ => None,
        }
    }

    pub fn as_u64(&self) -> Option<u64> {
        self.as_f64().filter(|n| *n >= 0.0).map(|n| n as u64)
    }

    pub fn as_bool(&self) -> Option<bool> {
        match self {
            JsonValue::Bool(b) => Some(*b),
            _ => None,
        }
    }

    pub fn to_json_string(&self) -> String {
        let mut out = String::new();
        self.write_to(&mut out);
        out
    }

    fn write_to(&self, out: &mut String) {
        match self {
            JsonValue::Null => out.push_str("null"),
            JsonValue::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
            JsonValue::Number(n) => {
                if n.is_finite() {
                    if n.fract() == 0.0 && n.abs() < 9_007_199_254_740_992.0 {
                        out.push_str(&format!("{}", *n as i64));
                    } else {
                        out.push_str(&format!("{}", n));
                    }
                } else {
                    out.push_str("null");
                }
            }
            JsonValue::String(s) => write_escaped_string(s, out),
            JsonValue::Array(items) => {
                out.push('[');
                for (i, item) in items.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    item.write_to(out);
                }
                out.push(']');
            }
            JsonValue::Object(map) => {
                out.push('{');
                for (i, (k, v)) in map.iter().enumerate() {
                    if i > 0 {
                        out.push(',');
                    }
                    write_escaped_string(k, out);
                    out.push(':');
                    v.write_to(out);
                }
                out.push('}');
            }
        }
    }

    pub fn parse(input: &str) -> Result<Self, JsonParseError> {
        let mut parser = Parser {
            bytes: input.as_bytes(),
            pos: 0,
        };
        parser.skip_ws();
        let val = parser.parse_value()?;
        parser.skip_ws();
        if parser.pos != parser.bytes.len() {
            return Err(JsonParseError::TrailingCharacters(parser.pos));
        }
        Ok(val)
    }
}

fn write_escaped_string(s: &str, out: &mut String) {
    out.push('"');
    for ch in s.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
    out.push('"');
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum JsonParseError {
    UnexpectedEof,
    UnexpectedByte(u8, usize),
    InvalidNumber(usize),
    InvalidEscape(usize),
    TrailingCharacters(usize),
}

impl fmt::Display for JsonParseError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{:?}", self)
    }
}

impl std::error::Error for JsonParseError {}

struct Parser<'a> {
    bytes: &'a [u8],
    pos: usize,
}

impl<'a> Parser<'a> {
    fn skip_ws(&mut self) {
        while self.pos < self.bytes.len() {
            match self.bytes[self.pos] {
                b' ' | b'\n' | b'\r' | b'\t' => self.pos += 1,
                _ => break,
            }
        }
    }

    fn peek(&self) -> Option<u8> {
        self.bytes.get(self.pos).copied()
    }

    fn parse_value(&mut self) -> Result<JsonValue, JsonParseError> {
        self.skip_ws();
        let b = self.peek().ok_or(JsonParseError::UnexpectedEof)?;
        match b {
            b'n' => self.expect_lit(b"null").map(|_| JsonValue::Null),
            b't' => self.expect_lit(b"true").map(|_| JsonValue::Bool(true)),
            b'f' => self.expect_lit(b"false").map(|_| JsonValue::Bool(false)),
            b'"' => self.parse_string().map(JsonValue::String),
            b'[' => self.parse_array(),
            b'{' => self.parse_object(),
            b'-' | b'0'..=b'9' => self.parse_number(),
            other => Err(JsonParseError::UnexpectedByte(other, self.pos)),
        }
    }

    fn expect_lit(&mut self, lit: &[u8]) -> Result<(), JsonParseError> {
        if self.bytes[self.pos..].starts_with(lit) {
            self.pos += lit.len();
            Ok(())
        } else {
            Err(JsonParseError::UnexpectedByte(self.bytes[self.pos], self.pos))
        }
    }

    fn parse_string(&mut self) -> Result<String, JsonParseError> {
        self.pos += 1; // opening '"'
        let mut out = String::new();
        while self.pos < self.bytes.len() {
            let b = self.bytes[self.pos];
            if b == b'"' {
                self.pos += 1;
                return Ok(out);
            }
            if b == b'\\' {
                self.pos += 1;
                let esc = *self.bytes.get(self.pos).ok_or(JsonParseError::UnexpectedEof)?;
                self.pos += 1;
                match esc {
                    b'"' => out.push('"'),
                    b'\\' => out.push('\\'),
                    b'/' => out.push('/'),
                    b'n' => out.push('\n'),
                    b'r' => out.push('\r'),
                    b't' => out.push('\t'),
                    b'b' => out.push('\u{0008}'),
                    b'f' => out.push('\u{000C}'),
                    b'u' => out.push(self.parse_unicode_escape()?),
                    _ => return Err(JsonParseError::InvalidEscape(self.pos - 1)),
                }
            } else {
                let rest = &self.bytes[self.pos..];
                let end = rest
                    .iter()
                    .position(|b| matches!(b, b'"' | b'\\'))
                    .ok_or(JsonParseError::UnexpectedEof)?;
                let run = std::str::from_utf8(&rest[..end])
                    .map_err(|_| JsonParseError::UnexpectedByte(b, self.pos))?;
                out.push_str(run);
                self.pos += end;
            }
        }
        Err(JsonParseError::UnexpectedEof)
    }

    /// After `\u`. Characters outside the basic plane arrive as two escapes.
    fn parse_unicode_escape(&mut self) -> Result<char, JsonParseError> {
        let start = self.pos;
        let invalid = JsonParseError::InvalidEscape(start);
        let first = self.parse_hex4()?;
        let code = if (0xD800..0xDC00).contains(&first) {
            if !self.bytes[self.pos..].starts_with(b"\\u") {
                return Err(invalid);
            }
            self.pos += 2;
            let second = self.parse_hex4()?;
            if !(0xDC00..0xE000).contains(&second) {
                return Err(invalid);
            }
            0x10000 + ((first - 0xD800) << 10) + (second - 0xDC00)
        } else {
            first
        };
        char::from_u32(code).ok_or(invalid)
    }

    fn parse_hex4(&mut self) -> Result<u32, JsonParseError> {
        let digits = self.bytes.get(self.pos..self.pos + 4).ok_or(JsonParseError::UnexpectedEof)?;
        let mut code = 0;
        for &digit in digits {
            let value = (digit as char).to_digit(16).ok_or(JsonParseError::InvalidEscape(self.pos))?;
            code = code * 16 + value;
        }
        self.pos += 4;
        Ok(code)
    }

    fn parse_number(&mut self) -> Result<JsonValue, JsonParseError> {
        let start = self.pos;
        if self.peek() == Some(b'-') {
            self.pos += 1;
        }
        while let Some(b) = self.peek() {
            if b.is_ascii_digit() || matches!(b, b'.' | b'e' | b'E' | b'+' | b'-') {
                self.pos += 1;
            } else {
                break;
            }
        }
        let slice = std::str::from_utf8(&self.bytes[start..self.pos])
            .map_err(|_| JsonParseError::InvalidNumber(start))?;
        let n = slice
            .parse::<f64>()
            .map_err(|_| JsonParseError::InvalidNumber(start))?;
        Ok(JsonValue::Number(n))
    }

    fn parse_array(&mut self) -> Result<JsonValue, JsonParseError> {
        self.pos += 1; // '['
        let mut items = Vec::new();
        loop {
            self.skip_ws();
            if self.peek() == Some(b']') {
                self.pos += 1;
                return Ok(JsonValue::Array(items));
            }
            items.push(self.parse_value()?);
            self.skip_ws();
            match self.peek() {
                Some(b',') => self.pos += 1,
                Some(b']') => {
                    self.pos += 1;
                    return Ok(JsonValue::Array(items));
                }
                Some(other) => return Err(JsonParseError::UnexpectedByte(other, self.pos)),
                None => return Err(JsonParseError::UnexpectedEof),
            }
        }
    }

    fn parse_object(&mut self) -> Result<JsonValue, JsonParseError> {
        self.pos += 1; // '{'
        let mut map = BTreeMap::new();
        loop {
            self.skip_ws();
            if self.peek() == Some(b'}') {
                self.pos += 1;
                return Ok(JsonValue::Object(map));
            }
            if self.peek() != Some(b'"') {
                return Err(JsonParseError::UnexpectedByte(
                    self.peek().unwrap_or(0),
                    self.pos,
                ));
            }
            let key = self.parse_string()?;
            self.skip_ws();
            if self.peek() != Some(b':') {
                return Err(JsonParseError::UnexpectedByte(
                    self.peek().unwrap_or(0),
                    self.pos,
                ));
            }
            self.pos += 1;
            let val = self.parse_value()?;
            map.insert(key, val);
            self.skip_ws();
            match self.peek() {
                Some(b',') => self.pos += 1,
                Some(b'}') => {
                    self.pos += 1;
                    return Ok(JsonValue::Object(map));
                }
                Some(other) => return Err(JsonParseError::UnexpectedByte(other, self.pos)),
                None => return Err(JsonParseError::UnexpectedEof),
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn json_roundtrip_nested_envelope() {
        let val = JsonValue::obj(vec![
            ("protocol_version", JsonValue::Number(2.0)),
            ("type", JsonValue::String("hello".into())),
            ("capabilities", JsonValue::Array(vec![
                JsonValue::String("draw".into()),
                JsonValue::String("background_ax".into()),
            ])),
            ("ok", JsonValue::Bool(true)),
        ]);
        let s = val.to_json_string();
        let parsed = JsonValue::parse(&s).expect("parse");
        assert_eq!(parsed, val);
    }

    #[test]
    fn unicode_escapes_match_python_json() {
        let text = |json: &str| JsonValue::parse(json).map(|v| v.as_str().unwrap().to_string());
        assert_eq!(text(r#""\u0928\u092e\u0938\u094d\u0924\u0947 \ud83d\ude00 \b\f""#).unwrap(), "नमस्ते 😀 \u{8}\u{c}");
        assert_eq!(text(r#""plain नमस्ते \"quoted\"""#).unwrap(), "plain नमस्ते \"quoted\"");
        for broken in [r#""\ud83d""#, r#""\ud83dx""#, r#""\ude00""#, r#""\ud83d\u0041""#, r#""\u12""#, r#""\u+123""#, r#""abc"#] {
            assert!(JsonValue::parse(broken).is_err(), "{broken}");
        }
    }
}
