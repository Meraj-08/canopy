//! The single place that decides whether an input may still be sent.
//!
//! Stop and commit share one lock, so there is no moment at which Stop has
//! returned and a later write can still begin.

use std::sync::{Arc, Mutex, MutexGuard};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StopCause {
    /// The person pressed Stop, or the brain sent it.
    Stop,
    /// The person used the mouse or keyboard while Canopy was acting.
    Takeover,
    /// The takeover monitor stopped working, so nobody could interrupt.
    MonitorLost,
    Disconnected,
}

#[derive(Debug, Default)]
struct State {
    stopped: Option<StopCause>,
    turn: u64,
    busy: bool,
    unresolved: bool,
    asking: bool,
    /// Counts the person's own input while a question is open.
    answers: u64,
}

/// Cloning gives another handle on the same authority, for a Stop button, a
/// socket reader or an input hook on another thread.
#[derive(Debug, Clone, Default)]
pub struct ExecutionAuthority {
    state: Arc<Mutex<State>>,
}

impl ExecutionAuthority {
    pub fn new() -> Self {
        Self::default()
    }

    fn lock(&self) -> MutexGuard<'_, State> {
        // Every update is a plain assignment, so a poisoned state is still whole.
        self.state.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
    }

    /// Permanent for this session. A new session needs a new authority.
    pub fn stop(&self, cause: StopCause) {
        let mut state = self.lock();
        state.stopped.get_or_insert(cause);
    }

    /// An input hook saw the person's own mouse or keyboard. It ends the
    /// session only while Canopy is acting: answering a question needs the
    /// mouse, and between actions nothing of Canopy's is in the way.
    pub fn person_used_input(&self) {
        let mut state = self.lock();
        if state.asking {
            state.answers += 1;
        } else if state.busy {
            state.stopped.get_or_insert(StopCause::Takeover);
        }
    }

    pub fn stop_cause(&self) -> Option<StopCause> {
        self.lock().stopped
    }

    pub fn is_active(&self) -> bool {
        self.lock().stopped.is_none()
    }

    /// True after an input that may have reached the app without proof of its
    /// effect. Nothing else is sent until the person has looked.
    pub fn has_unresolved_write(&self) -> bool {
        self.lock().unresolved
    }

    /// A correction or a new request. Commands from the previous turn can no
    /// longer commit, even when they were already approved.
    pub fn next_turn(&self) {
        self.lock().turn += 1;
    }

    /// Only for the person's own answer that they checked the app.
    pub fn person_checked_result(&self) {
        self.lock().unresolved = false;
    }

    pub(super) fn is_current(&self, turn: u64) -> bool {
        let state = self.lock();
        state.stopped.is_none() && state.turn == turn
    }

    pub(super) fn begin(&self) -> Result<u64, &'static str> {
        let mut state = self.lock();
        if state.stopped.is_some() {
            return Err("Stopped. Nothing was sent.");
        }
        if state.unresolved {
            return Err("An earlier action is uncertain. Check the app before continuing.");
        }
        if state.busy {
            return Err("Another action is still running.");
        }
        state.busy = true;
        Ok(state.turn)
    }

    pub(super) fn end(&self) {
        self.lock().busy = false;
    }

    pub(super) fn set_asking(&self, asking: bool) {
        self.lock().asking = asking;
    }

    pub(super) fn answers(&self) -> u64 {
        self.lock().answers
    }

    /// The last step before a native call. From here on the effect is possible.
    pub(super) fn commit(&self, turn: u64) -> Option<WriteCommit> {
        let mut state = self.lock();
        if state.stopped.is_some() || state.turn != turn || !state.busy || state.asking || state.unresolved {
            return None;
        }
        state.unresolved = true;
        drop(state);
        Some(WriteCommit { authority: self.clone(), turn })
    }

    pub(super) fn settle(&self) {
        self.lock().unresolved = false;
    }
}

/// Permission for exactly one native operation. It cannot be cloned or built
/// outside the authority, and an adapter consumes it, so a retry needs a new
/// command, a new permit and a new check of the target.
#[derive(Debug)]
pub struct WriteCommit {
    authority: ExecutionAuthority,
    turn: u64,
}

impl WriteCommit {
    /// Adapters that must send several events check this between them.
    pub fn still_active(&self) -> bool {
        self.authority.is_current(self.turn)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn stop_wins_over_a_command_that_was_already_admitted() {
        let authority = ExecutionAuthority::new();
        let turn = authority.begin().unwrap();
        authority.stop(StopCause::Stop);
        assert!(authority.commit(turn).is_none());
        assert!(!authority.has_unresolved_write());
    }

    #[test]
    fn one_admission_commits_once_and_blocks_the_next_until_settled() {
        let authority = ExecutionAuthority::new();
        let turn = authority.begin().unwrap();
        assert!(authority.begin().is_err(), "one command at a time");
        let commit = authority.commit(turn).unwrap();
        assert!(commit.still_active());
        assert!(authority.commit(turn).is_none(), "no second write");
        authority.end();
        assert!(authority.begin().is_err(), "uncertain until settled");
        authority.settle();
        assert!(authority.begin().is_ok());
    }

    #[test]
    fn a_new_turn_fences_the_old_command() {
        let authority = ExecutionAuthority::new();
        let turn = authority.begin().unwrap();
        authority.next_turn();
        assert!(authority.commit(turn).is_none());
    }

    #[test]
    fn the_persons_input_stops_only_a_running_action() {
        let authority = ExecutionAuthority::new();
        authority.person_used_input();
        assert!(authority.is_active());
        let turn = authority.begin().unwrap();
        authority.set_asking(true);
        authority.person_used_input();
        assert!(authority.is_active() && authority.answers() == 1);
        assert!(authority.commit(turn).is_none(), "nothing is sent while a question is open");
        authority.set_asking(false);
        authority.person_used_input();
        assert_eq!(authority.stop_cause(), Some(StopCause::Takeover));
    }

    #[test]
    fn the_first_stop_cause_is_kept() {
        let authority = ExecutionAuthority::new();
        let other = authority.clone();
        other.stop(StopCause::Takeover);
        authority.stop(StopCause::Disconnected);
        assert_eq!(authority.stop_cause(), Some(StopCause::Takeover));
    }
}
