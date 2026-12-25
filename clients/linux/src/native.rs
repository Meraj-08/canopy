//! The real Linux desktop: AT-SPI over D-Bus, and X11 for keys, clicks and the
//! takeover monitor. Decisions live in `executor.rs`; this file only calls.

use crate::executor::{find_keycode, is_password, same_scale, state, AtSpiObject, InputLost, LinuxDesktop};
use canopy_client_core::executor::{
    Bounds, Delivery, ExecutionAuthority, PersonInput, PlatformError, StopCause, WindowIdentity,
};
use serde::{de::DeserializeOwned, Serialize};
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};
use x11rb::connection::Connection as _;
use x11rb::protocol::xinput::{self, ConnectionExt as _};
use x11rb::protocol::xproto::{AtomEnum, ConnectionExt as _};
use x11rb::protocol::xtest::ConnectionExt as _;
use x11rb::protocol::Event;
use x11rb::rust_connection::RustConnection;
use zbus::{zvariant::DynamicType, OwnedObjectPath, OwnedVariant};

const ACCESSIBLE: &str = "org.a11y.atspi.Accessible";
const ACTION: &str = "org.a11y.atspi.Action";
const COMPONENT: &str = "org.a11y.atspi.Component";
const TEXT: &str = "org.a11y.atspi.Text";
const EDITABLE_TEXT: &str = "org.a11y.atspi.EditableText";
const NULL_PATH: &str = "/org/a11y/atspi/null";
const SCREEN: u32 = 0;

const CALL_TIMEOUT: Duration = Duration::from_secs(1);
const SCAN_TIME: Duration = Duration::from_secs(4);
const MAX_OBJECTS: usize = 4_000;
const MAX_TEXT: i32 = 200_000;
const MAX_DEPTH: usize = 64;

type Reference = (String, OwnedObjectPath);

fn problem(error: impl std::fmt::Display) -> PlatformError {
    PlatformError(format!("The desktop could not be read: {error}"))
}

fn lost<E>(_: E) -> InputLost {
    InputLost
}

fn split(handle: &str) -> Result<(&str, &str), PlatformError> {
    handle.split_once('|').ok_or_else(|| PlatformError::new("Unknown control."))
}

fn join((bus, path): &Reference) -> String {
    format!("{bus}|{}", path.as_str())
}

/// What an object inherits from the objects around it.
#[derive(Clone, Copy, Default)]
struct Surroundings {
    web: bool,
    dialog: bool,
}

pub struct NativeLinux {
    bus: zbus::Connection,
    x: Option<X11>,
    monitor: Option<TakeoverMonitor>,
    /// From the latest reading of the window.
    surroundings: HashMap<String, Surroundings>,
}

impl NativeLinux {
    /// `wayland` leaves out all X11 input, even when XWayland is running: its
    /// synthetic input cannot reach most windows there.
    pub fn connect(authority: ExecutionAuthority, wayland: bool) -> Result<Self, PlatformError> {
        let bus = zbus::block_on(async {
            let session = zbus::connection::Builder::session().method_timeout(CALL_TIMEOUT).build().await?;
            let reply = session
                .call_method(Some("org.a11y.Bus"), "/org/a11y/bus", Some("org.a11y.Bus"), "GetAddress", &())
                .await?;
            let address: String = reply.body().deserialize()?;
            zbus::connection::Builder::address(address.as_str()).method_timeout(CALL_TIMEOUT).build().await
        })
        .map_err(|_| PlatformError::new("Accessibility is not available on this desktop."))?;
        let x = if wayland { None } else { X11::connect().ok() };
        let monitor = x.as_ref().and_then(|_| TakeoverMonitor::start(authority));
        Ok(Self { bus, x, monitor, surroundings: HashMap::new() })
    }

    fn call<B, R>(&self, bus: &str, path: &str, interface: &str, method: &str, body: &B) -> zbus::Result<R>
    where
        B: Serialize + DynamicType,
        R: DeserializeOwned + zbus::zvariant::Type,
    {
        let reply = zbus::block_on(self.bus.call_method(Some(bus), path, Some(interface), method, body))?;
        reply.body().deserialize()
    }

