//! Pure-Rust RFC 6455 loopback-only (`127.0.0.1` / `::1`) WebSocket client for Canopy Brain.
//! Enforces loopback-only connections so plaintext traffic never leaves localhost.

use canopy_protocol::crypto::sha1_for_websocket;
use std::io::{self, Read, Write};
use std::net::{Shutdown, SocketAddr, TcpStream};
use std::thread;
use std::time::{Duration, Instant};

const WS_GUID: &str = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WsMessage {
    Text(String),
    Binary(Vec<u8>),
    Ping(Vec<u8>),
    Pong(Vec<u8>),
    Close,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedWsUrl {
    pub host: String,
    pub port: u16,
    pub path: String,
}

/// Validates and parses a loopback-only `ws://` URL (`127.0.0.1`, `localhost`, or `[::1]`).
pub fn parse_loopback_ws_url(url: &str) -> Result<ParsedWsUrl, String> {
    let rest = url
        .strip_prefix("ws://")
        .ok_or_else(|| "Only loopback ws:// URLs are permitted".to_string())?;
    let (authority, path) = match rest.find('/') {
        Some(idx) => (&rest[..idx], rest[idx..].to_string()),
        None => (rest, "/".to_string()),
    };
    let (host, port_str) = if authority.starts_with('[') {
        let end = authority
            .find(']')
            .ok_or_else(|| "Malformed IPv6 host in ws URL".to_string())?;
        let h = &authority[1..end];
        let p = authority[end + 1..]
            .strip_prefix(':')
            .unwrap_or("8765");
        (h.to_string(), p)
    } else if let Some(colon) = authority.rfind(':') {
        (authority[..colon].to_string(), &authority[colon + 1..])
    } else {
        (authority.to_string(), "8765")
    };

    if !matches!(host.as_str(), "127.0.0.1" | "localhost" | "::1") {
        return Err(format!(
            "Refusing non-loopback brain host '{}' (security boundary)",
            host
        ));
    }
    let port: u16 = port_str
        .parse()
        .map_err(|_| format!("Invalid port '{}'", port_str))?;
    if port == 0 {
        return Err("Port must be non-zero".to_string());
    }
    Ok(ParsedWsUrl { host, port, path })
}

pub fn base64_encode(input: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let mut out = String::with_capacity(((input.len() + 2) / 3) * 4);
    for chunk in input.chunks(3) {
        let b0 = chunk[0] as u32;
        let b1 = *chunk.get(1).unwrap_or(&0) as u32;
        let b2 = *chunk.get(2).unwrap_or(&0) as u32;
        let triple = (b0 << 16) | (b1 << 8) | b2;
        out.push(TABLE[((triple >> 18) & 0x3F) as usize] as char);
        out.push(TABLE[((triple >> 12) & 0x3F) as usize] as char);
        if chunk.len() > 1 {
            out.push(TABLE[((triple >> 6) & 0x3F) as usize] as char);
        } else {
            out.push('=');
        }
        if chunk.len() > 2 {
            out.push(TABLE[(triple & 0x3F) as usize] as char);
        } else {
            out.push('=');
        }
    }
    out
}

pub fn expected_accept_key(client_key: &str) -> String {
    let mut combined = String::with_capacity(client_key.len() + WS_GUID.len());
    combined.push_str(client_key);
    combined.push_str(WS_GUID);
    let digest = sha1_for_websocket(combined.as_bytes());
    base64_encode(&digest)
}

/// Encodes a client-to-server RFC 6455 masked frame (opcode 0x1 text, 0x2 binary, 0x8 close, 0xA pong).
pub fn encode_client_frame(opcode: u8, payload: &[u8], mask_key: [u8; 4]) -> Vec<u8> {
    let mut frame = Vec::with_capacity(14 + payload.len());
    frame.push(0x80 | (opcode & 0x0F)); // FIN = 1
    let len = payload.len();
    if len <= 125 {
        frame.push(0x80 | (len as u8));
    } else if len <= 65535 {
        frame.push(0x80 | 126);
        frame.extend_from_slice(&(len as u16).to_be_bytes());
    } else {
        frame.push(0x80 | 127);
        frame.extend_from_slice(&(len as u64).to_be_bytes());
    }
    frame.extend_from_slice(&mask_key);
    for (i, &b) in payload.iter().enumerate() {
        frame.push(b ^ mask_key[i % 4]);
    }
    frame
}

/// One clock for TCP connect and the HTTP upgrade, including a half header.
pub const HANDSHAKE_DEADLINE: Duration = Duration::from_secs(3);
/// How often connect rechecks Ctrl-C and Stop while a read is blocked.
const CANCEL_SLICE: Duration = Duration::from_millis(200);
const MAX_FRAME_BYTES: usize = 8 * 1024 * 1024;
const MAX_HTTP_HEADER: usize = 4096;

/// Decodes one complete frame from `buf`. `Ok(None)` means the buffer is a partial frame.
fn take_frame(buf: &[u8]) -> io::Result<Option<(WsMessage, usize)>> {
    if buf.len() < 2 {
        return Ok(None);
    }
    let opcode = buf[0] & 0x0F;
    let masked = (buf[1] & 0x80) != 0;
    let len7 = (buf[1] & 0x7F) as usize;
    let (payload_len, header_len) = match len7 {
        0..=125 => (len7, 2usize),
        126 => {
            if buf.len() < 4 {
                return Ok(None);
            }
            (u16::from_be_bytes([buf[2], buf[3]]) as usize, 4)
        }
        127 => {
            if buf.len() < 10 {
                return Ok(None);
            }
            let wide = u64::from_be_bytes(buf[2..10].try_into().unwrap());
            if wide > MAX_FRAME_BYTES as u64 {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "websocket frame is too large",
                ));
            }
            (wide as usize, 10)
        }
        _ => unreachable!(),
    };
    let mask_len = if masked { 4 } else { 0 };
    let total = header_len
        .checked_add(mask_len)
        .and_then(|n| n.checked_add(payload_len))
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "websocket frame is too large"))?;
    if buf.len() < total {
        return Ok(None);
    }
    let mut payload = buf[header_len + mask_len..total].to_vec();
    if masked {
        let mask = &buf[header_len..header_len + 4];
        for (i, byte) in payload.iter_mut().enumerate() {
            *byte ^= mask[i % 4];
        }
    }
    let message = match opcode {
        0x1 => String::from_utf8(payload)
            .map(WsMessage::Text)
            .map_err(|err| io::Error::new(io::ErrorKind::InvalidData, err))?,
        0x2 => WsMessage::Binary(payload),
        0x8 => WsMessage::Close,
        0x9 => WsMessage::Ping(payload),
        0xA => WsMessage::Pong(payload),
        other => {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                format!("unsupported websocket opcode: {}", other),
            ));
        }
    };
    Ok(Some((message, total)))
}

