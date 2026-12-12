import FPCore
import Foundation

enum DecodedEvent: Sendable, Equatable {
    case hello(EngineHello)
    case progress(EngineProgress)
    case face(FaceRecord)
    case fileError(ScanFileError)
    case result(command: String, summary: ScanSummary?, report: ForgeReport?)
    case error(HelperFailure)
}

/// Decodes one NDJSON line per call in a single parse. The command reaches `WireEvent` through the shared
/// `JSONDecoder`'s `userInfo`, so an instance (and every copy of it) must stay on one thread: each stdout
/// reader owns its own.
struct EventDecoder {
    private static let commandKey = CodingUserInfoKey(rawValue: "FPEngineClient.EventDecoder.command")!

    private let jsonDecoder = JSONDecoder()

    private struct WireEvent: Decodable {
        let event: DecodedEvent?

        private enum CodingKeys: String, CodingKey {
            case protocolVersion = "protocol"
            case type
            case face
            case command
            case summary
            case report
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let protocolVersion = try container.decode(Int.self, forKey: .protocolVersion)
            let type = try container.decode(String.self, forKey: .type)
            guard protocolVersion == EngineClient.supportedProtocol else {
                throw EngineError.incompatibleHelper(
                    reported: protocolVersion, supported: EngineClient.supportedProtocol)
            }
            let known = ["hello", "progress", "face", "file_error", "result", "error"]
            guard known.contains(type) else {
                event = nil
                return
            }
            guard let command = decoder.userInfo[EventDecoder.commandKey] as? String else {
                throw EngineError.protocolViolation("missing decode command context", stderrTail: "")
            }
            let allowed =
                command == "hello"
                ? ["hello", "result", "error"]
                : command == "scan"
                    ? ["progress", "face", "file_error", "result", "error"] : ["progress", "result", "error"]
            guard allowed.contains(type) else {
                throw EngineError.protocolViolation("unexpected \(type) during \(command)", stderrTail: "")
            }
            do {
                switch type {
                case "hello": event = .hello(try EngineHello(from: decoder))
                case "progress":
                    let progress = try EngineProgress(from: decoder)
                    if progress.stage == .prepare {
                        switch (progress.materialIndex, progress.done, progress.total) {
                        case (let index?, nil, nil) where index >= 0: break
                        case (nil, let done?, let total?) where done >= 0 && done < total: break
                        default:
                            throw EngineError.protocolViolation("invalid prepare progress", stderrTail: "")
                        }
                    }
                    event = .progress(progress)
                case "face": event = .face(try container.decode(FaceRecord.self, forKey: .face))
                case "file_error": event = .fileError(try ScanFileError(from: decoder))
                case "error": event = .error(try HelperFailure(from: decoder))
                default:
                    let resultCommand = try container.decode(String.self, forKey: .command)
                    let summary = try container.decodeIfPresent(ScanSummary.self, forKey: .summary)
                    let report = try container.decodeIfPresent(ForgeReport.self, forKey: .report)
                    guard resultCommand == command else {
                        throw EngineError.protocolViolation(
                            "result command \(resultCommand) does not match \(command)", stderrTail: "")
                    }
                    guard command != "scan" || summary != nil, command != "forge" || report != nil else {
                        throw EngineError.protocolViolation("result lacks \(command) payload", stderrTail: "")
                    }
                    event = .result(command: resultCommand, summary: summary, report: report)
                }
            } catch let error as EngineError {
                throw error
            } catch {
                throw EngineError.protocolViolation("cannot decode \(type): \(error)", stderrTail: "")
            }
        }
    }

    func decode(_ line: Data, command: String) throws -> DecodedEvent? {
        jsonDecoder.userInfo[Self.commandKey] = command
        defer { jsonDecoder.userInfo.removeValue(forKey: Self.commandKey) }
        do {
            return try jsonDecoder.decode(WireEvent.self, from: line).event
        } catch let error as EngineError {
            throw error
        } catch {
            throw EngineError.protocolViolation(
                "not a JSON event: \(String(decoding: line.prefix(200), as: UTF8.self))", stderrTail: ""
            )
        }
    }
}

// `JSONDecoder` is `@unchecked Sendable`, which would make this struct implicitly Sendable. Sharing one across
// threads would race on the per-call `userInfo` command, so keep it confined to the thread that made it.
@available(*, unavailable)
extension EventDecoder: Sendable {}
