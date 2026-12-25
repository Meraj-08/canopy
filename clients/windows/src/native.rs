//! The real Windows desktop: UI Automation, `SendInput` and low-level input
//! hooks. Decisions live in `executor.rs`; this file only calls.

use crate::executor::{control_type, is_password, InputEvent, UiaObject, WindowsDesktop};
use canopy_client_core::executor::{
    Bounds, Delivery, ExecutionAuthority, PersonInput, PlatformError, PressMethod, StopCause, WindowIdentity,
};
use std::cell::RefCell;
use std::collections::HashMap;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::sync::{mpsc, Arc};
use std::time::{Duration, Instant};
use windows::core::{Interface, BSTR, PWSTR};
use windows::Win32::Foundation::{CloseHandle, FILETIME, HANDLE, HWND, LPARAM, LRESULT, POINT, WPARAM};
use windows::Win32::System::Com::{
    CoCreateInstance, CoInitializeEx, CoTaskMemFree, CLSCTX_INPROC_SERVER, COINIT_MULTITHREADED,
};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::System::Ole::SafeArrayDestroy;
use windows::Win32::System::SystemInformation::GetTickCount;
use windows::Win32::System::Threading::{
    GetProcessTimes, OpenProcess, QueryFullProcessImageNameW, PROCESS_NAME_WIN32, PROCESS_QUERY_LIMITED_INFORMATION,
};
use windows::Win32::UI::Accessibility::*;
use windows::Win32::UI::HiDpi::{SetThreadDpiAwarenessContext, DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2};
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::WindowsAndMessaging::*;

const SCAN_TIME: Duration = Duration::from_secs(4);
const MAX_ELEMENTS: usize = 6_000;
const MAX_TEXT: i32 = 200_000;
const MAX_DEPTH: usize = 64;
/// `STATE_SYSTEM_DEFAULT` and `ES_MULTILINE`.
const STATE_DEFAULT: i32 = 0x100;
const STYLE_MULTILINE: i32 = 0x0004;

fn problem(error: impl std::fmt::Display) -> PlatformError {
    PlatformError(format!("The window could not be read: {error}"))
}

fn plain(text: BSTR) -> String {
    String::from_utf16_lossy(&text)
}

#[derive(Clone, Copy, Default)]
struct Surroundings {
    web: bool,
    dialog: bool,
}

/// Belongs to the thread that made it.
pub struct NativeWindows {
    automation: IUIAutomation,
    /// Everything read for one element in one call.
    request: IUIAutomationCacheRequest,
    monitor: Option<TakeoverMonitor>,
    /// Elements from the latest reading of the window, by runtime id.
    known: HashMap<String, (IUIAutomationElement, Surroundings)>,
}

impl NativeWindows {
    pub fn new(authority: ExecutionAuthority) -> Result<Self, PlatformError> {
        // SAFETY: plain COM setup. A thread already in another apartment is fine.
        unsafe {
            let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
            // Positions from every source are then real pixels.
            SetThreadDpiAwarenessContext(DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2);
            let automation: IUIAutomation =
                CoCreateInstance(&CUIAutomation8, None, CLSCTX_INPROC_SERVER).map_err(problem)?;
            let limits: IUIAutomation2 = automation.cast().map_err(problem)?;
            limits.SetConnectionTimeout(1_000).map_err(problem)?;
            limits.SetTransactionTimeout(2_000).map_err(problem)?;
            // Selecting or expanding must not move the keyboard by itself.
            limits.SetAutoSetFocus(false).map_err(problem)?;
            let request = automation.CreateCacheRequest().map_err(problem)?;
            // The value is left out on purpose: it could be a password.
            for property in [
                UIA_RuntimeIdPropertyId,
                UIA_ControlTypePropertyId,
                UIA_NamePropertyId,
                UIA_BoundingRectanglePropertyId,
                UIA_IsEnabledPropertyId,
                UIA_IsOffscreenPropertyId,
                UIA_HasKeyboardFocusPropertyId,
                UIA_IsKeyboardFocusablePropertyId,
                UIA_IsPasswordPropertyId,
                UIA_IsDialogPropertyId,
                UIA_ClassNamePropertyId,
                UIA_FrameworkIdPropertyId,
                UIA_NativeWindowHandlePropertyId,
                UIA_IsInvokePatternAvailablePropertyId,
                UIA_IsTogglePatternAvailablePropertyId,
                UIA_ToggleToggleStatePropertyId,
                UIA_IsSelectionItemPatternAvailablePropertyId,
                UIA_SelectionItemIsSelectedPropertyId,
                UIA_IsExpandCollapsePatternAvailablePropertyId,
                UIA_ExpandCollapseExpandCollapseStatePropertyId,
                UIA_IsValuePatternAvailablePropertyId,
                UIA_ValueIsReadOnlyPropertyId,
                UIA_LegacyIAccessibleStatePropertyId,
            ] {
                request.AddProperty(property).map_err(problem)?;
            }
            let monitor = TakeoverMonitor::start(authority);
            Ok(Self { automation, request, monitor, known: HashMap::new() })
        }
    }

