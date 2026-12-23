import Foundation

// What the ledger shows of a day's trace. Pure: events in, rows out.

/// An hour of work on one line, for the whole day's contact sheet.
struct AmbientTraceHour: Identifiable, Equatable {
    var start: Date
    /// `Office`, `Xcode 41m`, `Safari 9m`.
    var parts: [String]

    var id: String { "trace-\(Int(start.timeIntervalSince1970))" }
}

enum AmbientTraceLedger {
    /// What reaches into a day, earliest first.
    static func events(on day: Date, in events: [AmbientTraceEvent], calendar: Calendar) -> [AmbientTraceEvent] {
        guard let span = calendar.dateInterval(of: .day, for: day) else { return [] }
        let (from, to) = (span.start.timeIntervalSince1970, span.end.timeIntervalSince1970)
        return events.filter { $0.start < to && ($0.end ?? .infinity) >= from && ($0.kind == .place || $0.start >= from) }
    }

    static func hours(_ events: [AmbientTraceEvent], now: Date = Date(), calendar: Calendar) -> [AmbientTraceHour] {
        var starts: Set<Date> = []
        for event in events where event.work != nil {
            var hour = calendar.dateInterval(of: .hour, for: Date(timeIntervalSince1970: event.start))
            while let current = hour, current.start.timeIntervalSince1970 < event.end ?? now.timeIntervalSince1970 {
                starts.insert(current.start)
                hour = calendar.dateInterval(of: .hour, for: current.end)
            }
        }
        return starts.sorted().compactMap { start in
            let from = start.timeIntervalSince1970
            guard let line = AmbientTraceCoalescer.summary(from: from, to: from + 3_600, in: events) else { return nil }
            return AmbientTraceHour(start: start, parts: line.components(separatedBy: " · "))
        }
    }

    /// `Xcode`, `Dictation`, `Snap`.
    static func title(_ event: AmbientTraceEvent) -> String {
        if let work = event.work { return work.app }
        switch event.device?.type {
        case .snap: return "Snap"
        case .scan: return "Scan"
        case .dictation: return "Dictation"
        case .episode: return "Ambient moment"
        case .meeting: return "Meeting"
        case nil: return event.place?.label ?? ""
        }
    }

    /// `MediaViewer.swift`, `github.com`, `57 words`.
    static func detail(_ event: AmbientTraceEvent) -> String {
        if let work = event.work { return work.title ?? work.host ?? work.topic ?? "" }
        guard let device = event.device else { return "" }
        if let words = device.words, words > 0 { return "\(words) word\(words == 1 ? "" : "s")" }
        if let count = device.count, count > 1 { return "\(count)" }
        return ""
    }

    static func symbol(_ event: AmbientTraceEvent) -> String {
        switch event.device?.type {
        case .snap: return "camera"
        case .scan: return "doc.viewfinder"
        case .dictation: return "text.bubble"
        case .episode: return "waveform"
        case .meeting: return "person.2"
        case nil: return event.kind == .place ? "mappin.and.ellipse" : "macwindow"
        }
    }

    static func symbol(_ device: AmbientTraceEvent.DeviceClass) -> String {
        switch device {
        case .mac: return "desktopcomputer"
        case .macPortable: return "laptopcomputer"
        case .iphone: return "iphone"
        case .ipad: return "ipad"
        }
    }
}
