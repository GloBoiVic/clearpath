import Foundation
import XCTest

/// Temporary: names a test that hangs and where, then ends the run.
final class HangWatchdog: NSObject, XCTestObservation, @unchecked Sendable {
    static let shared = HangWatchdog()
    private let lock = NSLock()
    private var current: (name: String, since: Date)?

    static let start: Void = {
        XCTestObservationCenter.shared.addTestObserver(shared)
        Thread.detachNewThread {
            while true {
                Thread.sleep(forTimeInterval: 2)
                guard let (name, since) = shared.lock.withLock({ shared.current }), -since.timeIntervalSinceNow > 60 else { continue }
                let sample = Process()
                sample.executableURL = URL(fileURLWithPath: "/usr/bin/sample")
                sample.arguments = ["\(getpid())", "2", "-mayDie", "-file", "/tmp/hang.txt"]
                try? sample.run()
                sample.waitUntilExit()
                let text = (try? String(contentsOfFile: "/tmp/hang.txt", encoding: .utf8)) ?? "no sample"
                let lines = text.split(separator: "\n").prefix(260).joined(separator: "\n")
                FileHandle.standardError.write(Data("HANG in \(name)\n\(lines)\n".utf8))
                exit(3)
            }
        }
    }()

    func testCaseWillStart(_ testCase: XCTestCase) { lock.withLock { current = (testCase.name, Date()) } }
    func testCaseDidFinish(_ testCase: XCTestCase) { lock.withLock { current = nil } }
}