    fn runtime_id(&self, element: &IUIAutomationElement) -> windows::core::Result<String> {
        // SAFETY: both allocations are ours and are freed once, after copying.
        unsafe {
            let array = element.GetRuntimeId()?;
            let mut numbers = std::ptr::null_mut();
            let count = self.automation.IntSafeArrayToNativeArray(array, &mut numbers);
            let _ = SafeArrayDestroy(array);
            let count = count?;
            if numbers.is_null() || count <= 0 {
                return Err(windows::core::Error::empty());
            }
            let id = std::slice::from_raw_parts(numbers, count as usize)
                .iter()
                .map(|number| format!("{number:x}"))
                .collect::<Vec<_>>()
                .join(".");
            CoTaskMemFree(Some(numbers as *const _));
            Ok(id)
        }
    }

    /// `element` must come from a call that used `self.request`.
    fn read(&self, element: &IUIAutomationElement, around: Surroundings) -> windows::core::Result<UiaObject> {
        // SAFETY: COM calls on live interfaces.
        unsafe {
            let number = |property| element.GetCachedPropertyValue(property).and_then(|value| i32::try_from(&value));
            let flag = |property| element.GetCachedPropertyValue(property).and_then(|value| bool::try_from(&value));
            let state = |available, property| -> windows::core::Result<Option<i32>> {
                if flag(available)? { number(property).map(Some) } else { Ok(None) }
            };
            let area = element.CachedBoundingRectangle()?;
            let kind = element.CachedControlType()?.0;
            let class = plain(element.CachedClassName()?);
            let mut object = UiaObject {
                handle: self.runtime_id(element)?,
                control_type: kind,
                name: plain(element.CachedName()?),
                bounds: Bounds {
                    x: area.left,
                    y: area.top,
                    width: area.right.saturating_sub(area.left),
                    height: area.bottom.saturating_sub(area.top),
                },
                enabled: element.CachedIsEnabled()?.as_bool(),
                offscreen: element.CachedIsOffscreen()?.as_bool(),
                focused: element.CachedHasKeyboardFocus()?.as_bool(),
                focusable: element.CachedIsKeyboardFocusable()?.as_bool(),
                password: element.CachedIsPassword()?.as_bool(),
                multi_line: false,
                in_web_page: around.web,
                in_dialog: around.dialog,
                is_default: number(UIA_LegacyIAccessibleStatePropertyId).unwrap_or(0) & STATE_DEFAULT != 0,
                value: None,
                value_writable: flag(UIA_IsValuePatternAvailablePropertyId)? && !flag(UIA_ValueIsReadOnlyPropertyId)?,
                selection: None,
                invoke: flag(UIA_IsInvokePatternAvailablePropertyId)?,
                toggle: state(UIA_IsTogglePatternAvailablePropertyId, UIA_ToggleToggleStatePropertyId)?,
                selected: if flag(UIA_IsSelectionItemPatternAvailablePropertyId)? {
                    Some(flag(UIA_SelectionItemIsSelectedPropertyId)?)
                } else {
                    None
                },
                expand: state(
                    UIA_IsExpandCollapsePatternAvailablePropertyId,
                    UIA_ExpandCollapseExpandCollapseStatePropertyId,
                )?,
            };
            if kind == control_type::EDIT {
                let window = element.CachedNativeWindowHandle()?;
                object.multi_line = !window.is_invalid()
                    && class.to_lowercase().contains("edit")
                    && GetWindowLongW(window, GWL_STYLE) & STYLE_MULTILINE != 0;
            }
            let editor = matches!(kind, control_type::EDIT | control_type::COMBO_BOX | control_type::DOCUMENT);
            if editor && object.value_writable && !is_password(&object) {
                self.read_text(element, &mut object)?;
            }
            Ok(object)
        }
    }