    fn property<R>(&self, bus: &str, path: &str, interface: &str, name: &str) -> zbus::Result<R>
    where
        R: TryFrom<OwnedVariant>,
    {
        let value: OwnedVariant = self.call(bus, path, "org.freedesktop.DBus.Properties", "Get", &(interface, name))?;
        R::try_from(value).map_err(|_| zbus::Error::Failure(format!("unexpected type of {name}")))
    }

    fn states(&self, bus: &str, path: &str) -> zbus::Result<u64> {
        let words: Vec<u32> = self.call(bus, path, ACCESSIBLE, "GetState", &())?;
        Ok(u64::from(words.first().copied().unwrap_or(0)) | u64::from(words.get(1).copied().unwrap_or(0)) << 32)
    }

    fn children(&self, bus: &str, path: &str) -> zbus::Result<Vec<Reference>> {
        self.call(bus, path, ACCESSIBLE, "GetChildren", &())
    }

    fn extents(&self, bus: &str, path: &str) -> zbus::Result<Bounds> {
        let (x, y, width, height): (i32, i32, i32, i32) = self.call(bus, path, COMPONENT, "GetExtents", &(SCREEN,))?;
        Ok(Bounds { x, y, width, height })
    }

    fn identity(&self, handle: &str) -> Result<WindowIdentity, PlatformError> {
        let (bus, path) = split(handle)?;
        let pid: u32 = self
            .call(
                "org.freedesktop.DBus",
                "/org/freedesktop/DBus",
                "org.freedesktop.DBus",
                "GetConnectionUnixProcessID",
                &(bus,),
            )
            .map_err(problem)?;
        let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).map_err(problem)?;
        let program = std::fs::read_link(format!("/proc/{pid}/exe")).map_err(problem)?;
        let app_id = program.file_name().and_then(|name| name.to_str()).ok_or_else(|| problem("unnamed program"))?;
        Ok(WindowIdentity {
            pid,
            process_start: process_start(&stat).ok_or_else(|| problem("unknown process"))?,
            window: handle.to_string(),
            // An update replaces the file of a running program.
            app_id: app_id.trim_end_matches(" (deleted)").to_string(),
            title: self.property(bus, path, ACCESSIBLE, "Name").map_err(problem)?,
        })
    }

    fn read(&self, handle: &str, around: Surroundings) -> zbus::Result<AtSpiObject> {
        let (bus, path) = split(handle).map_err(|error| zbus::Error::Failure(error.0))?;
        let interfaces: Vec<String> = self.call(bus, path, ACCESSIBLE, "GetInterfaces", &())?;
        let has = |name: &str| interfaces.iter().any(|interface| interface == name);
        let mut object = AtSpiObject {
            handle: handle.to_string(),
            role: self.call(bus, path, ACCESSIBLE, "GetRoleName", &())?,
            name: self.property(bus, path, ACCESSIBLE, "Name")?,
            states: self.states(bus, path)?,
            editable_text: has(EDITABLE_TEXT),
            in_web_page: around.web,
            in_dialog: around.dialog,
            ..Default::default()
        };
        if has(COMPONENT) {
            object.bounds = self.extents(bus, path)?;
        }
        if has(ACTION) {
            let count: i32 = self.property(bus, path, ACTION, "NActions")?;
            for index in 0..count.clamp(0, 16) {
                object.actions.push(self.call(bus, path, ACTION, "GetName", &(index,))?);
            }
        }
        if has(TEXT) && object.has(state::EDITABLE) && !is_password(&object) {
            self.read_text(bus, path, &mut object)?;
        }
        Ok(object)
    }

    fn read_text(&self, bus: &str, path: &str, object: &mut AtSpiObject) -> zbus::Result<()> {
        let count: i32 = self.property(bus, path, TEXT, "CharacterCount")?;
        if !(0..=MAX_TEXT).contains(&count) {
            return Ok(());
        }
        let text: String = self.call(bus, path, TEXT, "GetText", &(0i32, count))?;
        let caret: i32 = self.property(bus, path, TEXT, "CaretOffset")?;
        let selections: i32 = self.call(bus, path, TEXT, "GetNSelections", &())?;
        // Qt counts UTF-16 units. Offsets are only usable when both counts agree.
        if text.chars().count() == count as usize && text.encode_utf16().count() == count as usize {
            if selections == 0 {
                object.caret = usize::try_from(caret).ok();
            } else if selections == 1 {
                let (start, end): (i32, i32) = self.call(bus, path, TEXT, "GetSelection", &(0i32,))?;
                object.selection = usize::try_from(start.min(end)).ok().zip(usize::try_from(start.max(end)).ok());
            }
        }
        object.text = Some(text);
        Ok(())
    }

    /// Any answer other than a clear yes leaves doubt about the effect.
    fn write<B>(&self, handle: &str, interface: &str, method: &str, body: &B) -> Delivery
    where
        B: Serialize + DynamicType,
    {
        let Ok((bus, path)) = split(handle) else {
            return Delivery::NotSent("Unknown control.".into());
        };
        match self.call::<B, bool>(bus, path, interface, method, body) {
            Ok(true) => Delivery::Delivered,
            _ => Delivery::Unknown,
        }
    }
}