/// Decodes a single unmasked or masked RFC 6455 frame from any `Read` stream.
/// A timeout here can drop bytes already pulled into an unfinished `read_exact`.
/// The live socket uses [`LoopbackWsClient::recv`], which keeps those bytes.
pub fn read_frame<R: Read>(reader: &mut R) -> io::Result<WsMessage> {
    let mut hdr = [0u8; 2];
    reader.read_exact(&mut hdr)?;
    let opcode = hdr[0] & 0x0F;
    let masked = (hdr[1] & 0x80) != 0;
    let len7 = (hdr[1] & 0x7F) as u64;
    let payload_len = match len7 {
        0..=125 => len7 as usize,
        126 => {
            let mut b = [0u8; 2];
            reader.read_exact(&mut b)?;
            u16::from_be_bytes(b) as usize
        }
        127 => {
            let mut b = [0u8; 8];
            reader.read_exact(&mut b)?;
            let wide = u64::from_be_bytes(b);
            if wide > MAX_FRAME_BYTES as u64 {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "websocket frame is too large",
                ));
            }
            wide as usize
        }
        _ => unreachable!(),
    };
    if payload_len > MAX_FRAME_BYTES {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "websocket frame is too large",
        ));
    }
    let mut mask = [0u8; 4];
    if masked {
        reader.read_exact(&mut mask)?;
    }
    let mut payload = vec![0u8; payload_len];
    reader.read_exact(&mut payload)?;
    if masked {
        for (i, byte) in payload.iter_mut().enumerate() {
            *byte ^= mask[i % 4];
        }
    }
    match opcode {
        0x1 => String::from_utf8(payload)
            .map(WsMessage::Text)
            .map_err(|err| io::Error::new(io::ErrorKind::InvalidData, err)),
        0x2 => Ok(WsMessage::Binary(payload)),
        0x8 => Ok(WsMessage::Close),
        0x9 => Ok(WsMessage::Ping(payload)),
        0xA => Ok(WsMessage::Pong(payload)),
        other => Err(io::Error::new(
            io::ErrorKind::InvalidData,
            format!("unsupported websocket opcode: {}", other),
        )),
    }
}

pub struct LoopbackWsClient {
    stream: TcpStream,
    mask_counter: u32,
    /// Bytes of a frame that arrived before the read timed out.
    pending: Vec<u8>,
    read_timeout: Option<Duration>,
}

impl LoopbackWsClient {
    pub fn connect(url: &str) -> io::Result<Self> {
        Self::connect_until(url, Instant::now() + HANDSHAKE_DEADLINE, || false)
    }