    fn read_text(&self, element: &IUIAutomationElement, object: &mut UiaObject) -> windows::core::Result<()> {
        // SAFETY: COM calls on live interfaces.
        unsafe {
            let field: IUIAutomationValuePattern = element.GetCurrentPatternAs(UIA_ValuePatternId)?;
            let value = plain(field.CurrentValue()?);
            if value.len() > MAX_TEXT as usize {
                return Ok(());
            }
            object.value = Some(value);
            // Without this pattern the insertion point is unknown and nothing
            // can be typed, but the whole value can still be set.
            let Ok(text) = element.GetCurrentPatternAs::<IUIAutomationTextPattern>(UIA_TextPatternId) else {
                return Ok(());
            };
            let selections = text.GetSelection()?;
            if selections.Length()? != 1 {
                return Ok(());
            }
            let selected = selections.GetElement(0)?;
            let before = text.DocumentRange()?.Clone()?;
            before.MoveEndpointByRange(TextPatternRangeEndpoint_End, &selected, TextPatternRangeEndpoint_Start)?;
            object.selection = Some((plain(before.GetText(MAX_TEXT)?), plain(selected.GetText(MAX_TEXT)?)));
            Ok(())
        }
    }

    fn inside(&self, element: &IUIAutomationElement, object: &UiaObject, around: Surroundings) -> Surroundings {
        // SAFETY: cached reads on a live interface.
        let (framework, class, dialog) = unsafe {
            (
                element.CachedFrameworkId().map(plain).unwrap_or_default(),
                element.CachedClassName().map(plain).unwrap_or_default(),
                element.GetCachedPropertyValue(UIA_IsDialogPropertyId).and_then(|value| bool::try_from(&value)),
            )
        };
        // A browser draws its own buttons with the same framework. The page
        // itself begins at a document.
        let browser = matches!(framework.as_str(), "Chrome" | "Gecko" | "InternetExplorer" | "MicrosoftEdge");
        Surroundings {
            web: around.web || (browser && object.control_type == control_type::DOCUMENT),
            dialog: around.dialog || class == "#32770" || dialog.unwrap_or(false),
        }
    }

    fn act(&self, handle: &str, action: impl FnOnce(&IUIAutomationElement) -> Step) -> Delivery {
        let Some((element, _)) = self.known.get(handle) else {
            return Delivery::NotSent("Unknown control.".into());
        };
        match action(element) {
            Step::Unavailable => Delivery::NotSent("The control no longer offers this action.".into()),
            Step::Called(Ok(())) => Delivery::Delivered,
            // The app may have acted before the answer was lost.
            Step::Called(Err(_)) => Delivery::Unknown,
        }
    }
}

enum Step {
    Unavailable,
    Called(windows::core::Result<()>),
}

fn step<P: Interface>(
    element: &IUIAutomationElement,
    pattern: UIA_PATTERN_ID,
    call: impl FnOnce(P) -> windows::core::Result<()>,
) -> Step {
    // SAFETY: a COM call on a live interface.
    match unsafe { element.GetCurrentPatternAs::<P>(pattern) } {
        Ok(pattern) => Step::Called(call(pattern)),
        Err(_) => Step::Unavailable,
    }
}

