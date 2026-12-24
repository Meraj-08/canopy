import Foundation

/// Which paired agents may already know what was on the screen. An agent that has
/// can write its next request from a page's words, so a new request from it is not
/// a clean start for `ReadContentGate`.
///
/// Only an agent paired in this run and shown nothing since counts as clean.
/// Everything else starts closed: a pairing set up before launch, because an
/// earlier run is not remembered here, and a task whose agent is not known.
@MainActor
package final class AgentReads {
    private var clean: Set<String> = []
    private var submitted: (task: UUID, caller: String)?

    package init() {}

    /// A new pairing is the only reset. Turning window sharing off and on is not
    /// one: the agent still remembers what it saw.
    func paired(_ caller: String) { clean.insert(caller) }

    func unpaired(_ caller: String) { clean.remove(caller) }

    /// Call this straight before anything taken from the screen goes to the agent.
    /// It stays marked when sending fails.
    func shown(to caller: String) { clean.remove(caller) }

    func submitted(_ task: UUID, by caller: String) { submitted = (task, caller) }

    /// Ask again when the user approves: the agent may have been shown more since.
    func mayHaveRead(_ task: UUID) -> Bool {
        guard let submitted, submitted.task == task else { return true }
        return !clean.contains(submitted.caller)
    }
}
