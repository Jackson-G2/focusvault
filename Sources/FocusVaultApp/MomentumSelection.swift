enum MomentumSubscription: String, CaseIterable, Identifiable {
    case codex, claude
    var id: Self { self }
    var title: String { self == .codex ? "ChatGPT / Codex" : "Claude subscription" }
}

enum MomentumSelection: String, CaseIterable, Identifiable {
    case sol = "gpt-6.2-sol"
    case astra = "gpt-6.2-astra"
    case previousSol = "gpt-6.1-sol"
    case sonnet, opus

    static let defaultModel = Self.sol
    static let defaultEffort = "xhigh"
    var id: Self { self }
    var subscription: MomentumSubscription { self == .sonnet || self == .opus ? .claude : .codex }
    var title: String {
        switch self {
        case .sol: return "GPT‑6.2 Sol · XHigh"
        case .astra: return "GPT‑6.2 Astra · XHigh"
        case .previousSol: return "GPT‑6.1 Sol · Max"
        case .sonnet: return "Claude Sonnet · High"
        case .opus: return "Claude Opus · High"
        }
    }
}