fn window_handle(window: &str) -> Option<HWND> {
    let number = usize::from_str_radix(window.strip_prefix("hwnd:")?, 16).ok()?;
    Some(HWND(number as *mut _))
}

fn identity(window: HWND) -> Result<WindowIdentity, PlatformError> {
    // SAFETY: all buffers live through the calls, and the process handle is
    // closed once.
    unsafe {
        let mut pid = 0;
        if GetWindowThreadProcessId(window, Some(&mut pid)) == 0 || pid == 0 {
            return Err(PlatformError::new("The window is gone."));
        }
        let process = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid).map_err(problem)?;
        let facts = process_facts(process);
        let _ = CloseHandle(process);
        let (process_start, app_id) = facts?;
        let mut title = vec![0u16; 1024];
        let length = GetWindowTextW(window, &mut title).max(0) as usize;
        Ok(WindowIdentity {
            pid,
            process_start,
            window: format!("hwnd:{:x}", window.0 as usize),
            app_id,
            title: String::from_utf16_lossy(&title[..length]),
        })
    }
}

/// SAFETY: `process` must be open with the right to query it.
unsafe fn process_facts(process: HANDLE) -> Result<(u64, String), PlatformError> {
    let mut times = [FILETIME::default(); 4];
    let [created, exited, kernel, user] = &mut times;
    let mut path = vec![0u16; 32_768];
    let mut length = path.len() as u32;
    unsafe {
        GetProcessTimes(process, created, exited, kernel, user).map_err(problem)?;
        QueryFullProcessImageNameW(process, PROCESS_NAME_WIN32, PWSTR(path.as_mut_ptr()), &mut length)
            .map_err(problem)?;
    }
    let path = String::from_utf16_lossy(&path[..length as usize]);
    let name = path.rsplit('\\').next().unwrap_or_default().to_string();
    Ok((u64::from(times[0].dwHighDateTime) << 32 | u64::from(times[0].dwLowDateTime), name))
}

impl WindowsDesktop for NativeWindows {
    fn foreground_window(&mut self) -> Result<WindowIdentity, PlatformError> {
        // SAFETY: no arguments.
        let window = unsafe { GetForegroundWindow() };
        if window.is_invalid() {
            return Err(PlatformError::new("No window is in front."));
        }
        identity(window)
    }

    fn window(&mut self, window: &str) -> Result<WindowIdentity, PlatformError> {
        identity(window_handle(window).ok_or_else(|| PlatformError::new("Unknown window."))?)
    }

    fn elements(&mut self, window: &WindowIdentity) -> Result<(Vec<UiaObject>, bool), PlatformError> {
        let handle = window_handle(&window.window).ok_or_else(|| PlatformError::new("Unknown window."))?;
        let started = Instant::now();
        let mut objects = Vec::new();
        let mut known = HashMap::new();
        let mut complete = true;
        // SAFETY: COM calls on live interfaces.
        unsafe {
            let everything = self.request.Clone().map_err(problem)?;
            everything.SetTreeScope(TreeScope_Subtree).map_err(problem)?;
            let root = self.automation.ElementFromHandleBuildCache(handle, &everything).map_err(problem)?;
            let mut waiting = vec![(root, Surroundings::default(), 0)];
            while let Some((element, around, depth)) = waiting.pop() {
                if objects.len() >= MAX_ELEMENTS || started.elapsed() > SCAN_TIME || depth > MAX_DEPTH {
                    complete = false;
                    break;
                }
                let Ok(object) = self.read(&element, around) else {
                    complete = false;
                    continue;
                };
                let inside = self.inside(&element, &object, around);
                // No children is a null list, which the crate reports as an
                // error without a failure code.
                match element.GetCachedChildren() {
                    Ok(children) => {
                        let count = children.Length().unwrap_or(-1);
                        complete &= count >= 0;
                        for index in (0..count).rev() {
                            match children.GetElement(index) {
                                Ok(child) => waiting.push((child, inside, depth + 1)),
                                Err(_) => complete = false,
                            }
                        }
                    }
                    Err(error) if error.code().is_ok() => {}
                    Err(_) => complete = false,
                }
                known.insert(object.handle.clone(), (element, around));
                objects.push(object);
            }
        }
        self.known = known;
        Ok((objects, complete))
    }

