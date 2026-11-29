import Carbon
import Foundation

/// One compiled AppleScript per browser, whose handlers are called with parameters as Apple Event
/// descriptors. Page URLs are only ever parameters, never part of the script source.
///
/// NSAppleScript must stay on one thread: create and use it only on `AppleEventWorker`.
final class BrowserScript {
    private let script: NSAppleScript

    init(source: String) throws {
        guard let script = NSAppleScript(source: source) else {
            throw ScriptFailure(number: -2700, message: "Script could not be created")
        }
        var error: NSDictionary?
        guard script.compileAndReturnError(&error) else { throw Self.failure(error) }
        self.script = script
    }

    func call(_ handler: String, _ parameters: [NSAppleEventDescriptor] = []) throws -> NSAppleEventDescriptor {
        let event = NSAppleEventDescriptor(
            eventClass: AEEventClass(kASAppleScriptSuite),
            eventID: AEEventID(kASSubroutineEvent),
            targetDescriptor: .currentProcess(),
            returnID: AEReturnID(kAutoGenerateReturnID),
            transactionID: AETransactionID(kAnyTransactionID)
        )
        // AppleScript stores handler names in lower case.
        event.setDescriptor(NSAppleEventDescriptor(string: handler.lowercased()), forKeyword: AEKeyword(keyASSubroutineName))
        let list = NSAppleEventDescriptor.list()
        for (offset, parameter) in parameters.enumerated() { list.insert(parameter, at: offset + 1) }
        event.setDescriptor(list, forKeyword: AEKeyword(keyDirectObject))
        var error: NSDictionary?
        let result = script.executeAppleEvent(event, error: &error)
        if let error { throw Self.failure(error) }
        return result
    }

    private static func failure(_ error: NSDictionary?) -> ScriptFailure {
        let number = (error?[NSAppleScript.errorNumber] as? Int) ?? -2700
        let message = (error?[NSAppleScript.errorBriefMessage] as? String)
            ?? (error?[NSAppleScript.errorMessage] as? String) ?? "AppleScript error"
        return ScriptFailure(number: number, message: message)
    }
}

/// Runs every Apple Event on one long-lived thread, one at a time. Concurrent Apple Events to
/// browsers can deadlock, and NSAppleScript is not safe to share across threads.
final class AppleEventWorker: Thread {
    private let condition = NSCondition()
    private var jobs: [() -> Void] = []

    override init() {
        super.init()
        name = "Clearpath Apple Events"
        qualityOfService = .userInitiated
    }

    func enqueue(_ job: @escaping () -> Void) {
        condition.lock()
        jobs.append(job)
        condition.signal()
        condition.unlock()
    }

    override func main() {
        while true {
            condition.lock()
            while jobs.isEmpty { condition.wait() }
            let job = jobs.removeFirst()
            condition.unlock()
            autoreleasepool { job() }
        }
    }
}
