import FPCore
import Foundation

public protocol EngineRunning: Sendable {
    func hello() async throws -> EngineHello
    func startHello() -> EngineOperation<EngineHello>
    func startScan(files: [String], maxWorkers: Int?) -> EngineOperation<ScanEvent>
    func startForge(_ request: ForgeRequest) -> EngineOperation<ForgeEvent>
    func scan(files: [String]) -> AsyncThrowingStream<ScanEvent, any Error>
    func scan(files: [String], maxWorkers: Int?) -> AsyncThrowingStream<ScanEvent, any Error>
    func forge(_ request: ForgeRequest) -> AsyncThrowingStream<ForgeEvent, any Error>
}

extension EngineRunning {
    public func scan(files: [String], maxWorkers: Int?) -> AsyncThrowingStream<ScanEvent, any Error> {
        scan(files: files)
    }
}

public enum ScanEvent: Sendable, Equatable {
    case progress(EngineProgress)
    case face(FaceRecord)
    case fileError(ScanFileError)
    case finished(ScanSummary)
}

public enum ForgeEvent: Sendable, Equatable {
    case progress(EngineProgress)
    case finished(ForgeReport)
}
