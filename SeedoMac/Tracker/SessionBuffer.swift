// Seedo/Tracker/SessionBuffer.swift
import Foundation

final class SessionBuffer {
    private let queue = DispatchQueue(label: "tech.seedo.SessionBuffer", qos: .utility)
    private var _currentEvent: Event?
    private var _pending: [Event] = []
    private let flushHandler: ([Event]) -> Void

    var currentEvent: Event? { queue.sync { _currentEvent } }
    var pendingCount: Int    { queue.sync { _pending.count } }

    init(flushHandler: @escaping ([Event]) -> Void) {
        self.flushHandler = flushHandler
    }

    func process(app: String, title: String, url: String, bundleId: String, nowMs: Int64) {
        var batchToFlush: [Event]? = nil
        queue.sync {
            let currentURL = _currentEvent?.url ?? ""
            let sameSession = _currentEvent.map {
                $0.appOrDomain == app && $0.title == title && currentURL == url
            } ?? false

            if sameSession {
                let prevEnd = _currentEvent?.endTs ?? nowMs
                _currentEvent?.endTs = max(prevEnd, nowMs)
            } else {
                if var finished = _currentEvent {
                    // Extend the previous event up to the switch timestamp if continuous
                    // (<= 5s gap), so app switching doesn't lose 1s per transition.
                    if nowMs > finished.endTs && (nowMs - finished.endTs) <= 5_000 {
                        finished.endTs = nowMs
                    }
                    _pending.append(finished)
                }
                var newEvent = Event(startTs: nowMs, endTs: nowMs, appOrDomain: app,
                                     bundleId: bundleId.isEmpty ? nil : bundleId, title: title)
                newEvent.url = url.isEmpty ? nil : url
                _currentEvent = newEvent
                if _pending.count >= 10 {
                    batchToFlush = _pending
                    _pending.removeAll()
                }
            }
        }
        // Call handler OUTSIDE the lock to avoid deadlock
        if let batch = batchToFlush {
            flushHandler(batch)
        }
    }

    /// Called every 30s and on app quit. Emits pending + current to flushHandler.
    func flushAll() {
        var toFlush: [Event] = []
        queue.sync {
            toFlush = _pending
            if let curr = _currentEvent { toFlush.append(curr) }
            _currentEvent = nil
            _pending.removeAll()
        }
        if !toFlush.isEmpty {
            flushHandler(toFlush)
        }
    }
}
