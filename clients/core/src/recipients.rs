//! Direct hosted screen recipients. Never infer the route from a loopback brain URL.

use std::env;
use std::fs::{self, Metadata, OpenOptions};
use std::io::{ErrorKind, Read, Write};
use std::path::{Path, PathBuf};

#[cfg(unix)]
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt};
#[cfg(windows)]
use std::os::windows::fs::{MetadataExt, OpenOptionsExt};

// Stable Rust does not yet expose Windows MetadataExt::number_of_links.
#[cfg(windows)]
fn single_link_file(file: &fs::File) -> bool {
    use std::os::windows::io::{AsRawHandle, RawHandle};

    // BY_HANDLE_FILE_INFORMATION. Each FILETIME is two DWORDs.
    #[repr(C)]
    #[derive(Default)]
    struct FileInformation {
        attributes: u32,
        times: [[u32; 2]; 3],
        volume_serial: u32,
        size: [u32; 2],
        links: u32,
        file_index: [u32; 2],
    }

    #[link(name = "kernel32")]
    extern "system" {
        fn GetFileInformationByHandle(handle: RawHandle, info: *mut FileInformation) -> i32;
    }

    let mut info = FileInformation::default();
    // SAFETY: the borrowed file remains open and info is a writable Win32 output buffer.
    let ok = unsafe { GetFileInformationByHandle(file.as_raw_handle(), &mut info) };
    ok != 0 && info.links == 1 && info.attributes & 0x400 == 0
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum Recipient {
    OpenAi,
    Anthropic,
    Gemini,
}

impl Recipient {
    const ALL: [Self; 3] = [Self::OpenAi, Self::Anthropic, Self::Gemini];

    pub fn parse(id: &str) -> Result<Self, String> {
        Self::ALL.into_iter().find(|r| r.id() == id)
            .ok_or_else(|| "Unknown frame recipient. Use --frame-recipients list.".into())
    }

    pub fn id(self) -> &'static str {
        match self {
            Self::OpenAi => "openai",
            Self::Anthropic => "anthropic",
            Self::Gemini => "gemini",
        }
    }

    pub fn name(self) -> &'static str {
        match self {
            Self::OpenAi => "OpenAI",
            Self::Anthropic => "Anthropic",
            Self::Gemini => "Google Gemini",
        }
    }
}

/// In-memory description from a trusted route source. The digest covers the
/// full configuration, including endpoints, models, ordering and fallbacks.
#[derive(Clone, Eq, PartialEq)]
pub struct FrameRoute {
    digest: String,
    recipients: Vec<Recipient>,
}

impl FrameRoute {
    /// Only for positively verified local inference with no hosted fallback.
    pub fn verified_local(digest: &str) -> Result<Self, String> {
        if digest.len() != 64 || !digest.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase()) {
            return Err("Missing or invalid frame route digest".into());
        }
        Ok(Self { digest: digest.to_owned(), recipients: Vec::new() })
    }

    /// Include every direct hosted recipient, including possible fallbacks.
    pub fn hosted(digest: &str, ids: &[&str]) -> Result<Self, String> {
        if ids.is_empty() || ids.len() > Recipient::ALL.len() {
            return Err("Incomplete frame recipient list".into());
        }
        let mut route = Self::verified_local(digest)?;
        for id in ids {
            let recipient = Recipient::parse(id)?;
            if route.recipients.contains(&recipient) {
                return Err("Duplicate frame recipient".into());
            }
            route.recipients.push(recipient);
        }
        Ok(route)
    }

    pub fn recipients(&self) -> &[Recipient] {
        &self.recipients
    }
}

const UNSAFE: &str = "Cannot safely access frame acknowledgments";
const STORE_DIR: &str = ".canopy-frame-recipients";

/// One small, versioned marker per fixed ID. No arbitrary paths, URLs,
/// credentials, model names, session data or route digests are serialized.
#[derive(Clone)]
pub struct RecipientStore {
    profile: PathBuf,
}

