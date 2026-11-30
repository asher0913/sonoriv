#if !ACOUPLET_PUBLIC_APIS_ONLY
import Foundation

@MainActor
final class LDACAppleMusicRateMonitor {
    private var process: Process?
    private var output: FileHandle?
    private var pending = Data()
    private var enabled = false
    private var restartTask: Task<Void, Never>?
    private var consecutiveFailures = 0
    private var startedAt: ContinuousClock.Instant?
    private let receive: (Int?) -> Void

    init(receive: @escaping (Int?) -> Void) {
        self.receive = receive
    }

    func setEnabled(_ enabled: Bool) {
        guard enabled != self.enabled else { return }
        self.enabled = enabled
        if enabled {
            consecutiveFailures = 0
            start()
        } else {
            restartTask?.cancel()
            restartTask = nil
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
               let rate = Self.sampleRate(in: event.eventMessage) {
                receive(rate)
            }
            pending.removeSubrange(...end)
        }
        if pending.count > 65_536 { pending.removeAll() }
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

    nonisolated static func sampleRate(in message: String) -> Int? {
        let knownRates = [44100, 48000, 88200, 96000, 176400, 192000]
        guard let marker = message.range(of: "activeFormat:", options: .caseInsensitive) else {
            // Core Media also reports the source audio queue format when it starts or resumes.
            guard message.contains("subaq_performStartupSync:"),
                  let range = message.range(of: "srcASBD->mSampleRate "),
                  let rate = Int(message[range.upperBound...].prefix(while: { $0.isASCII && $0.isNumber })),
                  knownRates.contains(rate) else { return nil }
            return rate
        }
        let format = message[marker.upperBound...].lowercased()
        // The ALAC group ID gives the exact rate even when the log rounds 44.1 to 44 kHz.
        if let group = format.range(of: #"\bgroupid:\s*audio-alac-[^;\s]+"#, options: .regularExpression),
           let rate = format[group].split(separator: "-").compactMap({ Int($0) }).first(where: knownRates.contains) {
            return rate
        }
        guard let field = format.range(of: #"\bsamplerate:\s*[0-9]+(?:\.[0-9]+)?\s*k?hz\b"#, options: .regularExpression),
              let number = format[field].range(of: #"[0-9]+(?:\.[0-9]+)?"#, options: .regularExpression),
              let value = Double(format[number]), value <= 192_000 else { return nil }
        let hz = format[field].hasSuffix("khz") ? Int((value * 1_000).rounded()) : Int(value.rounded())
        switch hz {
        case 44000: return 44100
        case 88000: return 88200
        case 176000: return 176400
        default: return knownRates.contains(hz) ? hz : nil
        }
    }
}
#endif