    fn element(&mut self, handle: &str) -> Result<UiaObject, PlatformError> {
        let (element, around) = self.known.get(handle).ok_or_else(|| PlatformError::new("Unknown control."))?;
        // SAFETY: a COM call on live interfaces.
        let now = unsafe { element.BuildUpdatedCache(&self.request) }.map_err(problem)?;
        let object = self.read(&now, *around).map_err(problem)?;
        if object.handle != handle {
            return Err(PlatformError::new("The control was replaced."));
        }
        Ok(object)
    }

    fn elements_at(&mut self, window: &WindowIdentity, x: i32, y: i32) -> Result<Vec<UiaObject>, PlatformError> {
        let target = window_handle(&window.window).ok_or_else(|| PlatformError::new("Unknown window."))?;
        // SAFETY: COM calls on live interfaces.
        unsafe {
            let point = POINT { x, y };
            // UI Automation can look through a window that Windows would click.
            if GetAncestor(WindowFromPoint(point), GA_ROOT) != target {
                return Ok(Vec::new());
            }
            let walker = self.automation.RawViewWalker().map_err(problem)?;
            let mut element = self.automation.ElementFromPointBuildCache(point, &self.request).map_err(problem)?;
            let mut found = Vec::new();
            for _ in 0..MAX_DEPTH {
                found.push(self.read(&element, Surroundings::default()).map_err(problem)?);
                if element.CachedNativeWindowHandle().is_ok_and(|handle| handle == target) {
                    return Ok(found);
                }
                element = walker.GetParentElementBuildCache(&element, &self.request).map_err(problem)?;
            }
        }
        Ok(Vec::new())
    }

    fn press(&mut self, handle: &str, method: PressMethod) -> Delivery {
        // SAFETY: COM calls on live interfaces.
        self.act(handle, |element| unsafe {
            match method {
                PressMethod::Invoke => {
                    step(element, UIA_InvokePatternId, |pattern: IUIAutomationInvokePattern| pattern.Invoke())
                }
                PressMethod::Toggle => {
                    step(element, UIA_TogglePatternId, |pattern: IUIAutomationTogglePattern| pattern.Toggle())
                }
                PressMethod::Select => step(
                    element,
                    UIA_SelectionItemPatternId,
                    |pattern: IUIAutomationSelectionItemPattern| pattern.Select(),
                ),
                PressMethod::Expand => step(
                    element,
                    UIA_ExpandCollapsePatternId,
                    |pattern: IUIAutomationExpandCollapsePattern| pattern.Expand(),
                ),
                PressMethod::Collapse => step(
                    element,
                    UIA_ExpandCollapsePatternId,
                    |pattern: IUIAutomationExpandCollapsePattern| pattern.Collapse(),
                ),
            }
        })
    }

    fn set_focus(&mut self, handle: &str) -> Delivery {
        // SAFETY: a COM call on a live interface.
        self.act(handle, |element| Step::Called(unsafe { element.SetFocus() }))
    }

    fn set_value(&mut self, handle: &str, text: &str) -> Delivery {
        let text = BSTR::from(text);
        // SAFETY: a COM call on a live interface.
        self.act(handle, |element| {
            step(element, UIA_ValuePatternId, |pattern: IUIAutomationValuePattern| unsafe { pattern.SetValue(&text) })
        })
    }

    fn virtual_screen(&self) -> Bounds {
        // SAFETY: no pointers.
        unsafe {
            Bounds {
                x: GetSystemMetrics(SM_XVIRTUALSCREEN),
                y: GetSystemMetrics(SM_YVIRTUALSCREEN),
                width: GetSystemMetrics(SM_CXVIRTUALSCREEN),
                height: GetSystemMetrics(SM_CYVIRTUALSCREEN),
            }
        }
    }

    fn buttons_swapped(&self) -> bool {
        // SAFETY: no pointers.
        unsafe { GetSystemMetrics(SM_SWAPBUTTON) != 0 }
    }

