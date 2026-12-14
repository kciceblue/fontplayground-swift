import FPCore
import Foundation
import Testing

@testable import FPEngineClient

struct WireTests {
    @Test func lineFramerHandlesEverySplitPoint() throws {
        let input = Data("one\ntwo\nthree\n".utf8)
        let expected = ["one", "two", "three"].map { Data($0.utf8) }
        for index in 0...input.count {
            var framer = LineFramer()
            let first = try framer.append(input.prefix(index))
            let last = try framer.append(input.dropFirst(index))
            #expect(first + last == expected)
            #expect(framer.finish() == nil)
        }
        var framer = LineFramer()
        var lines: [Data] = []
        for byte in input { lines += try framer.append([byte]) }
        #expect(lines == expected)
        #expect(try framer.append(Data("\n\npartial".utf8)).isEmpty)
        #expect(framer.finish() == Data("partial".utf8))
        #expect(throws: LineFramer.Error.self) {
            try framer.append(Data(repeating: 120, count: LineFramer.maximumLineBytes + 1))
        }
    }

    @Test func stderrRingKeepsTail() {
        var ring = StderrRing(capacity: 16)
        ring.append(Data("0123456789abcdefghij".utf8))
        #expect(ring.tail == "456789abcdefghij" && ring.byteCount == 16)
        ring.append([0xff])
        #expect(ring.tail == "56789abcdefghij�" && ring.byteCount == 16)
    }

    @Test func decodesProtocolExamples() throws {
        let decoder = EventDecoder()
        var cases: [String: Int] = [:]
        for (name, command) in [("hello", "hello"), ("scan", "scan"), ("forge-ok", "forge"), ("forge-error", "forge")] {
            let lines = try RepoPaths.example(name).split(separator: 10)
            for line in lines {
                let event = try #require(try decoder.decode(Data(line), command: command))
                switch event {
                case .hello: cases["hello", default: 0] += 1
                case .progress: cases["progress", default: 0] += 1
                case .face: cases["face", default: 0] += 1
                case .fileError: cases["file_error", default: 0] += 1
                case .result: cases["result", default: 0] += 1
                case .error: cases["error", default: 0] += 1
                }
            }
        }
        #expect(Set(cases.keys) == ["hello", "progress", "face", "file_error", "result", "error"])
        #expect(cases["face"] == 3 && cases["result"] == 3)
        #expect(throws: EngineError.incompatibleHelper(reported: 2, supported: 1)) {
            try decoder.decode(Data(#"{"protocol":2,"type":"hello"}"#.utf8), command: "hello")
        }
        #expect(throws: EngineError.self) { try decoder.decode(Data("not json".utf8), command: "hello") }
        #expect(try decoder.decode(Data(#"{"protocol":1,"type":"future"}"#.utf8), command: "hello") == nil)
        #expect(throws: EngineError.self) {
            try decoder.decode(Data(#"{"protocol":1,"type":"face","face":{}}"#.utf8), command: "forge")
        }
    }

    @Test func parallelPrepareCountsCompletionsAndAttributesOnlyTheFailure() throws {
        let decoder = EventDecoder()
        let events = try RepoPaths.example("forge-parallel-error").split(separator: 10).compactMap {
            try decoder.decode(Data($0), command: "forge")
        }
        try #require(events.count == 6)
        #expect(events[2] == .progress(.init(stage: .prepare, fraction: 0.05, done: 0, total: 3)))
        #expect(events[3] == .progress(.init(stage: .prepare, fraction: 0.15, done: 0, total: 3)))
        #expect(events[4] == .progress(.init(stage: .prepare, fraction: 0.25, done: 1, total: 3)))
        guard case .error(let error) = events[5] else { Issue.record("Expected prepare failure"); return }
        #expect(error.materialIndex == 2 && error.code == .prepareFailed)
        for fields in [#""done":0"#, #""done":2,"total":1"#, #""material_index":0,"done":0,"total":3"#] {
            let line = #"{"protocol":1,"type":"progress","stage":"prepare","fraction":0.05,\#(fields)}"#
            #expect(throws: EngineError.self) { try decoder.decode(Data(line.utf8), command: "forge") }
        }
    }

    @Test func acceptsSubstagePrepareAndFinishProgressEvents() throws {
        let decoder = EventDecoder()
        let lines = [
            #"{"protocol":1,"type":"progress","stage":"prepare","fraction":0.05,"material_index":0}"#,
            #"{"protocol":1,"type":"progress","stage":"prepare","fraction":0.20,"material_index":0}"#,
            #"{"protocol":1,"type":"progress","stage":"prepare","fraction":0.35,"material_index":1}"#,
            #"{"protocol":1,"type":"progress","stage":"prepare","fraction":0.05,"done":0,"total":3}"#,
            #"{"protocol":1,"type":"progress","stage":"prepare","fraction":0.15,"done":0,"total":3}"#,
            #"{"protocol":1,"type":"progress","stage":"prepare","fraction":0.35,"done":1,"total":3}"#,
            #"{"protocol":1,"type":"progress","stage":"prepare","fraction":0.55,"done":2,"total":3}"#,
            #"{"protocol":1,"type":"progress","stage":"finish","fraction":0.85}"#,
            #"{"protocol":1,"type":"progress","stage":"finish","fraction":0.89}"#,
            #"{"protocol":1,"type":"progress","stage":"finish","fraction":0.94}"#,
        ]
        let decoded = try lines.compactMap { try decoder.decode(Data($0.utf8), command: "forge") }
        #expect(decoded.count == lines.count)
        #expect(decoded[1] == .progress(.init(stage: .prepare, fraction: 0.20, materialIndex: 0)))
        #expect(decoded[4] == .progress(.init(stage: .prepare, fraction: 0.15, done: 0, total: 3)))
        #expect(decoded[8] == .progress(.init(stage: .finish, fraction: 0.89)))
    }

    @Test func eventDecoderPreservesErrorParity() throws {
        let decoder = EventDecoder()

        let longBadLine = "not json " + String(repeating: "x", count: 250)
        #expect(
            throws: EngineError.protocolViolation(
                "not a JSON event: \(String(longBadLine.prefix(200)))", stderrTail: "")
        ) {
            try decoder.decode(Data(longBadLine.utf8), command: "hello")
        }

        for badEnvelope in [
            "[1,2,3]",
            "42",
            "null",
            #"{"type":"hello"}"#,
            #"{"protocol":1}"#,
            #"{"protocol":"1","type":"hello"}"#,
            #"{"protocol":1,"type":123}"#,
        ] {
            #expect(throws: EngineError.protocolViolation("not a JSON event: \(badEnvelope)", stderrTail: "")) {
                try decoder.decode(Data(badEnvelope.utf8), command: "hello")
            }
        }

        #expect(throws: EngineError.incompatibleHelper(reported: 99, supported: 1)) {
            try decoder.decode(Data(#"{"protocol":99,"type":"future","extra":{"bad":true}}"#.utf8), command: "scan")
        }

        #expect(
            try decoder.decode(
                Data(#"{"protocol":1,"type":"future","payload":{"nested":[1,2,3]}}"#.utf8), command: "scan") == nil
        )

        for (command, type, line) in [
            ("hello", "progress", #"{"protocol":1,"type":"progress","stage":"scan","fraction":0.5}"#),
            ("hello", "face", #"{"protocol":1,"type":"face","face":{}}"#),
            ("hello", "file_error", #"{"protocol":1,"type":"file_error"}"#),
            ("scan", "hello", #"{"protocol":1,"type":"hello"}"#),
            ("forge", "hello", #"{"protocol":1,"type":"hello"}"#),
            ("forge", "face", #"{"protocol":1,"type":"face","face":{}}"#),
            ("forge", "file_error", #"{"protocol":1,"type":"file_error"}"#),
        ] {
            #expect(throws: EngineError.protocolViolation("unexpected \(type) during \(command)", stderrTail: "")) {
                try decoder.decode(Data(line.utf8), command: command)
            }
        }

        for (command, type, line) in [
            ("hello", "hello", #"{"protocol":1,"type":"hello"}"#),
            ("scan", "progress", #"{"protocol":1,"type":"progress","stage":"scan"}"#),
            ("scan", "face", #"{"protocol":1,"type":"face","face":{}}"#),
            ("scan", "file_error", #"{"protocol":1,"type":"file_error","path":"/a"}"#),
            ("forge", "error", #"{"protocol":1,"type":"error","code":"internal"}"#),
            ("scan", "result", #"{"protocol":1,"type":"result","command":"scan","summary":"bad"}"#),
        ] {
            do {
                _ = try decoder.decode(Data(line.utf8), command: command)
                Issue.record("Expected protocolViolation for invalid \(type) payload")
            } catch EngineError.protocolViolation(let message, let stderrTail) {
                #expect(message.hasPrefix("cannot decode \(type): "))
                #expect(stderrTail.isEmpty)
            }
        }

        #expect(
            throws: EngineError.protocolViolation("result command forge does not match scan", stderrTail: "")
        ) {
            try decoder.decode(Data(#"{"protocol":1,"type":"result","command":"forge"}"#.utf8), command: "scan")
        }

        #expect(throws: EngineError.protocolViolation("result lacks scan payload", stderrTail: "")) {
            try decoder.decode(Data(#"{"protocol":1,"type":"result","command":"scan"}"#.utf8), command: "scan")
        }

        #expect(throws: EngineError.protocolViolation("result lacks forge payload", stderrTail: "")) {
            try decoder.decode(Data(#"{"protocol":1,"type":"result","command":"forge"}"#.utf8), command: "forge")
        }

        let helloResult = try decoder.decode(
            Data(#"{"protocol":1,"type":"result","command":"hello"}"#.utf8), command: "hello")
        #expect(helloResult == .result(command: "hello", summary: nil, report: nil))
    }

    @Test func reusedEventDecoderIsolatesCommandContextAcrossCalls() throws {
        let decoder = EventDecoder()
        let scanLines = try RepoPaths.example("scan").split(separator: 10).map { Data($0) }
        let forgeOkLines = try RepoPaths.example("forge-ok").split(separator: 10).map { Data($0) }
        let forgeErrorLines = try RepoPaths.example("forge-error").split(separator: 10).map { Data($0) }

        var decodedFaces = 0
        var decodedProgress = 0
        var decodedFileErrors = 0
        var decodedResults = 0
        var decodedErrors = 0

        for line in scanLines {
            switch try #require(try decoder.decode(line, command: "scan")) {
            case .face: decodedFaces += 1
            case .progress: decodedProgress += 1
            case .fileError: decodedFileErrors += 1
            case .result(let command, let summary, let report):
                #expect(command == "scan" && summary != nil && report == nil)
                decodedResults += 1
            default: Issue.record("Unexpected event during scan")
            }
        }

        // Interleave a failing decode under "forge" to verify userInfo is cleaned up via defer.
        #expect(throws: EngineError.protocolViolation("unexpected face during forge", stderrTail: "")) {
            try decoder.decode(Data(#"{"protocol":1,"type":"face","face":{}}"#.utf8), command: "forge")
        }

        for line in forgeOkLines {
            switch try #require(try decoder.decode(line, command: "forge")) {
            case .progress: decodedProgress += 1
            case .result(let command, let summary, let report):
                #expect(command == "forge" && summary == nil && report != nil)
                decodedResults += 1
            default: Issue.record("Unexpected event during forge-ok")
            }
        }

        for line in forgeErrorLines {
            switch try #require(try decoder.decode(line, command: "forge")) {
            case .progress: decodedProgress += 1
            case .error: decodedErrors += 1
            default: Issue.record("Unexpected event during forge-error")
            }
        }

        // Switching back to "hello" after errors and forge events must still enforce "hello" rules cleanly.
        #expect(throws: EngineError.protocolViolation("unexpected progress during hello", stderrTail: "")) {
            try decoder.decode(
                Data(#"{"protocol":1,"type":"progress","stage":"scan","fraction":0.1}"#.utf8), command: "hello")
        }
        let helloResult = try decoder.decode(
            Data(#"{"protocol":1,"type":"result","command":"hello"}"#.utf8), command: "hello")
        #expect(helloResult == .result(command: "hello", summary: nil, report: nil))

        #expect(decodedFaces == 3)
        #expect(decodedProgress > 0)
        #expect(decodedFileErrors == 2)
        #expect(decodedResults == 2)
        #expect(decodedErrors == 1)
    }

    @Test func resolvesBundledHelperFirst() throws {
        let area = try TestArea()
        defer { area.remove() }
        let bundle = area.root.appendingPathComponent("Test.app")
        let first = bundle.appendingPathComponent(EngineLaunch.bundledHelperCandidates[0]).path
        let second = bundle.appendingPathComponent(EngineLaunch.bundledHelperCandidates[1]).path
        let python = area.root.appendingPathComponent("python").path
        for path in [first, second, python] { try fakeExecutable(at: path) }
        let environment = ["FP_ENGINE_PYTHON": python]
        let launch = try EngineLaunch.resolve(environment: environment, bundleURL: bundle)
        #expect(launch.executableURL.path == first && launch.source == .bundled)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: first)
        let fallback = try EngineLaunch.resolve(environment: environment, bundleURL: bundle)
        #expect(fallback.executableURL.path == second && fallback.source == .bundled)
    }

    @Test func fallsBackToFPEnginePython() throws {
        let area = try TestArea()
        defer { area.remove() }
        let python = area.root.appendingPathComponent("python").path
        try fakeExecutable(at: python)
        let value = try EngineLaunch.resolve(
            environment: ["FP_ENGINE_PYTHON": python], bundleURL: area.root.appendingPathComponent("Absent.app"))
        #expect(value.source == .environment && value.executableURL.path == python)
    }

    @Test func reportsHelperNotFound() throws {
        let area = try TestArea()
        defer { area.remove() }
        let bundle = area.root.appendingPathComponent("Test.app")
        let python = area.root.appendingPathComponent("python").path
        let paths =
            EngineLaunch.bundledHelperCandidates.map { bundle.appendingPathComponent($0).path } + [python]
        #expect(throws: EngineError.helperNotFound(searched: paths)) {
            try EngineLaunch.resolve(environment: ["FP_ENGINE_PYTHON": python], bundleURL: bundle)
        }
    }

    private func fakeExecutable(at path: String) throws {
        let url = URL(fileURLWithPath: path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("#!/bin/sh\nexit 0\n".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
    }

    @Test func fakeHelperMatchesProtocolExamples() throws {
        let area = try TestArea()
        defer { area.remove() }
        for (scenario, command, example) in [
            ("hello_ok", "hello", "hello"), ("scan_ok", "scan", "scan"), ("forge_ok", "forge", "forge-ok"),
            ("forge_error", "forge", "forge-error"),
        ] {
            let launch = area.configuration(scenario).launch
            let process = Process(), output = Pipe(), input = Pipe()
            process.executableURL = launch.executableURL
            process.arguments = launch.arguments + [command]
            process.environment = ProcessInfo.processInfo.environment.merging(launch.environment) { _, new in new }
            process.standardInput = input
            process.standardOutput = output
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: Data("{}".utf8))
            try input.fileHandleForWriting.close()
            let bytes = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            #expect(bytes == (try RepoPaths.example(example)))
        }
    }
}
