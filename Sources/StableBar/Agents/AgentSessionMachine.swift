import Foundation

/// What a coding agent's session is doing, from the events its hooks send, and the approvals it waits on. Its owner
/// answers the hooks waiting on those approvals and plays the cues.
struct AgentSessionMachine: StateMachine, Codable, Equatable, Sendable {
    enum Mode: Codable, Equatable, Sendable {
        /// Started, before its first prompt.
        case ready
        case working
        /// The agent asks something only its terminal can answer, such as a question for the user.
        case needsInput
        case done
        case failed(String)
    }

    enum Event {
        case prompted
        /// The agent asks to run `AgentApproval.call`, and its hook waits for the answer.
        case asked(AgentApproval)
        /// A tool ran, so an approval asked for it was answered in the terminal.
        case toolFinished(AgentToolCall)
        /// The user answered an approval from the bar.
        case decided(UUID, AgentDecision)
        /// The hook waiting on this approval is gone, such as after its agent's timeout.
        case hookEnded(UUID)
        /// The agent asks something only its own window can answer, such as a question or a permission.
        case needsInput
        /// The agent finished a while ago and still waits for the next prompt.
        case idle
        case stopped
        case failed(String)
        case subagentStarted
        case subagentStopped
        case ended
    }

    enum Effect: Equatable {
        /// Tells the hook waiting on this approval what to answer.
        case answer(UUID, AgentDecision)
        case cue(AgentCue)
    }

    private(set) var mode = Mode.ready
    /// Approvals the agent waits on, oldest first.
    private(set) var approvals: [AgentApproval] = []
    /// Subagents the session runs now.
    private(set) var subagents = 0

    /// Whether the session waits for the user, to approve a tool or to answer in its terminal.
    var needsAttention: Bool { !approvals.isEmpty || mode == .needsInput }

    /// What the bar shows for a session, from the least pressing to the most.
    enum Status: Int, Codable, Comparable, Sendable {
        case ready, working, done, failed, waiting

        static func < (lhs: Status, rhs: Status) -> Bool { lhs.rawValue < rhs.rawValue }

        var title: String {
            switch self {
            case .ready: "Ready"
            case .working: "Working"
            case .done: "Done"
            case .failed: "Failed"
            case .waiting: "Waiting for you"
            }
        }
    }

    var status: Status {
        if needsAttention { return .waiting }
        switch mode {
        case .ready: return .ready
        case .working: return .working
        case .done: return .done
        case .failed: return .failed
        case .needsInput: return .waiting
        }
    }

    mutating func handle(_ event: Event) -> [Effect] {
        switch event {
        case .prompted:
            let effects = releaseAll()
            mode = .working
            return effects
        case let .asked(approval):
            let cue: [Effect] = needsAttention ? [] : [.cue(.attention)]
            approvals.append(approval)
            mode = .working
            return cue
        case let .toolFinished(call):
            mode = .working
            guard let index = approvals.firstIndex(where: { $0.call == call }) else { return [] }
            return [.answer(approvals.remove(at: index).id, .release)]
        case let .decided(id, decision):
            guard let index = approvals.firstIndex(where: { $0.id == id }) else { return [] }
            approvals.remove(at: index)
            return [.answer(id, decision)]
        case let .hookEnded(id):
            approvals.removeAll { $0.id == id }
            return []
        case .needsInput:
            // A permission prompt in the agent's window comes with the approval its hook asks about here.
            guard approvals.isEmpty, mode != .needsInput else { return [] }
            mode = .needsInput
            return [.cue(.attention)]
        case .idle:
            guard mode == .working else { return [] }
            mode = .needsInput
            return [.cue(.attention)]
        case .stopped:
            let effects = releaseAll()
            subagents = 0
            // OpenCode follows a failure with a stop.
            if case .failed = mode { return effects }
            let cue: [Effect] = mode == .working || mode == .needsInput ? [.cue(.done)] : []
            mode = .done
            return effects + cue
        case let .failed(message):
            let effects = releaseAll()
            mode = .failed(message)
            subagents = 0
            return effects + [.cue(.failure)]
        case .subagentStarted:
            subagents += 1
            return []
        case .subagentStopped:
            subagents = max(subagents - 1, 0)
            return []
        case .ended:
            return releaseAll()
        }
    }

    /// Lets every waiting hook go without an answer, so its terminal's own prompt decides.
    private mutating func releaseAll() -> [Effect] {
        defer { approvals = [] }
        return approvals.map { .answer($0.id, .release) }
    }
}

/// What a hook answers an agent that asked to run a tool.
enum AgentDecision: Equatable, Sendable {
    case allow
    /// Allows the tool, and adds the rules the agent offered so it stops asking.
    case allowAlways
    /// Answers an AskUserQuestion call: each question's chosen labels, joined with commas.
    case answer([String: String])
    /// Denies the tool, telling the agent `message`, which can say what to do instead.
    case deny(String)
    /// No answer: the agent's own prompt in its terminal decides.
    case release
}

/// A sound for a change the user may want to hear about while looking elsewhere.
enum AgentCue: Equatable, Sendable {
    case attention, done, failure
}

/// A tool an agent asks to run and waits on the user for.
struct AgentApproval: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let call: AgentToolCall
    /// The rules that allowing it always adds, as the agent writes them, such as `Bash(npm test:*)`.
    var rules: [String] = []
    let asked: Date
}
