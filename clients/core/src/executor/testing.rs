//! A scripted desktop and clock. No display, accessibility service or input
//! device is involved, so the same tests run on every operating system.

use super::authority::{ExecutionAuthority, StopCause, WriteCommit};
use super::engine::Clock;
use super::platform::*;
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::time::Duration;

/// How the fake app reacts to one input.
pub type Reaction = Box<dyn FnMut(&mut FakeWorld, &NativeOp) -> Delivery>;

#[derive(Debug, Clone)]
pub struct FakeWorld {
    pub window: WindowIdentity,
    pub scan: WindowScan,
    pub covered: bool,
    pub monitor_healthy: bool,
    pub unsupported: Vec<InputClass>,
}

impl FakeWorld {
    pub fn control(&mut self, label: &str) -> &mut ControlState {
        self.scan.controls.iter_mut().find(|control| control.label == label).expect("fake control")
    }

    /// What a well-behaved app would do.
    pub fn apply(&mut self, op: &NativeOp) {
        let handle = match op {
            NativeOp::Press { control, .. }
            | NativeOp::Focus { control }
            | NativeOp::SetValue { control, .. }
            | NativeOp::Insert { control, .. } => control.clone(),
            NativeOp::Click { .. } | NativeOp::Chord(_) => return,
        };
        if matches!(op, NativeOp::Focus { .. }) {
            self.scan.controls.iter_mut().for_each(|control| control.focused = false);
        }
        let Some(control) = self.scan.controls.iter_mut().find(|control| control.handle == handle) else { return };
        match op {
            NativeOp::Press { method, .. } => match method {
                PressMethod::Toggle => control.toggled = control.toggled.map(|on| !on),
                PressMethod::Select => control.selected = Some(true),
                PressMethod::Expand => control.expanded = Some(true),
                PressMethod::Collapse => control.expanded = Some(false),
                PressMethod::Invoke => {}
            },
            NativeOp::Focus { .. } => control.focused = true,
            NativeOp::SetValue { text, .. } => control.value = Some(text.clone()),
            NativeOp::Insert { text, selection: (start, end), .. } => {
                let old = control.value.clone().unwrap_or_default();
                let head: String = old.chars().take(*start).collect();
                let tail: String = old.chars().skip(*end).collect();
                let caret = start + text.chars().count();
                control.value = Some(format!("{head}{text}{tail}"));
                control.selection = Some((caret, caret));
            }
            _ => {}
        }
    }
}

pub struct FakeDesktop {
    pub world: Rc<RefCell<FakeWorld>>,
    pub sent: Vec<NativeOp>,
    pub released: usize,
    pub reaction: Reaction,
}

impl FakeDesktop {
    pub fn new(controls: Vec<ControlState>) -> Self {
        Self {
            world: Rc::new(RefCell::new(FakeWorld {
                window: WindowIdentity {
                    pid: 4_000_000_001,
                    process_start: 10,
                    window: "window-1".into(),
                    app_id: "gedit".into(),
                    title: "notes.txt".into(),
                },
                scan: WindowScan { controls, complete: true },
                covered: false,
                monitor_healthy: true,
                unsupported: Vec::new(),
            })),
            sent: Vec::new(),
            released: 0,
            reaction: Box::new(|world, op| {
                world.apply(op);
                Delivery::Delivered
            }),
        }
    }
}

impl PlatformExecutor for FakeDesktop {
    fn platform_name(&self) -> &'static str {
        "fake-test"
    }

    fn supports(&self, class: InputClass) -> Result<(), String> {
        if self.world.borrow().unsupported.contains(&class) {
            Err("This input is not available here.".into())
        } else {
            Ok(())
        }
    }

    fn takeover_monitor_healthy(&self) -> bool {
        self.world.borrow().monitor_healthy
    }

    fn foreground_window(&mut self) -> Result<WindowIdentity, PlatformError> {
        Ok(self.world.borrow().window.clone())
    }

    fn window(&mut self, known: &WindowIdentity) -> Result<WindowIdentity, PlatformError> {
        let window = self.world.borrow().window.clone();
        if window.window == known.window {
            Ok(window)
        } else {
            Err(PlatformError::new("The window closed."))
        }
    }

    fn scan(&mut self, _window: &WindowIdentity) -> Result<WindowScan, PlatformError> {
        Ok(self.world.borrow().scan.clone())
    }

    fn read_control(&mut self, _window: &WindowIdentity, control: &ControlHandle) -> Result<ControlState, PlatformError> {
        self.world
            .borrow()
            .scan
            .controls
            .iter()
            .find(|state| state.handle == *control)
            .cloned()
            .ok_or_else(|| PlatformError::new("The control is gone."))
    }

    fn hit_test(&mut self, _window: &WindowIdentity, x: i32, y: i32) -> Result<Option<ControlHandle>, PlatformError> {
        let world = self.world.borrow();
        if world.covered {
            return Ok(None);
        }
        Ok(world
            .scan
            .controls
            .iter()
            .find(|control| control.bounds.center() == Some((x, y)))
            .map(|control| control.handle.clone()))
    }

    fn perform(&mut self, _window: &WindowIdentity, op: &NativeOp, commit: WriteCommit) -> Delivery {
        assert!(commit.still_active(), "a write began after Stop");
        self.sent.push(op.clone());
        (self.reaction)(&mut self.world.borrow_mut(), op)
    }

    fn release_inputs(&mut self) -> usize {
        self.released += 1;
        0
    }
}

/// Time moves only when the engine sleeps or a test says so.
#[derive(Clone)]
pub struct FakeClock {
    pub now: Rc<Cell<f64>>,
    stop_on_sleep: Rc<RefCell<Option<ExecutionAuthority>>>,
    input_until: Rc<RefCell<Option<(ExecutionAuthority, f64)>>>,
}

impl FakeClock {
    pub fn at(now: f64) -> Self {
        Self { now: Rc::new(Cell::new(now)), stop_on_sleep: Rc::default(), input_until: Rc::default() }
    }

    /// Stop while the engine waits for an effect.
    pub fn stop_during_readback(&self, authority: ExecutionAuthority) {
        *self.stop_on_sleep.borrow_mut() = Some(authority);
    }

    /// The person keeps moving the mouse until this time.
    pub fn person_moves_until(&self, authority: ExecutionAuthority, end: f64) {
        *self.input_until.borrow_mut() = Some((authority, end));
    }
}

impl Clock for FakeClock {
    fn wall(&self) -> f64 {
        self.now.get()
    }

    fn elapsed(&self) -> Duration {
        Duration::from_secs_f64(self.now.get())
    }

    fn sleep(&self, duration: Duration) {
        self.now.set(self.now.get() + duration.as_secs_f64());
        if let Some((authority, end)) = &*self.input_until.borrow() {
            if self.now.get() < *end {
                authority.person_used_input();
            }
        }
        if let Some(authority) = self.stop_on_sleep.borrow_mut().take() {
            authority.stop(StopCause::Stop);
        }
    }
}
