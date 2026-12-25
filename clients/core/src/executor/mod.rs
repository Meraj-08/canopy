//! Desktop execution shared by the Windows and Linux clients.
//!
//! [`DesktopExecutor`] holds every safety decision. A [`PlatformExecutor`]
//! only reads the desktop and sends one input it was given a commit for.

mod authority;
mod engine;
mod person;
mod platform;
pub mod risk;
#[doc(hidden)]
pub mod testing;
mod wire;

pub use authority::{ExecutionAuthority, StopCause, WriteCommit};
pub use engine::{ApprovalRequest, Clock, DesktopExecutor, ExecutorConfig, Observation, ObservedControl, SystemClock};
pub use person::PersonInput;
pub use platform::*;
pub use wire::*;