    /// TCP connect and the upgrade share `deadline`. `cancel` is Ctrl-C or Stop.
    /// A silent peer or a half header fails when the deadline passes, or sooner when cancelled.
    pub fn connect_until(
        url: &str,
        deadline: Instant,
        cancel: impl Fn() -> bool,
    ) -> io::Result<Self> {
        let parsed = parse_loopback_ws_url(url)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, e))?;
        let mut stream = connect_loopback(&parsed, deadline, &cancel)?;
        stream.set_write_timeout(Some(slice_until(deadline, &cancel)?))?;
        let client_key = "dGhlIHNhbXBsZSBub25jZQ==";
        let req = format!(
            "GET {} HTTP/1.1\r\nHost: {}:{}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: {}\r\nSec-WebSocket-Version: 13\r\n\r\n",
            parsed.path, parsed.host, parsed.port, client_key
        );
        stream.write_all(req.as_bytes())?;
        stream.flush()?;

        let mut response = Vec::new();
        let mut byte = [0u8; 1];
        while !response.ends_with(b"\r\n\r\n") {
            if response.len() >= MAX_HTTP_HEADER {
                return Err(io::Error::new(
                    io::ErrorKind::InvalidData,
                    "WebSocket upgrade header is too large",
                ));
            }
            let slice = slice_until(deadline, &cancel)?;
            stream.set_read_timeout(Some(slice))?;
            match stream.read_exact(&mut byte) {
                Ok(()) => response.push(byte[0]),
                Err(err) if read_timed_out(&err) => continue,
                Err(err) => return Err(err),
            }
        }
        let header_str = String::from_utf8_lossy(&response);
        let expected = expected_accept_key(client_key);
        if !header_str.starts_with("HTTP/1.1 101") || !header_str.contains(&expected) {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "WebSocket handshake failed Sec-WebSocket-Accept verification",
            ));
        }
        let _ = stream.set_read_timeout(Some(HANDSHAKE_DEADLINE));
        Ok(Self {
            stream,
            mask_counter: 0x51A7_9C31,
            pending: Vec::new(),
            read_timeout: Some(HANDSHAKE_DEADLINE),
        })
    }

    fn next_mask(&mut self) -> [u8; 4] {
        self.mask_counter = self.mask_counter.wrapping_mul(1664525).wrapping_add(1013904223);
        self.mask_counter.to_be_bytes()
    }

    pub fn send_text(&mut self, text: &str) -> io::Result<()> {
        let mask = self.next_mask();
        let frame = encode_client_frame(0x1, text.as_bytes(), mask);
        self.stream.write_all(&frame)?;
        self.stream.flush()
    }

    pub fn send_binary(&mut self, data: &[u8]) -> io::Result<()> {
        let mask = self.next_mask();
        let frame = encode_client_frame(0x2, data, mask);
        self.stream.write_all(&frame)?;
        self.stream.flush()
    }

    pub fn send_pong(&mut self, payload: &[u8]) -> io::Result<()> {
        let mask = self.next_mask();
        let frame = encode_client_frame(0xA, payload, mask);
        self.stream.write_all(&frame)?;
        self.stream.flush()
    }

    pub fn recv(&mut self) -> io::Result<WsMessage> {
        // One poll interval, even when bytes keep arriving. Pending bytes stay for the next call
        // so Stop and the request deadline can run between pieces of a slow frame.
        let started = Instant::now();
        let budget = self.read_timeout.unwrap_or(HANDSHAKE_DEADLINE);
        let mut byte = [0u8; 1];
        loop {
            if let Some((message, used)) = take_frame(&self.pending)? {
                self.pending.drain(..used);
                return Ok(message);
            }
            let left = budget.saturating_sub(started.elapsed());
            if left.is_zero() {
                return Err(io::Error::new(io::ErrorKind::TimedOut, "read interval"));
            }
            self.stream.set_read_timeout(Some(left))?;
            match self.stream.read_exact(&mut byte) {
                Ok(()) => {
                    self.pending.push(byte[0]);
                    self.drain_ready()?;
                }
                Err(err) if read_timed_out(&err) => {
                    let _ = self.stream.set_read_timeout(self.read_timeout);
                    return Err(io::Error::new(io::ErrorKind::TimedOut, "read interval"));
                }
                Err(err) => return Err(err),
            }
        }
    }

    fn drain_ready(&mut self) -> io::Result<()> {
        // One chunk, then the caller parses and checks the deadline. A peer that
        // keeps the socket readable must not hold this call open.
        self.stream.set_nonblocking(true)?;
        let mut chunk = [0u8; 4096];
        let drained = loop {
            match self.stream.read(&mut chunk) {
                Ok(0) => break Ok(()),
                Ok(count) => {
                    self.pending.extend_from_slice(&chunk[..count]);
                    break Ok(());
                }
                Err(err) if read_timed_out(&err) => break Ok(()),
                Err(err) if err.kind() == io::ErrorKind::Interrupted => continue,
                Err(err) => break Err(err),
            }
        };
        let blocking = self.stream.set_nonblocking(false);
        let restore = self.stream.set_read_timeout(self.read_timeout);
        drained.and(blocking).and(restore)
    }

    pub fn set_read_timeout(&mut self, timeout: Option<Duration>) -> io::Result<()> {
        self.read_timeout = timeout;
        self.stream.set_read_timeout(timeout)
    }

    /// Tell the brain this socket is finished, then stop writing.
    pub fn close(&mut self) -> io::Result<()> {
        let mask = self.next_mask();
        let frame = encode_client_frame(0x8, &[], mask);
        self.stream.write_all(&frame)?;
        self.stream.flush()?;
        let _ = self.stream.shutdown(Shutdown::Write);
        Ok(())
    }
}

