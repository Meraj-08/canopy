//! Recognizes the person's own mouse and keyboard. The input hooks of each
//! system feed it; events that Canopy sent itself are left out before.

use std::time::Duration;

/// Tells a hand on the mouse from a bumped desk, and a double Esc from one Esc.
#[derive(Debug, Default)]
pub struct PersonInput {
    escape: Option<Duration>,
    moved: i64,
    last_motion: Duration,
}

impl PersonInput {
    /// True for the second Esc within a second.
    pub fn key(&mut self, escape: bool, now: Duration) -> bool {
        let previous = self.escape.take();
        if !escape {
            return false;
        }
        if previous.is_some_and(|at| now.saturating_sub(at) <= Duration::from_secs(1)) {
            return true;
        }
        self.escape = Some(now);
        false
    }

    /// True once one movement has covered 28 pixels, as on the other systems.
    pub fn motion(&mut self, distance: i64, now: Duration) -> bool {
        if now.saturating_sub(self.last_motion) > Duration::from_millis(500) {
            self.moved = 0;
        }
        self.last_motion = now;
        self.moved = self.moved.saturating_add(distance);
        if self.moved >= 28 {
            self.moved = 0;
            return true;
        }
        false
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_double_escape_and_a_real_movement_are_recognized() {
        let ms = Duration::from_millis;
        let mut person = PersonInput::default();
        assert!(!person.key(true, ms(0)));
        assert!(!person.key(true, ms(1_500)));
        assert!(person.key(true, ms(2_000)));
        assert!(!person.key(true, ms(2_100)));
        assert!(!person.key(false, ms(2_200)) && !person.key(true, ms(2_300)));
        assert!(!person.motion(20, ms(0)));
        assert!(!person.motion(20, ms(900)));
        assert!(person.motion(20, ms(1_000)));
    }
}
