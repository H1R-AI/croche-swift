import Foundation

/// Native spelling of the same question union as the TS App API. Core validates every value.
public enum DecisionQuestion: Sendable {
    /// One option of a `choice` question.
    public struct Choice: Sendable {
        /// The option id: 1-64 characters of `A-Z a-z 0-9 _ . : -`, distinct within the question.
        public let id: String
        /// What the option means, 1-4000 characters.
        public let description: String?
        /// Creates an option.
        public init(id: String, description: String? = nil) { self.id = id; self.description = description }
    }
    /// A yes/no question. The optional descriptions explain what `true` and `false` mean.
    case noul(id: String, instructions: String, trueDescription: String? = nil, falseDescription: String? = nil)
    /// Pick one of 2-255 options, in order.
    case choice(id: String, instructions: String, criteria: [Choice])
    /// Rate on 2-10 levels, lowest first.
    case score(id: String, instructions: String, criteria: [String])

    var json: JSON {
        let id: String, instructions: String, type: String
        var criteria: JSON?
        switch self {
        case let .noul(key, text, yes, no):
            id = key; instructions = text; type = "noul"
            var values: [String: JSON] = [:]
            if let yes { values["true"] = .string(yes) }; if let no { values["false"] = .string(no) }
            if !values.isEmpty { criteria = .object(values) }
        case let .choice(key, text, choices):
            id = key; instructions = text; type = "choice"
            criteria = .array(choices.map { choice in
                var value: [String: JSON] = ["id": .string(choice.id)]
                if let description = choice.description { value["description"] = .string(description) }
                return .object(value)
            })
        case let .score(key, text, levels):
            id = key; instructions = text; type = "score"; criteria = .array(levels.map(JSON.string))
        }
        var value: [String: JSON] = ["id": .string(id), "type": .string(type), "instructions": .string(instructions)]
        if let criteria { value["criteria"] = criteria }
        return .object(value)
    }
}

/// A question in ``DecideInput``: the id of one configured on the decision agent, or a question given inline.
///
/// Inline questions are checked against the model only at `decide`.
public enum DecisionQuestionRef: Sendable {
    /// A question configured under the agent's `questions`.
    case named(String)
    /// A question supplied with this call.
    case inline(DecisionQuestion)
    var json: JSON { switch self { case .named(let id): return .string(id); case .inline(let question): return question.json } }
}
/// The input to ``CrocheAgent/decide(_:)``.
public struct DecideInput: Sendable {
    /// A correlation id for ``CrocheAgent/cancel(_:)``, not a replay key: reusing it after the decision settles buys a
    /// new decision, and reusing it while one is in flight is refused with `idempotency_conflict`.
    public let id: String?
    /// The app data to evaluate.
    public let state: JSON
    /// The questions to answer. `nil` asks the agent's configured questions; an agent with none configured needs them here.
    public let questions: [DecisionQuestionRef]?
    /// Creates a decision input.
    public init(id: String? = nil, state: JSON, questions: [DecisionQuestionRef]? = nil) {
        self.id = id; self.state = state; self.questions = questions
    }
    var json: JSON {
        var value: [String: JSON] = ["state": state]
        if let id { value["id"] = .string(id) }
        if let questions { value["questions"] = .array(questions.map(\.json)) }
        return .object(value)
    }
}
/// A confidence the provider reported for one answer.
///
/// Core keeps it only when it matches its own calculation from the answer's probabilities, within 0.01.
public struct DecisionConfidence: Decodable, Sendable {
    /// The confidence, from 0 to 1.
    public let value: Double
    /// Open provider method, passed through without inference.
    public let method: String
}
/// The answer to one question in a ``DecisionResult``.
public enum DecisionAnswer: Decodable, Sendable {
    /// A yes/no answer. `value` is `probability >= 0.5`; `probability` is the probability of `true`.
    case noul(value: Bool, probability: Double?, confidence: DecisionConfidence?)
    /// The chosen option id, with a probability per option id when the provider gave them.
    case choice(value: String, probabilities: [String: Double]?, confidence: DecisionConfidence?)
    /// The expected level, a zero-based index weighted by `probabilities` (one per level, lowest first).
    case score(value: Double, probabilities: [Double]?, confidence: DecisionConfidence?)
    /// The provider declined to answer, with its reason when it gave one.
    case refusal(reason: String?)
    /// An answer type this SDK does not know, with its original type and fields.
    case unknown(originalType: String, fields: JSON)

    /// Decodes an answer by its `type`. An unrecognized type becomes ``unknown(originalType:fields:)``.
    public init(from decoder: Decoder) throws {
        let value = try JSON(from: decoder)
        func read<T: Decodable>(_ type: T.Type, _ key: String) throws -> T {
            try JSONDecoder().decode(type, from: value[key].encoded())
        }
        func optional<T: Decodable>(_ type: T.Type, _ key: String) throws -> T? {
            value[key] == .null ? nil : try read(type, key)
        }
        let type = try read(String.self, "type")
        switch type {
        case "noul": self = .noul(value: try read(Bool.self, "value"), probability: try optional(Double.self, "probability"), confidence: try optional(DecisionConfidence.self, "confidence"))
        case "choice": self = .choice(value: try read(String.self, "value"), probabilities: try optional([String: Double].self, "probabilities"), confidence: try optional(DecisionConfidence.self, "confidence"))
        case "score": self = .score(value: try read(Double.self, "value"), probabilities: try optional([Double].self, "probabilities"), confidence: try optional(DecisionConfidence.self, "confidence"))
        case "refusal": self = .refusal(reason: try optional(String.self, "reason"))
        case "unknown": self = .unknown(originalType: try read(String.self, "originalType"), fields: value["fields"])
        default: self = .unknown(originalType: type, fields: value)
        }
    }
}
/// The result of ``CrocheAgent/decide(_:)``.
public struct DecisionResult: Decodable, Sendable {
    /// The decision's correlation id: the input's `id`, or the one Core assigned.
    public let id: String
    /// The model that served the call: the configured id, or a dated snapshot of it (`<id>-YYYYMMDD`).
    /// Check it with `model == configured || model.hasPrefix(configured + "-")`, and key thresholds by the full id.
    public let model: String
    /// One answer per question id.
    public let answers: [String: DecisionAnswer]
    /// Deprecated: always absent since 0.8.1; removed in the next breaking version.
    @available(*, deprecated, message: "Always absent since 0.8.1; removed in the next breaking version.")
    public let provider: String?
    /// Token counts for this call: `input_tokens` and `output_tokens`. The price is `cost`, in credits.
    public let usage: JSON
    /// Cost in credits, when reported.
    public let cost: Double?
    /// Open status; unknown costs stay nil, never the estimate.
    public let costStatus: String
}
public extension CrocheAgent {
    /// Classify app data for a workflow, such as routing a support ticket without starting a chat.
    ///
    /// Task cancellation fires the existing Core token; Core owns handoff and settlement.
    func decide(_ input: DecideInput) async throws -> DecisionResult {
        let core = try self.core, input = text(input.json)
        let result = try await cancellable {
            try core.decide(inputJson: input, optionsJson: nil, cancel: $0)
        }
        return try decode(DecisionResult.self, result)
    }
}