/// Field 22 of `/proc/<pid>/stat`. The program name in field 2 can hold anything.
fn process_start(stat: &str) -> Option<u64> {
    stat.rsplit_once(')')?.1.split_whitespace().nth(19)?.parse().ok()
}

impl LinuxDesktop for NativeLinux {
    fn active_window(&mut self) -> Result<WindowIdentity, PlatformError> {
        let apps = self
            .children("org.a11y.atspi.Registry", "/org/a11y/atspi/accessible/root")
            .map_err(problem)?;
        let mut active = Vec::new();
        for (bus, path) in &apps {
            // One frozen program must not hide the others. If it was the active
            // one, no window is found, or the X server names another owner.
            let Ok(windows) = self.children(bus, path) else { continue };
            for window in windows {
                if self.states(&window.0, window.1.as_str()).is_ok_and(|states| states & (1 << state::ACTIVE) != 0) {
                    active.push(join(&window));
                }
            }
        }
        match active.as_slice() {
            [only] => self.identity(only),
            [] => Err(PlatformError::new("No accessible window is in front.")),
            _ => Err(PlatformError::new("More than one window says it is in front.")),
        }
    }

    fn window(&mut self, window: &str) -> Result<WindowIdentity, PlatformError> {
        let (bus, path) = split(window)?;
        // Fails when the window is closed.
        self.states(bus, path).map_err(problem)?;
        self.identity(window)
    }

    fn objects(&mut self, window: &WindowIdentity) -> Result<(Vec<AtSpiObject>, bool), PlatformError> {
        let started = Instant::now();
        let mut objects = Vec::new();
        let mut complete = true;
        let mut surroundings = HashMap::new();
        let mut waiting = vec![(window.window.clone(), Surroundings::default(), 0)];
        while let Some((handle, around, depth)) = waiting.pop() {
            if objects.len() >= MAX_OBJECTS || started.elapsed() > SCAN_TIME || depth > MAX_DEPTH {
                complete = false;
                break;
            }
            if surroundings.contains_key(&handle) {
                continue;
            }
            let Ok(object) = self.read(&handle, around) else {
                complete = false;
                continue;
            };
            surroundings.insert(handle.clone(), around);
            let inside = Surroundings {
                web: around.web || matches!(object.role.as_str(), "document web" | "document frame"),
                dialog: around.dialog
                    || matches!(object.role.as_str(), "dialog" | "alert" | "file chooser")
                    || object.has(state::MODAL),
            };
            let (bus, path) = split(&handle)?;
            match self.children(bus, path) {
                Ok(children) => waiting.extend(
                    children
                        .iter()
                        .rev()
                        .filter(|child| child.1.as_str() != NULL_PATH)
                        .map(|child| (join(child), inside, depth + 1)),
                ),
                Err(_) => complete = false,
            }
            objects.push(object);
        }
        self.surroundings = surroundings;
        Ok((objects, complete))
    }