    fn person_holds_keys(&mut self) -> bool {
        [
            VK_LBUTTON, VK_RBUTTON, VK_MBUTTON, VK_XBUTTON1, VK_XBUTTON2, VK_SHIFT, VK_CONTROL, VK_MENU, VK_LWIN,
            VK_RWIN,
        ]
        .iter()
        // SAFETY: no pointers. The highest bit means "down now".
        .any(|key| unsafe { GetAsyncKeyState(i32::from(key.0)) } < 0)
    }

    fn takeover_monitor_healthy(&self) -> bool {
        self.monitor.as_ref().is_some_and(TakeoverMonitor::is_healthy)
    }

    fn send_input(&mut self, events: &[InputEvent]) -> usize {
        let inputs: Vec<INPUT> = events.iter().map(native_input).collect();
        // SAFETY: `inputs` is a live slice of the stated element size.
        unsafe { SendInput(&inputs, std::mem::size_of::<INPUT>() as i32) as usize }
    }
}

fn native_input(event: &InputEvent) -> INPUT {
    let keyboard = |vk: u16, scan: u16, flags: KEYBD_EVENT_FLAGS| INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 {
            ki: KEYBDINPUT { wVk: VIRTUAL_KEY(vk), wScan: scan, dwFlags: flags, time: 0, dwExtraInfo: 0 },
        },
    };
    let mouse = |dx: i32, dy: i32, flags: MOUSE_EVENT_FLAGS| INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 { mi: MOUSEINPUT { dx, dy, mouseData: 0, dwFlags: flags, time: 0, dwExtraInfo: 0 } },
    };
    let release = |up: bool| if up { KEYEVENTF_KEYUP } else { KEYBD_EVENT_FLAGS(0) };
    match *event {
        InputEvent::Key { vk, extended, up } => {
            let extended = if extended { KEYEVENTF_EXTENDEDKEY } else { KEYBD_EVENT_FLAGS(0) };
            keyboard(vk, 0, extended | release(up))
        }
        InputEvent::Unicode { unit, up } => keyboard(0, unit, KEYEVENTF_UNICODE | release(up)),
        InputEvent::Move { x, y } => {
            mouse(x, y, MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK)
        }
        InputEvent::Button { secondary, up } => mouse(
            0,
            0,
            match (secondary, up) {
                (false, false) => MOUSEEVENTF_LEFTDOWN,
                (false, true) => MOUSEEVENTF_LEFTUP,
                (true, false) => MOUSEEVENTF_RIGHTDOWN,
                (true, true) => MOUSEEVENTF_RIGHTUP,
            },
        ),
    }
}

/// Watches the physical mouse and keyboard on a thread of its own.
struct TakeoverMonitor {
    running: Arc<AtomicBool>,
    alive: Arc<AtomicBool>,
    /// Tick of the newest event the hooks saw.
    seen: Arc<AtomicU32>,
}

struct Hook {
    person: PersonInput,
    pointer: Option<POINT>,
    authority: ExecutionAuthority,
    seen: Arc<AtomicU32>,
}

thread_local! {
    static HOOK: RefCell<Option<Hook>> = const { RefCell::new(None) };
}

impl TakeoverMonitor {
    fn start(authority: ExecutionAuthority) -> Option<Self> {
        let running = Arc::new(AtomicBool::new(true));
        let alive = Arc::new(AtomicBool::new(true));
        // SAFETY: no arguments.
        let seen = Arc::new(AtomicU32::new(unsafe { GetTickCount() }));
        let (ready, installed) = mpsc::channel();
        let (go_on, still, tick) = (running.clone(), alive.clone(), seen.clone());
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
                let _lost = Lost(still, authority.clone());
                HOOK.set(Some(Hook { person: PersonInput::default(), pointer: None, authority, seen: tick }));
                watch(&go_on, &ready);
            })
            .ok()?;
        installed.recv_timeout(Duration::from_secs(2)).ok().filter(|installed| *installed)?;
        Some(Self { running, alive, seen })
    }

    fn is_healthy(&self) -> bool {
        let mut last = LASTINPUTINFO { cbSize: std::mem::size_of::<LASTINPUTINFO>() as u32, dwTime: 0 };
        // SAFETY: the size field is set. Windows can drop a slow hook without
        // telling anyone. Input that the hooks never saw gives that away.
        let known = unsafe { GetLastInputInfo(&mut last) }.as_bool();
        let missed = last.dwTime.wrapping_sub(self.seen.load(Ordering::Acquire)) as i32;
        self.alive.load(Ordering::Acquire) && known && missed <= 1_000
    }
}

