import Foundation
import CrocheFFI

// Pure legacy-event reader retained for existing stream-kernel/reader witnesses.
enum CoreEvent {
    static func publicSequence(_ value: UInt64) throws -> Int {
        guard let result = Int(exactly: value) else { throw LegacyCrocheError("invalid_input", "Core sequence is outside the public range") }
        return result
    }
    // Validate only Core envelope fields, never arbitrary app data/output or usage values.
    private struct Sequences: Decodable {
        enum Keys: String, CodingKey { case seq, firstSeq, clearedSeq, head, floor, afterSeq, throughSeq, messages, streaming }
        init(from decoder: Decoder) throws {
            let keys = try decoder.container(keyedBy: Keys.self)
            for key in [Keys.seq, .firstSeq, .clearedSeq, .head, .floor, .afterSeq, .throughSeq] {
                if keys.contains(key), !(try keys.decodeNil(forKey: key)) {
                    let value: UInt64
                    do { value = try keys.decode(UInt64.self, forKey: key) }
                    catch { throw LegacyCrocheError("invalid_input", "Invalid Core sequence") }
                    _ = try CoreEvent.publicSequence(value)
                }
            }
            _ = try keys.decodeIfPresent([Sequences].self, forKey: .messages)
            _ = try keys.decodeIfPresent(Sequences.self, forKey: .streaming)
        }
    }
    static func decodeValue<T: Decodable>(_ type: T.Type, _ text: String) throws -> T {
        let bytes = Data(text.utf8)
        _ = try decoder().decode(Sequences.self, from: bytes)
        return try decoder().decode(type, from: bytes)
    }
    static func decoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { value in
            let text = try value.singleValueContainer().decode(String.self)
            let fractional = ISO8601DateFormatter(); fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            guard let date = fractional.date(from: text) ?? ISO8601DateFormatter().date(from: text) else {
                throw LegacyCrocheError("invalid_input", "Invalid Core event date")
            }
            return date
        }
        return decoder
    }
    private struct Failure: Decodable { let code: String; let message: String; let poisoned: Bool? }
    static func decodeFailure(_ text: String) throws -> LegacyStreamError {
        let value = try decoder().decode(Failure.self, from: Data(text.utf8))
        return LegacyStreamError(code: value.code, message: value.message, poisoned: value.poisoned ?? false)
    }
    private struct Event: Decodable {
        let value: LegacyRuntimeEvent
        enum Keys: String, CodingKey { case type, seq, images, messages, reachedFloor, logId, clearedSeq }
        init(from decoder: Decoder) throws {
            let keys = try decoder.container(keyedBy: Keys.self)
            let type = try keys.decode(String.self, forKey: .type)
            switch type {
            case "input":
                struct Input: Decodable { let seq: Int; let firstSeq: Int; let id: String; let kind: InputKind; let text: String?; let images: [LegacyImageSummary]?; let status: LegacyInputStatus; let error: LegacyRuntimeError?; let at: Date }
                let v = try Input(from: decoder)
                value = .input(LegacyInputEvent(seq: v.seq, firstSeq: v.firstSeq, id: v.id, kind: v.kind, text: v.text, images: v.images ?? [], status: v.status, error: v.error, at: v.at))
            case "message.start": value = .messageStart(try LegacyMessageStart(from: decoder))
            case "message.delta": value = .messageDelta(try LegacyMessageDelta(from: decoder))
            case "message.end": value = .messageEnd(try LegacyMessageEnd(from: decoder))
            case "state": value = .state(try LegacyStateEvent(from: decoder))
            case "snapshot": value = .snapshot(try LegacySnapshot(from: decoder))
            case "gap": value = .gap(try LegacyGap(from: decoder))
            case "app": value = .app(try LegacyAppStreamEvent(from: decoder))
            case "turn": value = .turn(try LegacyTurnEvent(from: decoder))
            case "cleared": value = .cleared(try LegacyCleared(from: decoder))
            case "error":
                if keys.contains(.seq) { value = .error(try LegacyErrorEvent(from: decoder)) }
                else {
                    let e = try Failure(from: decoder)
                    value = .streamError(LegacyStreamError(code: e.code, message: e.message, poisoned: e.poisoned ?? false))
                }
            case "page": value = .page(LegacyPage(messages: try keys.decode([Event].self, forKey: .messages).map(\.value), reachedFloor: try keys.decode(Bool.self, forKey: .reachedFloor), logId: try keys.decode(String.self, forKey: .logId), clearedSeq: try keys.decode(Int.self, forKey: .clearedSeq)))
            case "replaced": value = .replaced
            default:
                var fields = try JSON(from: decoder).object ?? [:]
                fields.removeValue(forKey: "type")
                value = .unknown(type: type, fields: .object(fields))
            }
        }
    }
    static func decode(_ text: String) throws -> LegacyRuntimeEvent { try decodeValue(Event.self, text).value }
}