fn metadata(path: &Path) -> Result<Option<Metadata>, String> {
    match fs::symlink_metadata(path) {
        Ok(meta) => {
            if meta.is_symlink() {
                return Err(UNSAFE.into());
            }
            #[cfg(windows)]
            if meta.file_attributes() & 0x400 != 0 { // FILE_ATTRIBUTE_REPARSE_POINT
                return Err(UNSAFE.into());
            }
            Ok(Some(meta))
        }
        Err(err) if err.kind() == ErrorKind::NotFound => Ok(None),
        Err(_) => Err(UNSAFE.into()),
    }
}

impl RecipientStore {
    pub fn for_user() -> Result<Self, String> {
        let key = if cfg!(windows) { "USERPROFILE" } else { "HOME" };
        let profile = PathBuf::from(env::var_os(key).ok_or(UNSAFE)?);
        if !profile.is_absolute() {
            return Err(UNSAFE.into());
        }
        Ok(Self { profile })
    }

    fn directory(&self, create: bool) -> Result<Option<PathBuf>, String> {
        let home = metadata(&self.profile)?.ok_or(UNSAFE)?;
        if !home.is_dir() {
            return Err(UNSAFE.into());
        }
        let path = self.profile.join(STORE_DIR);
        if create {
            #[cfg(unix)]
            let created = fs::DirBuilder::new().mode(0o700).create(&path);
            #[cfg(not(unix))]
            let created = fs::create_dir(&path);
            if let Err(err) = created {
                if err.kind() != ErrorKind::AlreadyExists {
                    return Err(UNSAFE.into());
                }
            }
        }
        let Some(meta) = metadata(&path)? else { return Ok(None) };
        if !meta.is_dir() {
            return Err(UNSAFE.into());
        }
        #[cfg(unix)]
        if meta.uid() != home.uid() || meta.mode() & 0o077 != 0 {
            return Err(UNSAFE.into());
        }
        Ok(Some(path))
    }

    fn marker(recipient: Recipient) -> String {
        format!("canopy-frame-recipient-v1 {}\n", recipient.id())
    }

    pub fn granted(&self, recipient: Recipient) -> Result<bool, String> {
        let Some(dir) = self.directory(false)? else { return Ok(false) };
        let path = dir.join(recipient.id());
        let Some(meta) = metadata(&path)? else { return Ok(false) };
        let expected = Self::marker(recipient);
        if !meta.is_file() || meta.len() != expected.len() as u64 {
            return Err(UNSAFE.into());
        }
        let mut options = OpenOptions::new();
        options.read(true);
        #[cfg(windows)]
        options.custom_flags(0x0020_0000); // FILE_FLAG_OPEN_REPARSE_POINT
        let file = options.open(path).map_err(|_| UNSAFE)?;
        #[cfg(windows)]
        if !single_link_file(&file) {
            return Err(UNSAFE.into());
        }
        #[cfg(unix)]
        {
            let opened = file.metadata().map_err(|_| UNSAFE)?;
            if opened.dev() != meta.dev() || opened.ino() != meta.ino()
                || opened.mode() & 0o077 != 0 || opened.nlink() != 1
                || opened.uid() != fs::metadata(dir).map_err(|_| UNSAFE)?.uid()
            {
                return Err(UNSAFE.into());
            }
        }
        let mut data = Vec::new();
        file.take(expected.len() as u64 + 1)
            .read_to_end(&mut data).map_err(|_| UNSAFE)?;
        if data != expected.as_bytes() {
            return Err(UNSAFE.into());
        }
        Ok(true)
    }

    pub fn grant(&self, recipient: Recipient) -> Result<(), String> {
        if self.granted(recipient)? {
            return Ok(());
        }
        let path = self.directory(true)?.ok_or(UNSAFE)?.join(recipient.id());
        // Exclusive creation prevents overwrites. A partial write never
        // validates and can be cleared with revoke.
        let mut options = OpenOptions::new();
        options.create_new(true).write(true);
        #[cfg(unix)]
        options.mode(0o600);
        let mut file = options.open(path).map_err(|_| UNSAFE)?;
        file.write_all(Self::marker(recipient).as_bytes()).map_err(|_| UNSAFE)?;
        file.sync_all().map_err(|_| UNSAFE.to_owned())
    }

