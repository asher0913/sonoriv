#if !ACOUPLET_PUBLIC_APIS_ONLY
import Foundation

/// A sample rate that Apple Music reported for one of its audio queues.
struct AppleMusicRateReport: Equatable, Sendable {
    let rate: Int
    /// Identifies the Core Media audio queue, when the log names it.
    let queue: String?
    /// Seconds until this queue starts rendering. Music prepares the next track of a gapless queue long before it
    /// plays, so a report with a lead of several seconds describes the next track, not the current one.
    let lead: Double
}

/// Decides when a reported Apple Music rate applies to what is audible.
struct AppleMusicRateSchedule: Equatable, Sendable {
    struct Pending: Equatable, Sendable {
        let queue: String?
        let rate: Int
        let due: Double
        let received: Double
    }

    enum Action: Equatable, Sendable {
        case apply(Int)
        case schedule(Int, after: Double)
    }

    /// A queue that starts within this many seconds is treated as the one that is playing.
    static let currentQueueLead = 1.0
    /// How far from the scheduled start a track change can be and still belong to the pending queue.
    static let trackChangeTolerance = 5.0
    /// Music prepares the following queue right after a new track starts, so a queue reported this soon before a
    /// track change notification belongs to the new track.
    static let preparedQueueSettle = 2.0

    private(set) var pending: Pending?

    mutating func receive(_ report: AppleMusicRateReport, at now: Double) -> Action {
        if report.lead > Self.currentQueueLead {
            pending = Pending(queue: report.queue, rate: report.rate, due: now + report.lead, received: now)
            return .schedule(report.rate, after: report.lead)
        }
        // The prepared queue started on its own, so its scheduled switch is done.
        if let pending, pending.queue != nil, pending.queue == report.queue { self.pending = nil }
        return .apply(report.rate)
    }

    /// Returns the rate to apply when the scheduled start time arrives.
    mutating func fire(at now: Double) -> Int? {
        guard let pending, now >= pending.due - 0.05 else { return nil }
        self.pending = nil
        return pending.rate
    }

    /// Returns the rate to apply when Music reports a new track before the scheduled time is reached.
    mutating func trackChanged(at now: Double) -> Int? {
        guard let pending else { return nil }
        if abs(pending.due - now) <= Self.trackChangeTolerance {
            self.pending = nil
            return pending.rate
        }
        // Skipping to another track discards the queue Music prepared for the track that followed the old one.
        if now - pending.received > Self.preparedQueueSettle { self.pending = nil }
        return nil
    }

    mutating func cancel() {
        pending = nil
    }
}

@MainActor
final class LDACAppleMusicRateMonitor {
    private var process: Process?
    private var output: FileHandle?
    private var pending = Data()
    private var enabled = false
    private var restartTask: Task<Void, Never>?
    private var consecutiveFailures = 0
    private var startedAt: ContinuousClock.Instant?
    private var schedule = AppleMusicRateSchedule()
    private var scheduledTask: Task<Void, Never>?
    private var playerObservation: NSObjectProtocol?
    private var lastTrackIdentity: String?
    private var seesQueueStarts = false
    private let receive: (Int?) -> Void

    init(receive: @escaping (Int?) -> Void) {
        self.receive = receive
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != self.enabled else { return }
        self.enabled = enabled
        if enabled {
            consecutiveFailures = 0
            observePlayer()
            start()
        } else {
            restartTask?.cancel()
            restartTask = nil
            cancelScheduledRate()
            if let playerObservation { DistributedNotificationCenter.default().removeObserver(playerObservation) }
            playerObservation = nil
            lastTrackIdentity = nil
            seesQueueStarts = false
            stop()
            receive(nil)
        }
    }

