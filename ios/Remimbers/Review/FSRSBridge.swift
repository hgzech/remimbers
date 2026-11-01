import FirebaseFirestore
import Foundation
import JavaScriptCore

/// FSRS scheduling runs through the real `ts-fsrs` library (the same one
/// the web app uses), loaded into a JSContext, rather than a hand-ported
/// Swift reimplementation. The review log is the one piece of data in this
/// app that can't be rebuilt (DESIGN.md), so this trades an unusual
/// dependency for byte-identical scheduling instead of a second
/// implementation that could silently drift from the web app's.
final class FSRSBridge {
    static let shared = FSRSBridge()

    private let context: JSContext

    private init() {
        context = JSContext()
        context.exceptionHandler = { _, exception in
            NSLog("[FSRSBridge] JS exception: %@", exception?.toString() ?? "unknown")
        }
        for resource in ["ts-fsrs.umd", "RemimbersFSRSBridge"] {
            guard let url = Bundle.main.url(forResource: resource, withExtension: "js"),
                  let source = try? String(contentsOf: url, encoding: .utf8)
            else {
                fatalError("Missing bundled resource \(resource).js")
            }
            context.evaluateScript(source)
        }
    }

    struct SchedulingState {
        var due: Date
        var stability: Double
        var difficulty: Double
        var scheduledDays: Double
        var learningSteps: Int
        var reps: Int
        var lapses: Int
        var state: Int
    }

    struct ReviewLog {
        var state: Int
        var due: Date
        var stability: Double
        var difficulty: Double
        var scheduledDays: Double
        var learningSteps: Int
        var elapsedDays: Double
        var lastElapsedDays: Double
    }

    /// Mirrors `scheduler.next(card, now, rating)` in src/lib/review.ts.
    func next(card: Flashcard, now: Date, rating: Int) -> (after: SchedulingState, log: ReviewLog)? {
        let cardDict: [String: Any?] = [
            "due": card.due.dateValue().timeIntervalSince1970 * 1000,
            "stability": card.stability,
            "difficulty": card.difficulty,
            "scheduled_days": card.scheduled_days,
            "learning_steps": card.learning_steps,
            "reps": card.reps,
            "lapses": card.lapses,
            "state": card.state,
            "last_review": card.last_review.map { $0.dateValue().timeIntervalSince1970 * 1000 },
        ]
        guard let cardData = try? JSONSerialization.data(withJSONObject: cardDict.compactMapValues { $0 }),
              let cardJSON = String(data: cardData, encoding: .utf8),
              let fn = context.objectForKeyedSubscript("__remimbersNext"),
              let resultValue = fn.call(withArguments: [cardJSON, now.timeIntervalSince1970 * 1000, rating]),
              let resultString = resultValue.toString(),
              let resultData = resultString.data(using: .utf8),
              let result = try? JSONSerialization.jsonObject(with: resultData) as? [String: Any],
              let afterDict = result["after"] as? [String: Any],
              let logDict = result["log"] as? [String: Any]
        else { return nil }

        func date(_ ms: Any?) -> Date { Date(timeIntervalSince1970: (ms as? Double ?? 0) / 1000) }

        let after = SchedulingState(
            due: date(afterDict["due"]),
            stability: afterDict["stability"] as? Double ?? 0,
            difficulty: afterDict["difficulty"] as? Double ?? 0,
            scheduledDays: afterDict["scheduled_days"] as? Double ?? 0,
            learningSteps: afterDict["learning_steps"] as? Int ?? 0,
            reps: afterDict["reps"] as? Int ?? 0,
            lapses: afterDict["lapses"] as? Int ?? 0,
            state: afterDict["state"] as? Int ?? 0
        )
        let log = ReviewLog(
            state: logDict["state"] as? Int ?? 0,
            due: date(logDict["due"]),
            stability: logDict["stability"] as? Double ?? 0,
            difficulty: logDict["difficulty"] as? Double ?? 0,
            scheduledDays: logDict["scheduled_days"] as? Double ?? 0,
            learningSteps: logDict["learning_steps"] as? Int ?? 0,
            elapsedDays: logDict["elapsed_days"] as? Double ?? 0,
            lastElapsedDays: logDict["last_elapsed_days"] as? Double ?? 0
        )
        return (after, log)
    }

    /// Mirrors the button-preview use of `scheduler.repeat` in Review.tsx:
    /// the due date each rating would produce, without applying anything.
    func preview(card: Flashcard, now: Date) -> [Rating: Date] {
        let cardDict: [String: Any?] = [
            "due": card.due.dateValue().timeIntervalSince1970 * 1000,
            "stability": card.stability,
            "difficulty": card.difficulty,
            "scheduled_days": card.scheduled_days,
            "learning_steps": card.learning_steps,
            "reps": card.reps,
            "lapses": card.lapses,
            "state": card.state,
            "last_review": card.last_review.map { $0.dateValue().timeIntervalSince1970 * 1000 },
        ]
        guard let cardData = try? JSONSerialization.data(withJSONObject: cardDict.compactMapValues { $0 }),
              let cardJSON = String(data: cardData, encoding: .utf8),
              let fn = context.objectForKeyedSubscript("__remimbersPreview"),
              let resultValue = fn.call(withArguments: [cardJSON, now.timeIntervalSince1970 * 1000]),
              let resultString = resultValue.toString(),
              let resultData = resultString.data(using: .utf8),
              let result = try? JSONSerialization.jsonObject(with: resultData) as? [String: Double]
        else { return [:] }

        var out: [Rating: Date] = [:]
        for rating in Rating.allCases {
            if let ms = result[String(rating.rawValue)] {
                out[rating] = Date(timeIntervalSince1970: ms / 1000)
            }
        }
        return out
    }

    /// Mirrors `schedulerSnapshot()` in src/lib/fsrs.ts.
    func schedulerSnapshot() -> [String: Any] {
        guard let fn = context.objectForKeyedSubscript("__remimbersSchedulerSnapshot"),
              let value = fn.call(withArguments: []),
              let string = value.toString(),
              let data = string.data(using: .utf8),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [:] }
        return dict
    }

    /// Mirrors SESSION_HORIZON_MS in src/lib/fsrs.ts.
    lazy var sessionHorizonMs: Double = {
        guard let fn = context.objectForKeyedSubscript("__remimbersSessionHorizonMs"),
              let value = fn.call(withArguments: [])
        else { return 20 * 60_000 }
        return value.toDouble()
    }()
}