    pub fn revoke(&self, recipient: Recipient) -> Result<(), String> {
        let Some(dir) = self.directory(false)? else { return Ok(()) };
        let path = dir.join(recipient.id());
        if let Some(meta) = metadata(&path)? {
            if !meta.is_file() {
                return Err(UNSAFE.into());
            }
            fs::remove_file(path).map_err(|_| UNSAFE)?;
        }
        Ok(())
    }
}

pub(crate) struct FrameAccess {
    pub expected: FrameRoute,
    pub current: Box<dyn Fn() -> Option<FrameRoute> + Send + Sync>,
    pub store: RecipientStore,
}

impl FrameAccess {
    pub fn check(&self) -> Result<(), String> {
        if (self.current)().as_ref() != Some(&self.expected) {
            return Err("Frame route unknown or changed. Bind a verified route again.".into());
        }
        let mut missing = Vec::new();
        for &recipient in self.expected.recipients() {
            if !self.store.granted(recipient)? {
                missing.push(recipient.name());
            }
        }
        if !missing.is_empty() {
            return Err(format!("Screen sharing consent required for {}", missing.join(", ")));
        }
        Ok(())
    }
}

const USAGE: &str = "Use --frame-recipients list | grant ID | revoke ID as a standalone command";

/// Both preview binaries call this before creating a backend. A mixed command
/// must never grant consent or fall through to self-test.
pub fn recipient_command(args: &[String]) -> Option<Result<String, String>> {
    if !args.iter().any(|arg| arg == "--frame-recipients") {
        return None;
    }
    Some(manage(args))
}