    private func start() {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/LDACLogObserver")
        process.arguments = ["stream", "--style", "ndjson", "--level", "debug", "--predicate",
                             #"process == "Music" AND (eventMessage CONTAINS[c] "activeFormat:" OR eventMessage CONTAINS "srcASBD->mSampleRate ")"#]
        process.standardInput = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let output = pipe.fileHandleForReading
        output.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil }
            DispatchQueue.main.async { self?.consume(data, from: handle) }
        }
        self.process = process
        self.output = output
        startedAt = .now
        do {
            try process.run()
        } catch {
            ended()
        }
    }

    private func consume(_ data: Data, from handle: FileHandle) {
        guard handle === output else { return }
        if data.isEmpty {
            ended()
            return
        }
        pending.append(data)
        while let end = pending.firstIndex(of: 0x0A) {
            if let event = try? JSONDecoder().decode(LogEvent.self, from: pending.prefix(upTo: end)),
               let report = Self.report(in: event.eventMessage) {
                // Music also logs the format of the next item when it preloads it, well before that item plays.
                // Once Core Media's queue starts are visible they say exactly when each rate becomes audible, so the
                // format log is only a fallback.
                let isQueueStart = event.eventMessage.range(of: "activeFormat:", options: .caseInsensitive) == nil
                if isQueueStart { seesQueueStarts = true }
                if isQueueStart || !seesQueueStarts { accept(report) }
            }
            pending.removeSubrange(...end)
        }
        if pending.count > 65_536 { pending.removeAll() }
    }

    private func accept(_ report: AppleMusicRateReport) {
        switch schedule.receive(report, at: Self.now) {
        case let .apply(rate):
            if schedule.pending == nil { cancelScheduledTask() }
            receive(rate)
        case let .schedule(_, after: delay):
            cancelScheduledTask()
            scheduledTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self else { return }
                self.scheduledTask = nil
                if let rate = self.schedule.fire(at: Self.now) { self.receive(rate) }
            }
        }
    }

    private func observePlayer() {
        guard playerObservation == nil else { return }
        playerObservation = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.Music.playerInfo"), object: nil, queue: .main) { [weak self] notification in
            let state = notification.userInfo?["Player State"] as? String
            let identity = (notification.userInfo?["PersistentID"]).map { "\($0)" }
                ?? (notification.userInfo?["Name"] as? String)
            MainActor.assumeIsolated { self?.playerChanged(state: state, track: identity) }
        }
    }

    private func playerChanged(state: String?, track: String?) {
        guard enabled else { return }
        // Music prepares the next track again when playback resumes, so a pause invalidates the scheduled switch.
        guard state == "Playing" else {
            cancelScheduledRate()
            return
        }
        defer { lastTrackIdentity = track }
        guard let track, let previous = lastTrackIdentity, track != previous else { return }
        let rate = schedule.trackChanged(at: Self.now)
        if schedule.pending == nil { cancelScheduledTask() }
        if let rate { receive(rate) }
    }

    private func cancelScheduledRate() {
        schedule.cancel()
        cancelScheduledTask()
    }

    private func cancelScheduledTask() {
        scheduledTask?.cancel()
        scheduledTask = nil
    }

    private func ended() {
        if let startedAt, ContinuousClock.now - startedAt > .seconds(10) { consecutiveFailures = 0 }
        stop()
        guard enabled, consecutiveFailures < 3 else { return }
        consecutiveFailures += 1
        restartTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.start()
        }
    }

    private func stop() {
        output?.readabilityHandler = nil
        output = nil
        if let process, process.isRunning { process.terminate() }
        process = nil
        pending.removeAll()
    }

    private struct LogEvent: Decodable {
        let eventMessage: String
    }

    private static var now: Double {
        Double(clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) / 1_000_000_000
    }

    nonisolated static func sampleRate(in message: String) -> Int? {
        report(in: message)?.rate
    }

    nonisolated static func report(in message: String) -> AppleMusicRateReport? {
        let knownRates = [44100, 48000, 88200, 96000, 176400, 192000]
        guard let marker = message.range(of: "activeFormat:", options: .caseInsensitive) else {
            // Core Media reports each audio queue's source format when it starts or resumes. Music also starts the
            // queue for the next track ahead of time; its negative sample time says how long until it plays.
            guard message.contains("subaq_performStartupSync:"),
                  let range = message.range(of: "srcASBD->mSampleRate "),
                  let rate = Int(message[range.upperBound...].prefix(while: { $0.isASCII && $0.isNumber })),
                  knownRates.contains(rate) else { return nil }
            var lead = 0.0
            if let time = message.range(of: #"mSampleTime -?[0-9]+ \((-?[0-9]+(?:\.[0-9]+)?) seconds\)"#, options: .regularExpression),
               let number = message[time].range(of: #"\(-?[0-9]+(?:\.[0-9]+)?"#, options: .regularExpression),
               let seconds = Double(message[number].dropFirst()), seconds.isFinite {
                lead = max(0, -seconds)
            }
            let queue = message.range(of: #"subaq_performStartupSync: \[[^\]]+\]"#, options: .regularExpression).map {
                String(message[$0].drop(while: { $0 != "[" }))
            }
            return AppleMusicRateReport(rate: rate, queue: queue, lead: lead)
        }
        let format = message[marker.upperBound...].lowercased()
        // The ALAC group ID gives the exact rate even when the log rounds 44.1 to 44 kHz.
        if let group = format.range(of: #"\bgroupid:\s*audio-alac-[^;\s]+"#, options: .regularExpression),
           let rate = format[group].split(separator: "-").compactMap({ Int($0) }).first(where: knownRates.contains) {
            return AppleMusicRateReport(rate: rate, queue: nil, lead: 0)
        }
        guard let field = format.range(of: #"\bsamplerate:\s*[0-9]+(?:\.[0-9]+)?\s*k?hz\b"#, options: .regularExpression),
              let number = format[field].range(of: #"[0-9]+(?:\.[0-9]+)?"#, options: .regularExpression),
              let value = Double(format[number]), value <= 192_000 else { return nil }
        let hz = format[field].hasSuffix("khz") ? Int((value * 1_000).rounded()) : Int(value.rounded())
        let rate: Int? = switch hz {
        case 44000: 44100
        case 88000: 88200
        case 176000: 176400
        default: knownRates.contains(hz) ? hz : nil
        }
        return rate.map { AppleMusicRateReport(rate: $0, queue: nil, lead: 0) }
    }
}
#endif