impl Drop for TakeoverMonitor {
    fn drop(&mut self) {
        self.running.store(false, Ordering::Release);
    }
}

fn watch(running: &AtomicBool, ready: &mpsc::Sender<bool>) {
    // SAFETY: the hooks are removed on the thread that installed them, and the
    // message loop that Windows needs to call them runs on the same thread.
    unsafe {
        let module = GetModuleHandleW(None).ok().map(Into::into);
        let keyboard = SetWindowsHookExW(WH_KEYBOARD_LL, Some(on_keyboard), module, 0);
        let mouse = SetWindowsHookExW(WH_MOUSE_LL, Some(on_mouse), module, 0);
        let installed = keyboard.is_ok() && mouse.is_ok();
        let _ = ready.send(installed);
        let mut message = MSG::default();
        while installed && running.load(Ordering::Acquire) {
            MsgWaitForMultipleObjects(None, false, 200, QS_ALLINPUT);
            while PeekMessageW(&mut message, None, 0, 0, PM_REMOVE).as_bool() {
                let _ = TranslateMessage(&message);
                DispatchMessageW(&message);
            }
        }
        for hook in [keyboard, mouse].into_iter().flatten() {
            let _ = UnhookWindowsHookEx(hook);
        }
    }
}

/// Everything here is quick: Windows drops a hook that takes too long.
fn with_hook(time: u32, handle: impl FnOnce(&mut Hook)) {
    HOOK.with_borrow_mut(|hook| {
        if let Some(hook) = hook {
            hook.seen.store(time, Ordering::Release);
            handle(hook);
        }
    });
}

unsafe extern "system" fn on_keyboard(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if code == HC_ACTION as i32 {
        // SAFETY: Windows passes this structure for WH_KEYBOARD_LL.
        let event = unsafe { &*(lparam.0 as *const KBDLLHOOKSTRUCT) };
        let injected = event.flags.0 & LLKHF_INJECTED.0 != 0;
        let down = matches!(wparam.0 as u32, WM_KEYDOWN | WM_SYSKEYDOWN);
        with_hook(event.time, |hook| {
            if down && !injected {
                let escape = event.vkCode == u32::from(VK_ESCAPE.0);
                if hook.person.key(escape, Duration::from_millis(event.time.into())) {
                    hook.authority.stop(StopCause::Stop);
                }
                hook.authority.person_used_input();
            }
        });
    }
    // SAFETY: the arguments are passed on unchanged.
    unsafe { CallNextHookEx(None, code, wparam, lparam) }
}

unsafe extern "system" fn on_mouse(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if code == HC_ACTION as i32 {
        // SAFETY: Windows passes this structure for WH_MOUSE_LL.
        let event = unsafe { &*(lparam.0 as *const MSLLHOOKSTRUCT) };
        let injected = event.flags & LLMHF_INJECTED != 0;
        with_hook(event.time, |hook| {
            let from = hook.pointer.replace(event.pt).unwrap_or(event.pt);
            if injected {
                return;
            }
            let moved = i64::from(event.pt.x.abs_diff(from.x)) + i64::from(event.pt.y.abs_diff(from.y));
            let is_move = wparam.0 as u32 == WM_MOUSEMOVE;
            if !is_move || hook.person.motion(moved, Duration::from_millis(event.time.into())) {
                hook.authority.person_used_input();
            }
        });
    }
    // SAFETY: the arguments are passed on unchanged.
    unsafe { CallNextHookEx(None, code, wparam, lparam) }
}