    fn object(&mut self, handle: &str) -> Result<AtSpiObject, PlatformError> {
        let around = *self.surroundings.get(handle).ok_or_else(|| PlatformError::new("Unknown control."))?;
        self.read(handle, around).map_err(problem)
    }

    fn objects_at(&mut self, window: &WindowIdentity, x: i32, y: i32) -> Result<Vec<AtSpiObject>, PlatformError> {
        let (bus, path) = split(&window.window)?;
        let frame = self.extents(bus, path).map_err(problem)?;
        let server = self.x.as_ref().ok_or_else(|| PlatformError::new("No X11 display."))?;
        // The program and the X server must mean the same place on the screen,
        // and no other window may lie on top of it there.
        let active = server.active_window().ok_or_else(|| PlatformError::new("No active window."))?;
        if !server.geometry(active).is_some_and(|outer| same_scale(frame, outer)) {
            return Err(PlatformError::new("This window reports positions Canopy cannot use."));
        }
        if !server.is_on_top(active, x, y) {
            return Ok(Vec::new());
        }
        let mut chain = vec![window.window.clone()];
        while chain.len() < MAX_DEPTH {
            let (bus, path) = split(chain.last().expect("never empty"))?;
            let next: Reference =
                self.call(bus, path, COMPONENT, "GetAccessibleAtPoint", &(x, y, SCREEN)).map_err(problem)?;
            let handle = join(&next);
            if next.1.as_str() == NULL_PATH || chain.contains(&handle) {
                break;
            }
            chain.push(handle);
        }
        // Some toolkits jump straight to the deepest object. Follow its parents
        // so that the button around a label is found too.
        let mut found = Vec::new();
        let mut handle = chain.pop().expect("never empty");
        for _ in 0..MAX_DEPTH {
            let around = self.surroundings.get(&handle).copied().unwrap_or_default();
            found.push(self.read(&handle, around).map_err(problem)?);
            if handle == window.window {
                return Ok(found);
            }
            let (bus, path) = split(&handle)?;
            let parent: Reference = self.property(bus, path, ACCESSIBLE, "Parent").map_err(problem)?;
            handle = join(&parent);
        }
        Ok(Vec::new())
    }

    fn toolkit(&mut self, window: &WindowIdentity) -> String {
        let Ok((bus, _)) = split(&window.window) else { return String::new() };
        self.property(bus, "/org/a11y/atspi/accessible/root", "org.a11y.atspi.Application", "ToolkitName")
            .unwrap_or_default()
    }

    fn do_action(&mut self, handle: &str, index: i32) -> Delivery {
        self.write(handle, ACTION, "DoAction", &(index,))
    }

    fn grab_focus(&mut self, handle: &str) -> Delivery {
        self.write(handle, COMPONENT, "GrabFocus", &())
    }

    fn set_text(&mut self, handle: &str, text: &str) -> Delivery {
        self.write(handle, EDITABLE_TEXT, "SetTextContents", &(text,))
    }

    fn insert_text(&mut self, handle: &str, position: i32, text: &str, length: i32) -> Delivery {
        self.write(handle, EDITABLE_TEXT, "InsertText", &(position, text, length))
    }

    fn has_input_device(&self) -> bool {
        self.x.is_some()
    }

    fn takeover_monitor_healthy(&self) -> bool {
        self.monitor.as_ref().is_some_and(|monitor| monitor.healthy.load(Ordering::Acquire))
    }

    fn keyboard_owner(&mut self) -> Option<u32> {
        let server = self.x.as_ref()?;
        server.cardinal(server.active_window()?, server.pid_atom)
    }

    fn person_holds_keys(&mut self) -> bool {
        // Shift, Ctrl, Alt, Super, AltGr and the first five mouse buttons.
        // Caps Lock and Num Lock are not held keys.
        const HELD: u16 = 0x0001 | 0x0004 | 0x0008 | 0x0040 | 0x0080 | 0x1F00;
        self.x.as_ref().and_then(X11::pointer_mask).is_none_or(|mask| mask & HELD != 0)
    }

    fn keycode(&mut self, keysym: u32) -> Option<u8> {
        self.x.as_ref()?.keycode(keysym)
    }