fn loopback_addrs(parsed: &ParsedWsUrl) -> Vec<SocketAddr> {
    let v4 = SocketAddr::new(std::net::Ipv4Addr::LOCALHOST.into(), parsed.port);
    let v6 = SocketAddr::new(std::net::Ipv6Addr::LOCALHOST.into(), parsed.port);
    match parsed.host.as_str() {
        "::1" => vec![v6],
        "127.0.0.1" => vec![v4],
        // `localhost` may be bound on either loopback address. Try both before the deadline.
        _ => vec![v4, v6],
    }
}

fn connect_loopback(
    parsed: &ParsedWsUrl,
    deadline: Instant,
    cancel: &impl Fn() -> bool,
) -> io::Result<TcpStream> {
    // One shared deadline. A miss on 127.0.0.1 must not consume it before ::1 is tried.
    // Windows often reports a closed port as a timeout rather than connection refused.
    let addrs = loopback_addrs(parsed);
    let mut last = io::Error::new(io::ErrorKind::NotConnected, "no loopback address");
    loop {
        if cancel() {
            return Err(io::Error::new(io::ErrorKind::Interrupted, "stopped"));
        }
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Err(last);
        }
        let pass = Instant::now();
        for addr in &addrs {
            let slice = left.min(CANCEL_SLICE);
            match TcpStream::connect_timeout(addr, slice) {
                Ok(stream) => return Ok(stream),
                Err(err) if err.kind() == io::ErrorKind::Interrupted => return Err(err),
                Err(err) => last = err,
            }
            if cancel() {
                return Err(io::Error::new(io::ErrorKind::Interrupted, "stopped"));
            }
            if deadline.saturating_duration_since(Instant::now()).is_zero() {
                return Err(last);
            }
        }
        // A closed port can fail at once. Wait out the slice before trying again,
        // after every address has already had a turn.
        let spent = pass.elapsed();
        if spent < CANCEL_SLICE {
            thread::sleep(CANCEL_SLICE.saturating_sub(spent));
        }
    }
}

fn slice_until(deadline: Instant, cancel: &impl Fn() -> bool) -> io::Result<Duration> {
    if cancel() {
        return Err(io::Error::new(io::ErrorKind::Interrupted, "stopped"));
    }
    let left = deadline.saturating_duration_since(Instant::now());
    if left.is_zero() {
        return Err(io::Error::new(io::ErrorKind::TimedOut, "handshake deadline"));
    }
    Ok(left.min(CANCEL_SLICE))
}

fn read_timed_out(err: &io::Error) -> bool {
    matches!(err.kind(), io::ErrorKind::TimedOut | io::ErrorKind::WouldBlock)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Cursor;

    #[test]
    fn rejects_non_loopback_hosts() {
        assert!(parse_loopback_ws_url("ws://127.0.0.1:8765/ws").is_ok());
        assert!(parse_loopback_ws_url("ws://[::1]:8765/ws").is_ok());
        assert!(parse_loopback_ws_url("ws://192.168.1.5:8765/ws").is_err());
        assert!(parse_loopback_ws_url("wss://example.com/ws").is_err());
    }

    #[test]
    fn rfc6455_accept_key_matches_spec_vector() {
        // RFC 6455 Section 1.3 official test vector
        assert_eq!(
            expected_accept_key("dGhlIHNhbXBsZSBub25jZQ=="),
            "s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
        );
    }

    #[test]
    fn masked_frame_roundtrips() {
        let raw = encode_client_frame(0x1, b"hello canopy", [0x12, 0x34, 0x56, 0x78]);
        let mut cursor = Cursor::new(raw);
        assert_eq!(
            read_frame(&mut cursor).unwrap(),
            WsMessage::Text("hello canopy".into())
        );
    }
}