fn manage(args: &[String]) -> Result<String, String> {
    let [flag, operation, rest @ ..] = args else { return Err(USAGE.into()) };
    if flag != "--frame-recipients" {
        return Err(USAGE.into());
    }
    let store = RecipientStore::for_user()?;
    let mut output = String::from("Screen recipient settings only. No connection or capture.\n");
    match (operation.as_str(), rest) {
        ("list", []) => {
            for recipient in Recipient::ALL {
                let status = if store.granted(recipient)? { "granted" } else { "not granted" };
                output.push_str(&format!("{} ({})  {}\n", recipient.name(), recipient.id(), status));
            }
        }
        ("grant" | "revoke", [id]) => {
            let recipient = Recipient::parse(id)?;
            if operation == "grant" {
                store.grant(recipient)?;
                output.push_str(&format!("Granted screen recipient consent for {}.\n", recipient.name()));
            } else {
                store.revoke(recipient)?;
                output.push_str(&format!("Revoked screen recipient consent for {}.\n", recipient.name()));
            }
        }
        _ => return Err(USAGE.into()),
    }
    Ok(output)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::backend::FakeBackend;
    use crate::frame_gate::{FrameDecision, FrameGate};
    use crate::runner::SessionRunner;
    use canopy_protocol::ExecutionMode;
    use std::sync::{Arc, Mutex};

    struct Fixture(RecipientStore);

    impl Fixture {
        fn new(label: &str) -> Self {
            let profile = env::temp_dir().join(format!("canopy-frame-{label}-{}", std::process::id()));
            fs::create_dir(&profile).unwrap();
            Self(RecipientStore { profile })
        }
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            fs::remove_dir_all(&self.0.profile).unwrap();
        }
    }

    fn runner() -> SessionRunner<FakeBackend> {
        SessionRunner::new(FakeBackend::default(), ExecutionMode::Guide, vec![], 1.0)
    }

    fn bind(runner: &mut SessionRunner<FakeBackend>, route: &FrameRoute, store: &RecipientStore) {
        let current = route.clone();
        runner.bind_frame_route(route.clone(), store.clone(), move || Some(current.clone()));
    }

    #[test]
    fn unknown_and_ambiguous_routes_are_not_local() {
        for digest in ["", "invalid", &"x".repeat(64)] {
            assert!(FrameRoute::verified_local(digest).is_err());
        }
        let digest = "a".repeat(64);
        for ids in [
            vec![], vec![""], vec!["fake"], vec!["local"], vec!["openrouter"],
            vec!["openai", "custom"], vec!["gemini", "gemini"], vec!["openai:secret"],
        ] {
            assert!(FrameRoute::hosted(&digest, &ids).is_err());
        }
        assert!(runner().poll_frame(0).is_err());
    }

    #[test]
    fn require_every_recipient_and_recheck_revocation_before_capture() {
        let fixture = Fixture::new("grants");
        let store = &fixture.0;
        let route = FrameRoute::hosted(&"a".repeat(64), &["openai", "gemini"]).unwrap();
        let mut session = runner();
        assert!(session.poll_frame(0).is_err());
        bind(&mut session, &route, store);
        let error = session.poll_frame(1).unwrap_err();
        assert!(error.contains("OpenAI") && error.contains("Google Gemini"));
        assert!(!store.profile.join(STORE_DIR).exists());
        store.grant(Recipient::Gemini).unwrap();
        bind(&mut session, &route, store);
        assert!(session.poll_frame(2).unwrap_err().contains("OpenAI"));
        assert_eq!(session.backend.frames_captured, 0);

        store.grant(Recipient::OpenAi).unwrap();
        bind(&mut session, &route, store);
        assert_eq!(session.poll_frame(3).unwrap(), Some(FrameDecision::SendInitial));
        assert_eq!(session.poll_frame(4).unwrap(), None);
        assert_eq!(session.backend.frames_captured, 2);
        store.revoke(Recipient::Gemini).unwrap();
        assert!(session.poll_frame(6000).is_err());
        assert_eq!(session.backend.frames_captured, 2);
        assert!(store.granted(Recipient::OpenAi).unwrap());
    }

    #[test]
    fn route_drift_and_disconnect_disarm_even_with_grants() {
        let fixture = Fixture::new("change");
        let store = &fixture.0;
        store.grant(Recipient::OpenAi).unwrap();
        store.grant(Recipient::Anthropic).unwrap();
        let digest = "a".repeat(64);
        let route = FrameRoute::hosted(&digest, &["openai"]).unwrap();
        for changed in [
            None,
            Some(FrameRoute::hosted(&digest, &["anthropic"]).unwrap()),
            Some(FrameRoute::hosted(&"b".repeat(64), &["openai"]).unwrap()),
            Some(FrameRoute::verified_local(&digest).unwrap()),
        ] {
            let mut session = runner();
            let current = Arc::new(Mutex::new(Some(route.clone())));
            let source = current.clone();
            session.bind_frame_route(route.clone(), store.clone(), move || source.lock().unwrap().clone());
            assert!(session.poll_frame(0).unwrap().is_some());
            *current.lock().unwrap() = changed;
            assert!(session.poll_frame(1).is_err());
            *current.lock().unwrap() = Some(route.clone());
            assert!(session.poll_frame(2).is_err());
            assert_eq!(session.backend.frames_captured, 1);
        }
    }

    #[test]
    fn rebinding_a_new_route_starts_a_fresh_frame_baseline() {
        let fixture = Fixture::new("baseline");
        let mut session = runner();
        session.frame_gate = FrameGate::new(12, 8000);
        for (id, now) in [("a", 0), ("b", 1000)] {
            let route = FrameRoute::verified_local(&id.repeat(64)).unwrap();
            bind(&mut session, &route, &fixture.0);
            assert_eq!(session.poll_frame(now).unwrap(), Some(FrameDecision::SendInitial));
            assert_eq!(session.poll_frame(now + 1).unwrap(), None);
        }
        assert_eq!(session.frame_gate.diff_threshold, 12);
        assert_eq!(session.frame_gate.heartbeat_interval_ms, 8000);
    }

    #[test]
    fn a_hard_link_is_not_an_independent_grant() {
        let first = Fixture::new("first");
        let second = Fixture::new("second");
        first.0.grant(Recipient::OpenAi).unwrap();
        let dir = second.0.directory(true).unwrap().unwrap();
        fs::hard_link(first.0.profile.join(STORE_DIR).join("openai"), dir.join("openai")).unwrap();
        assert!(second.0.granted(Recipient::OpenAi).is_err());
        let route = FrameRoute::hosted(&"a".repeat(64), &["openai"]).unwrap();
        let mut session = runner();
        bind(&mut session, &route, &second.0);
        assert!(session.poll_frame(1).is_err());
        assert_eq!(session.backend.frames_captured, 0);
    }

    #[test]
    fn verified_local_still_respects_privacy_and_stop() {
        let fixture = Fixture::new("local");
        let route = FrameRoute::verified_local(&"a".repeat(64)).unwrap();
        let mut session = runner();
        bind(&mut session, &route, &fixture.0);
        session.backend.window.title = "1Password".into();
        assert!(session.poll_frame(10).unwrap_err().contains("Privacy Shield"));
        assert_eq!(session.backend.frames_captured, 0);
        session.backend.window.title.clear();
        assert!(session.poll_frame(20).unwrap().is_some());
        assert!(!session.on_escape_key(30));
        assert!(session.on_escape_key(40));
        assert!(session.poll_frame(50).is_err());
        assert_eq!(session.backend.frames_captured, 1);
        assert!(!fixture.0.profile.join(STORE_DIR).exists());
    }

    #[test]
    fn corrupted_or_misplaced_acknowledgment_blocks_polling() {
        let fixture = Fixture::new("malformed");
        let store = &fixture.0;
        let route = FrameRoute::hosted(&"a".repeat(64), &["openai"]).unwrap();
        let mut session = runner();
        store.grant(Recipient::OpenAi).unwrap();
        let marker = store.profile.join(STORE_DIR).join("openai");
        for data in ["", "canopy-frame-recipient-v1 gemini\n", "untrusted credential"] {
            fs::write(&marker, data).unwrap();
            bind(&mut session, &route, store);
            let error = session.poll_frame(10).unwrap_err();
            assert!(!error.contains("credential"));
            assert!(store.grant(Recipient::OpenAi).is_err());
            assert_eq!(fs::read_to_string(&marker).unwrap(), data);
        }
        assert_eq!(session.backend.frames_captured, 0);
        store.revoke(Recipient::OpenAi).unwrap();
        assert!(!store.granted(Recipient::OpenAi).unwrap());
    }

    #[cfg(unix)]
    #[test]
    fn refuse_symlinks_and_broad_permissions() {
        use std::os::unix::fs::{symlink, PermissionsExt};
        let fixture = Fixture::new("permissions");
        let store = &fixture.0;
        let dir = store.profile.join(STORE_DIR);
        let target = store.profile.join("outside");
        fs::create_dir(&target).unwrap();
        symlink(&target, &dir).unwrap();
        assert!(store.grant(Recipient::OpenAi).is_err());
        assert!(!target.join("openai").exists());
        fs::remove_file(&dir).unwrap();
        store.grant(Recipient::OpenAi).unwrap();
        let marker = dir.join("openai");
        assert_eq!(fs::metadata(&dir).unwrap().mode() & 0o077, 0);
        assert_eq!(fs::metadata(&marker).unwrap().mode() & 0o077, 0);
        fs::set_permissions(&marker, fs::Permissions::from_mode(0o644)).unwrap();
        assert!(store.granted(Recipient::OpenAi).is_err());
        fs::rename(&marker, target.join("original")).unwrap();
        symlink(target.join("original"), &marker).unwrap();
        assert!(store.granted(Recipient::OpenAi).is_err());
        assert!(store.revoke(Recipient::OpenAi).is_err());
        assert!(target.join("original").exists());
    }
}