    fn key(&mut self, keycode: u8, down: bool) -> Result<(), InputLost> {
        self.x.as_ref().ok_or(InputLost)?.fake(if down { 2 } else { 3 }, keycode, 0, 0)
    }

    fn move_pointer(&mut self, x: i32, y: i32) -> Result<(), InputLost> {
        let (x, y) = (i16::try_from(x).map_err(lost)?, i16::try_from(y).map_err(lost)?);
        self.x.as_ref().ok_or(InputLost)?.fake(6, 0, x, y)
    }

    fn primary_button(&mut self, down: bool) -> Result<(), InputLost> {
        let server = self.x.as_ref().ok_or(InputLost)?;
        // A left-handed mouse has another physical button in first place.
        let mapping = server.connection.get_pointer_mapping().map_err(lost)?.reply().map_err(lost)?.map;
        let button = mapping.iter().position(|&logical| logical == 1).ok_or(InputLost)? + 1;
        server.fake(if down { 4 } else { 5 }, button as u8, 0, 0)
    }
}

struct X11 {
    connection: RustConnection,
    root: u32,
    active_atom: u32,
    pid_atom: u32,
}

impl X11 {
    fn connect() -> Result<Self, Box<dyn std::error::Error>> {
        let (connection, screen) = x11rb::connect(None)?;
        let root = connection.setup().roots[screen].root;
        connection.xtest_get_version(2, 2)?.reply()?;
        let active_atom = connection.intern_atom(false, b"_NET_ACTIVE_WINDOW")?.reply()?.atom;
        let pid_atom = connection.intern_atom(false, b"_NET_WM_PID")?.reply()?.atom;
        Ok(Self { connection, root, active_atom, pid_atom })
    }

    fn property32(&self, window: u32, name: u32, kind: AtomEnum) -> Option<u32> {
        let reply = self.connection.get_property(false, window, name, kind, 0, 1).ok()?.reply().ok()?;
        let value = reply.value32()?.next();
        value.filter(|&value| value != 0)
    }

    fn cardinal(&self, window: u32, name: u32) -> Option<u32> {
        self.property32(window, name, AtomEnum::CARDINAL)
    }

    fn active_window(&self) -> Option<u32> {
        self.property32(self.root, self.active_atom, AtomEnum::WINDOW)
    }

    fn geometry(&self, window: u32) -> Option<Bounds> {
        let size = self.connection.get_geometry(window).ok()?.reply().ok()?;
        let at = self.connection.translate_coordinates(window, self.root, 0, 0).ok()?.reply().ok()?;
        Some(Bounds {
            x: at.dst_x.into(),
            y: at.dst_y.into(),
            width: size.width.into(),
            height: size.height.into(),
        })
    }

    /// The window manager usually puts the window inside a frame of its own.
    fn is_on_top(&self, window: u32, x: i32, y: i32) -> bool {
        let (Ok(x), Ok(y)) = (i16::try_from(x), i16::try_from(y)) else { return false };
        let find = || {
            let on_top = self.connection.translate_coordinates(self.root, self.root, x, y).ok()?.reply().ok()?.child;
            let mut outer = window;
            for _ in 0..16 {
                let parent = self.connection.query_tree(outer).ok()?.reply().ok()?.parent;
                if parent == self.root {
                    return Some(outer == on_top);
                }
                outer = parent;
            }
            None
        };
        find().unwrap_or(false)
    }

    fn pointer_mask(&self) -> Option<u16> {
        Some(self.connection.query_pointer(self.root).ok()?.reply().ok()?.mask.into())
    }

    fn keycode(&self, keysym: u32) -> Option<u8> {
        // Bits 13 and 14 hold the layout in use.
        let layout = usize::from(self.pointer_mask()? >> 13 & 3);
        let setup = self.connection.setup();
        let (first, last) = (setup.min_keycode, setup.max_keycode);
        let map = self.connection.get_keyboard_mapping(first, last - first + 1).ok()?.reply().ok()?;
        find_keycode(&map.keysyms, map.keysyms_per_keycode.into(), first, layout, keysym)
    }

    fn fake(&self, kind: u8, detail: u8, x: i16, y: i16) -> Result<(), InputLost> {
        self.connection
            .xtest_fake_input(kind, detail, x11rb::CURRENT_TIME, self.root, x, y, 0)
            .map_err(lost)?
            .check()
            .map_err(lost)
    }
}

/// Watches the physical mouse and keyboard on a connection of its own.
struct TakeoverMonitor {
    healthy: Arc<AtomicBool>,
    running: Arc<AtomicBool>,
}

impl TakeoverMonitor {
    fn start(authority: ExecutionAuthority) -> Option<Self> {
        let server = X11::connect().ok()?;
        let select = || -> Result<(), Box<dyn std::error::Error>> {
            server.connection.xinput_xi_query_version(2, 2)?.reply()?;
            let mask = xinput::EventMask {
                deviceid: xinput::Device::ALL_MASTER.into(),
                mask: vec![
                    xinput::XIEventMask::RAW_KEY_PRESS
                        | xinput::XIEventMask::RAW_BUTTON_PRESS
                        | xinput::XIEventMask::RAW_MOTION,
                ],
            };
            server.connection.xinput_xi_select_events(server.root, &[mask])?.check()?;
            Ok(())
        };
        select().ok()?;
        let healthy = Arc::new(AtomicBool::new(true));
        let running = Arc::new(AtomicBool::new(true));
        let (alive, go_on) = (healthy.clone(), running.clone());
        std::thread::Builder::new()
            .name("canopy-takeover".into())
            .spawn(move || {
                // Also when the thread panics.
                struct Lost(Arc<AtomicBool>, ExecutionAuthority);
                impl Drop for Lost {
                    fn drop(&mut self) {
                        self.0.store(false, Ordering::Release);
                        self.1.stop(StopCause::MonitorLost);
                    }
                }
                let _lost = Lost(alive, authority.clone());
                watch(&server, &authority, &go_on);
            })
            .ok()?;
        Some(Self { healthy, running })
    }
}

impl Drop for TakeoverMonitor {
    fn drop(&mut self) {
        self.running.store(false, Ordering::Release);
    }
}

fn watch(server: &X11, authority: &ExecutionAuthority, running: &AtomicBool) {
    let started = Instant::now();
    let mut person = PersonInput::default();
    // Device number to "this is XTEST", so Canopy does not stop itself.
    let mut synthetic: HashMap<u16, bool> = HashMap::new();
    while running.load(Ordering::Acquire) {
        let event = match server.connection.poll_for_event() {
            Ok(Some(event)) => event,
            Ok(None) => {
                std::thread::sleep(Duration::from_millis(4));
                continue;
            }
            Err(_) => return,
        };
        let source = match &event {
            Event::XinputRawKeyPress(event) => event.sourceid,
            Event::XinputRawButtonPress(event) | Event::XinputRawMotion(event) => event.sourceid,
            _ => continue,
        };
        // An unknown device counts as the person.
        let ours = *synthetic.entry(source).or_insert_with(|| {
            let info = server.connection.xinput_xi_query_device(source).ok().and_then(|cookie| cookie.reply().ok());
            info.is_some_and(|reply| {
                reply.infos.iter().any(|device| String::from_utf8_lossy(&device.name).contains("XTEST"))
            })
        });
        if ours {
            continue;
        }
        let now = started.elapsed();
        match event {
            Event::XinputRawKeyPress(key) => {
                const ESCAPE: u32 = 0xFF1B;
                let escape = server.keycode(ESCAPE).map(u32::from) == Some(key.detail);
                if person.key(escape, now) {
                    authority.stop(StopCause::Stop);
                }
                authority.person_used_input();
            }
            Event::XinputRawMotion(motion) => {
                let moved = motion.axisvalues.iter().map(|axis| i64::from(axis.integral).abs()).sum();
                if person.motion(moved, now) {
                    authority.person_used_input();
                }
            }
            _ => authority.person_used_input(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn process_start_survives_a_program_name_with_brackets() {
        let rest = (3..=30).map(|field| field.to_string()).collect::<Vec<_>>().join(" ");
        assert_eq!(process_start(&format!("12 (a) b) {rest}")), Some(22));
        assert_eq!(process_start("12"), None);
    }
}
