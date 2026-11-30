#if !ACOUPLET_PUBLIC_APIS_ONLY
import Darwin
import Foundation

struct LDACFormat: Equatable, Codable, Sendable {
    let sampleRateHz: Int
    let bitrateKbps: Int
    let channels: Int
    var sourceSampleRateHz: Int? = nil
}

enum LDACSampleRate: Int, CaseIterable, Codable, Sendable {
    case hz44100 = 44100
    case hz48000 = 48000
    case hz88200 = 88200
    case hz96000 = 96000

    var displayName: String { String(localized: "\((Double(rawValue) / 1_000).formatted()) kHz") }

    fileprivate var avdtpBit: UInt8 {
        switch self {
        case .hz44100: 0x20
        case .hz48000: 0x10
        case .hz88200: 0x08
        case .hz96000: 0x04
        }
    }
}

enum LDACQuality: String, CaseIterable, Codable, Sendable {
    case connection = "low"
    case balanced = "mid"
    case quality = "high"
    case adaptive = "auto"

    var displayName: String {
        switch self {
        case .connection: String(localized: "Connection")
        case .balanced: String(localized: "Balanced")
        case .quality: String(localized: "Quality")
        case .adaptive: String(localized: "Adaptive")
        }
    }

    var encoderMode: Int {
        switch self {
        case .connection, .adaptive: 2
        case .balanced: 1
        case .quality: 0
        }
    }
}

enum LDACPlaybackSource: String, Codable, Sendable {
    case manual
    case appleMusic = "music"
    case spotify
}

struct LDACPlaybackPreferences: Codable, Equatable, Sendable {
    var source: LDACPlaybackSource = .manual
    var exclusive = false

    func configuration(from manual: LDACConfiguration, appleMusicRate: Int?) -> LDACConfiguration {
        var configuration = manual
        switch source {
        case .manual: break
        case .appleMusic:
            if let appleMusicRate {
                let target = appleMusicRate > 96000 ? appleMusicRate / 2 : appleMusicRate
                if let rate = LDACSampleRate(rawValue: target) { configuration.sampleRate = rate }
            }
        case .spotify:
            configuration.sampleRate = .hz44100
        }
        configuration.exclusiveSource = exclusive && source != .manual ? source : nil
        return configuration
    }
}

struct LDACConfiguration: Equatable, Codable, Sendable {
    var sampleRate: LDACSampleRate = .hz48000
    var quality: LDACQuality = .connection
    var exclusiveSource: LDACPlaybackSource? = nil

    var bitrateKbps: Int {
        let high = sampleRate.rawValue.isMultiple(of: 44100) ? 909 : 990
        switch quality {
        case .connection, .adaptive: return high / 3
        case .balanced: return high * 2 / 3
        case .quality: return high
        }
    }

    var format: LDACFormat { LDACFormat(sampleRateHz: sampleRate.rawValue, bitrateKbps: bitrateKbps, channels: 2) }
    var qualityDisplayName: String { quality == .adaptive ? quality.displayName : String(localized: "\(quality.displayName) · \(bitrateKbps) kb/s") }
    var helperArguments: [String] { ["--sample-rate", String(sampleRate.rawValue), "--quality", quality.rawValue] }
}

enum LDACState: Equatable, Sendable {
    case off
    case requested
    case connecting
    case waitingForDevice
    case waitingForMac
    case active(LDACFormat)
    case stopping
    case failed(String)
}

enum LDACAudioCaptureAccess: Equatable, Codable, Sendable {
    case unchecked
    case checking
    case ready
    case permissionRequired

    static var permissionGuidance: String {
        String(localized: "Allow system audio recording for Acouplet and Acouplet Audio in System Settings, then retry LDAC.")
    }
}

struct LDACPriorityControl: Sendable {
    struct State: Sendable {
        let phase: String
        let error: String?
        var prioritySent: Bool? = nil
        var targetPublicationSeen: Bool? = nil
        var targetPublicationWithdrawn: Bool? = nil
        var lastTargetDeviceType: Int64? = nil

        var diagnosticDescription: String {
            "phase=\(phase); priority-sent=\(prioritySent.map { String($0) } ?? "unknown"); seen=\(targetPublicationSeen.map { String($0) } ?? "unknown"); withdrawn=\(targetPublicationWithdrawn.map { String($0) } ?? "unknown"); type=\(lastTargetDeviceType.map { "0x" + String($0, radix: 16) } ?? "unknown"); error=\(error ?? "none")"
        }
    }

    let request: @Sendable (Bool, Bool) throws -> Void
    let state: @Sendable () throws -> State
}

struct LDACPriorityCleanupError: LocalizedError, Sendable {
    let message: String
    var diagnostic: LDACNativeSession.Diagnostic? = nil
    var errorDescription: String? { message }
}

struct LDACNativeClockControl: Sendable {
    let change: @MainActor @Sendable (LDACSampleRate, LDACSampleRate, DispatchTime) async throws -> Bool
}

final class LDACNativeSession: @unchecked Sendable {
    private enum PriorityPhase {
        case unused, configuring, configured, stopping, uncertain, removing, removed
    }

    private enum ClockApplication {
        case queued(UUID), applying, settled(Result<Bool, Error>), skipped
    }

    private struct RateChange {
        enum Phase: Equatable {
            case freezing, draining(UInt64), drained(UInt64), selecting, awaitingClock
            case preparing, capturePreparing, capturePrepared, retiringCandidate, candidateRetired
            case rollingBackPeer, recoveringStartedPeer, starting, prefilling, sending
        }

        let requested: LDACConfiguration
        var phase = Phase.freezing
        var selected: LDACConfiguration
        var awaitingPeerSelection = false
        var mediaRate: LDACSampleRate?
        var peerSuspended = false
        var captureResumed = false
        var captureFormatWitness = false
        var pcmReady = false
        var sourceClock: LDACSampleRate?
        var clockRequest: LDACSampleRate?
        var refusedClock: LDACSampleRate?
        var peerRolledBack = false
        var reusingCapture = false

        init(_ configuration: LDACConfiguration, sourceClock: LDACSampleRate? = nil) {
            requested = configuration
            selected = configuration
            self.sourceClock = sourceClock
        }
    }

    struct Helpers: Sendable {
        let signaling: URL
        let media: URL
        let capture: URL
        let connection: URL

        init(bundle: Bundle) {
            let directory = bundle.bundleURL.appendingPathComponent("Contents/Helpers")
            signaling = directory.appendingPathComponent("LDACSignaling")
            media = directory.appendingPathComponent("LDACMediaTransport")
            capture = directory.appendingPathComponent("Acouplet Audio.app/Contents/MacOS/AcoupletAudio")
            connection = directory.appendingPathComponent("SonyAudioConnection")
        }

        var isAvailable: Bool {
            [signaling, media, capture, connection].allSatisfy { FileManager.default.isExecutableFile(atPath: $0.path) }
        }
    }

    enum Event: Codable, Sendable {
        case connecting
        case diagnostic(Diagnostic)
        case handoffReady
        case ownedMediaReady
        case active(LDACFormat)
        case warmHeld
        case warmCaptureReady(UUID)
        case warmResumed(LDACFormat)
        case formatChanged(LDACFormat)
        case sampleRateChangeRejected(requested: LDACSampleRate, active: LDACSampleRate)
        case sampleRateChangeDeferred(requested: LDACConfiguration, active: LDACSampleRate)
        case gainApplied(Double)
        case audioCaptureAccess(LDACAudioCaptureAccess)
        case failed(String)
        case connectionLost(String)
        case finished(Completion)
    }

    enum CapturePermissionMode { case check, checkOnly, verified }

    struct Diagnostic: Codable, Sendable {
        let stage: String
        let detail: String
        let isFailure: Bool

        init(stage: String, detail: String, isFailure: Bool = false) {
            self.stage = String(decoding: stage.utf8.prefix(60), as: UTF8.self)
            self.detail = String(decoding: detail.utf8.prefix(250), as: UTF8.self)
            self.isFailure = isFailure
        }
    }

    struct Completion: Codable, Sendable {
        let message: String?
        let canRetry: Bool
        let requiresAttention: Bool
        let targetDisconnected: Bool
        let waitForReconnect: Bool
        var captureAccess: LDACAudioCaptureAccess? = nil
    }

    let id: UUID
    private let address: String
    private let helpers: Helpers
    private let configuration: LDACConfiguration
    private let outputDeviceUID: String?
    private let outputSampleRate: LDACSampleRate?
    private let clock: LDACNativeClockControl?
    private let capturePermissionMode: CapturePermissionMode
    private let priority: LDACPriorityControl?
    private let receive: @MainActor @Sendable (Event) -> Void
    private let lock = NSLock()
    private var requestedStop = false
    private var recoveryRequested = false
    private var recoveryReason: String?
    private var pendingPriorityObservation: String?
    private var priorityObservation: String?
    private var priorityObservationDeadline = DispatchTime.distantFuture
    private var priorityRecoveryFailure: String?
    private var recoverableFailure = false
    private var hardFailure = false
    private var connectorSettled = false
    private let recoveryAttempt: Bool
    private let restoringOnly: Bool
    private var handoffAllowed = false
    private var handoffRequested = false
    private var restoreAudio = true
    private var requestedGain: Double?
    private enum WarmPhase { case parking, suspending, held, preparingPrefill, prefilling, awaitingStart, starting, startAccepted, resuming }
    private enum WarmCommand { case park, resume }
    private var warmPhase: WarmPhase?
    private var warmCommand: WarmCommand?
    private var warmDeadline = DispatchTime.distantFuture
    private var warmCapturePaused = false
    private var warmMediaReady = false
    private var warmGainLocked = false
    private var warmStartAuthorization: UUID?
    private var warmStartAllowed = false
    private var requestedConfiguration: LDACConfiguration?
    private var activeConfiguration: LDACConfiguration
    private var captureSelection: LDACPlaybackSource?
    private var sinkRateMask: UInt8?
    private var qualityChanged = false
    private var rateChange: RateChange?
    private var captureSourceRate: Int?
    private var captureEpochBytes: UInt64 = 0
    private var captureClockClosedBytes: UInt64?
    private var clockApplication: ClockApplication?
    private var gain: Double
    private var children: [String: LDACNativeChild] = [:]
    private var signalingGate = LDACChannelGate()
    private var mediaGate = LDACChannelGate()
    private var preflightReady = false
    private var preflightCompleted = false
    private var preflightStopSent = false
    private var preflightStopDeadline = DispatchTime.distantFuture
    private var signalingArmed: UInt64?
    private var mediaRequested = false
    private var ownerInputsClosed = false
    private var ownerTerminationSent = false
    private var ownerExitDeadline = DispatchTime.distantFuture
    private var shutdownChecked = false
    private var shutdownUnverified = false
    private var unverifiedAcquisitions: Set<String> = []
    private var connected = false
    private var connectorReady = false
    private var connectorHandle: Int?
    private var originalConnectionEnded = false
    private var connectorStopSent = false
    private var connectorTerminationSent = false
    private var connectorStopDeadline = DispatchTime.distantFuture
    private var connectorSettlementUnverified = false
    private var mediaPrepared = false
    private var preparedSent = false
    private var mediaReady: (cid: Int, mtu: Int)?
    private var readySent = false
    private var captureStartSent = false
    private var captureReady = false
    private var pcmReady = false
    private var startAccepted = false
    private var started = false
    private var priorityPhase = PriorityPhase.unused
    private var priorityDeadline = DispatchTime.distantFuture
    private var mediaStopDeadline = DispatchTime.distantFuture
    private var active = false
    private var mediaStopSent = false
    private var mediaStopReady = false
    private var captureStopSent = false
    private var captureDestroyed = false
    private var captureCancelledBeforeStream = false
    private var feedFinished = false
    private var signalingStopSent = false
    private var signalingStopConfirmed = false
    private var mediaCloseRequired = false
    private var mediaCloseSent = false
    private var waitingMediaClosed = false
    private var mediaClosedSent = false
    private var restoring = false
    private var restoreDisconnected = false
    private var targetUnavailableBeforeRestore = false
    private var nativeAudioRestored = false
    private var restoreDeadline = DispatchTime.distantFuture
    private var restoreTerminationSent = false
    private var failure: String?
    private var attentionFailure: String?
    private var publicFailureMessage: String?
    private var capturePermissionFailure: String?
    private var finalized = false
    private var deadline = DispatchTime.distantFuture
    private var captureStopDeadline = DispatchTime.distantFuture
    private var pcmRead: Int32 = -1
    private var pcmWrite: Int32 = -1
    private var rawURL: URL?
    private var log: FileHandle?
    private var diagnosticsLock: FileHandle?
    private var loggedBytes = 0
    private var diagnosticStage = "startup"
    private var lastSenderTiming: String?
    private var signalingTrace: [String] = []
    private var omittedSignalingTraceLines = 0
    private var signalingTraceReported = false

    init(id: UUID, address: String, helpers: Helpers, gain: Double, outputDeviceUID: String? = nil, outputSampleRate: LDACSampleRate? = nil, clock: LDACNativeClockControl? = nil,
         priority: LDACPriorityControl? = nil,
         configuration: LDACConfiguration = LDACConfiguration(), recoveryAttempt: Bool = false, restoringOnly: Bool = false,
         capturePermissionMode: CapturePermissionMode = .check,
         receive: @escaping @MainActor @Sendable (Event) -> Void) {
        self.id = id
        self.address = address
        self.helpers = helpers
        self.configuration = configuration
        activeConfiguration = configuration
        captureSelection = configuration.exclusiveSource
        self.recoveryAttempt = recoveryAttempt
        self.restoringOnly = restoringOnly
        self.outputDeviceUID = outputDeviceUID
        self.outputSampleRate = outputSampleRate
        self.clock = clock
        self.capturePermissionMode = capturePermissionMode
        self.priority = priority
        self.gain = gain
        self.receive = receive
    }

    func start() {
        DispatchQueue.global(qos: .userInitiated).async { self.run() }
    }

    func stop(restoreAudio: Bool = true) {
        lock.lock()
        requestedStop = true
        warmStartAuthorization = nil
        warmStartAllowed = false
        recoveryRequested = false
        recoveryReason = nil
        pendingPriorityObservation = nil
        self.restoreAudio = self.restoreAudio && restoreAudio
        lock.unlock()
    }

    func recoverConnection(reason: String) {
        lock.withLock {
            recoveryRequested = true
            recoveryReason = reason
        }
    }

    func verifyConnectionLoss(reason: String) {
        lock.withLock { pendingPriorityObservation = reason }
    }

    func allowHandoff() {
        lock.lock()
        handoffAllowed = true
        lock.unlock()
    }

    func updateConfiguration(_ configuration: LDACConfiguration) {
        lock.withLock { requestedConfiguration = configuration }
    }

    func updateGain(_ gain: Double) {
        lock.lock()
        if !warmGainLocked || gain == 0 { requestedGain = gain }
        lock.unlock()
    }

    func park() {
        lock.withLock {
            warmGainLocked = true
            requestedGain = nil
            warmCommand = .park
        }
    }
    func resumeParkedStream() { lock.withLock { warmCommand = .resume } }

    func allowParkedStart(_ authorization: UUID) {
        lock.withLock {
            if !requestedStop, warmStartAuthorization == authorization { warmStartAllowed = true }
        }
    }

    #if DEBUG
    func simulateStartedMediaShutdown(media: LDACNativeChild, capture: LDACNativeChild) {
        children["media"] = media
        children["capture"] = capture
        started = true
        stop()
    }

    func simulateDiagnosticHelperFailure(_ line: String, source: String = "probe", stopping: Bool = false,
                                         previousStage: String = "startup") {
        simulateDiagnosticHelperLines([line], source: source, stopping: stopping, previousStage: previousStage)
    }

    func simulateDiagnosticHelperLines(_ lines: [String], source: String = "probe", stopping: Bool = false,
                                      previousStage: String = "startup", logURL: URL? = nil) {
        diagnosticStage = previousStage
        if stopping { stop() }
        do {
            if let logURL { log = try FileHandle(forWritingTo: logURL) }
            for line in lines { try handle(source, line: line) }
        }
        catch { fail(error.localizedDescription) }
        finish()
        try? log?.close()
        log = nil
    }

    func simulateDiagnosticFailure(_ message: String) {
        diagnosticStage = "media readiness"
        fail(message)
        finish()
    }

    var simulatedMediaStopDeadline: DispatchTime { mediaStopDeadline }

    func advanceSimulatedShutdown(mediaDeadline: DispatchTime? = nil) {
        if let mediaDeadline { mediaStopDeadline = mediaDeadline }
        do { try advance() }
        catch { fail(error.localizedDescription) }
    }
    #endif

    private func emit(_ event: Event) {
        let receive = receive
        Task { @MainActor in receive(event) }
    }

    private func run() {
        defer {
            do {
                try log?.close()
                log = nil
                if let rawURL { try Self.completeDiagnostics(in: rawURL.deletingLastPathComponent(), releasing: diagnosticsLock) }
            } catch {}
            try? diagnosticsLock?.close()
            diagnosticsLock = nil
        }
        do {
            let sessions = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("LDAC Sessions")
            try FileManager.default.createDirectory(at: sessions, withIntermediateDirectories: true,
                                                   attributes: [.posixPermissions: 0o700])
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sessions.path)
            let directory = sessions.appendingPathComponent(id.uuidString)
            diagnosticsLock = try Self.beginDiagnostics(in: directory)
            rawURL = directory.appendingPathComponent("signaling.bin")
            let logURL = directory.appendingPathComponent("session.log")
            FileManager.default.createFile(atPath: logURL.path, contents: nil, attributes: [.posixPermissions: 0o600])
            log = try FileHandle(forWritingTo: logURL)
            if restoringOnly {
                shutdownChecked = true
                restoring = true
                try launch("restore", executable: helpers.connection, arguments: ["--address", address, "--restore"])
                restoreDeadline = DispatchTime.now() + 52
            } else if capturePermissionMode != .verified {
                try launch("preflight", executable: helpers.capture, arguments: ["--check-permission"] + captureDeviceArguments)
                deadline = DispatchTime.now() + 90
            }
        } catch {
            diagnose(error.localizedDescription, isFailure: true)
            record("START_FAILED \(error.localizedDescription)")
            let message = capturePermissionMode == .checkOnly
                ? String(localized: "System audio recording could not be checked. Try LDAC again.") : failureDescription
            emit(.finished(Completion(message: message, canRetry: false, requiresAttention: true,
                                      targetDisconnected: false, waitForReconnect: false)))
            return
        }
        while true {
            do {
                let names = Array(children.keys)
                var descriptors = names.compactMap { name -> pollfd? in
                    guard let child = children[name], !child.outputEnded else { return nil }
                    return pollfd(fd: child.output, events: Int16(POLLIN), revents: 0)
                }
                var readyOutputs = Set<Int32>()
                if !descriptors.isEmpty {
                    let result = poll(&descriptors, nfds_t(descriptors.count), 50)
                    if result < 0 && errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    if result > 0 { readyOutputs = Set(descriptors.filter { $0.revents != 0 }.map(\.fd)) }
                } else {
                    Thread.sleep(forTimeInterval: 0.05)
                }
                for name in names {
                    guard let child = children[name] else { continue }
                    if readyOutputs.contains(child.output) {
                        for line in try child.readLines() { try handle(name, line: line) }
                    }
                    child.reap()
                }
                try advance()
                if canRestore {
                    do { try beginRestore() }
                    catch {
                        fail("Ordinary Bluetooth audio restoration could not start: \(error.localizedDescription)", userMessage: String(localized: "Bluetooth audio could not be restored. Reconnect the headphones in Bluetooth settings."))
                        finish()
                    }
                }
                if finalized { return }
                if restoring && (children["restore"] == nil || children["restore"]?.finished == true) {
                    if let restore = children["restore"], restore.status != 0 || !nativeAudioRestored { fail("Ordinary Bluetooth audio could not be restored.", userMessage: String(localized: "Bluetooth audio could not be restored. Reconnect the headphones in Bluetooth settings.")) }
                    if !priorityRemovalFinished { continue }
                    finish()
                    return
                }
                if !restoring && children["disconnect"] == nil && children["connector"] == nil && children["probe"] == nil && shouldStop && children["preflight"]?.finished == true {
                    finish()
                    return
                }
            } catch {
                fail(error.localizedDescription)
            }
        }
    }

    private var captureDeviceArguments: [String] {
        ["--sample-rate", String(configuration.sampleRate.rawValue)] + (outputDeviceUID.map { ["--device-uid", $0] } ?? []) +
            (outputSampleRate.map { ["--device-rate", String($0.rawValue)] } ?? [])
    }

    private func capturedFormat(_ configuration: LDACConfiguration) -> LDACFormat {
        LDACFormat(sampleRateHz: configuration.sampleRate.rawValue, bitrateKbps: configuration.bitrateKbps,
                   channels: 2, sourceSampleRateHz: captureSourceRate)
    }

    private var warmHandoffInProgress: Bool { lock.withLock { warmGainLocked } }

    private var shouldStop: Bool {
        lock.lock()
        defer { lock.unlock() }
        return requestedStop || failure != nil
    }

    private func launch(_ name: String, executable: URL, arguments: [String], pcm: Int32? = nil) throws {
        diagnose("helper launch requested", stage: name)
        children[name] = try LDACNativeChild(executable: executable, arguments: arguments, inheritedPCM: pcm,
                                            blockStopSignals: name == "preflight" || name == "capture")
        record("LAUNCH \(name) \(arguments.joined(separator: " "))")
    }

    private func send(_ name: String, _ command: String) throws {
        guard let child = children[name], child.status == nil else { throw LDACSessionError("The \(name) audio helper exited before \(command).") }
        try child.send(command)
        record("COMMAND \(name) \(command)")
    }

    private func sendClosureAcknowledgment(_ name: String, _ command: String) throws -> Bool {
        if children[name]?.status != nil { return false }
        do {
            try send(name, command)
            return true
        } catch let error as POSIXError where error.code == .EPIPE {
            return false
        }
    }

    private func handle(_ source: String, line: String) throws {
        if source == "capture",
           let values = LDACChannelGate.captures("^PCM_CAPTURE_CLOCK_CLOSED cleanup=1 bytes=([0-9]+)$", line) {
            captureClockClosedBytes = UInt64(values[0])
        }
        let trace = source == "probe" ? Self.signalingTraceLines(line) : nil
        if let trace {
            for detail in trace { record("probe \(detail)") }
            signalingTrace.append(contentsOf: trace)
            if signalingTrace.count > 24 {
                omittedSignalingTraceLines += signalingTrace.count - 24
                signalingTrace.removeFirst(signalingTrace.count - 24)
            }
        }
        if source == "probe", !shouldStop,
           ["RESPONSE_FAILED ", "CONFIGURATION_VERIFICATION_FAILED", "UNMATCHED_RESPONSE_FRAMING_UNSUPPORTED",
            "PEER_COMMAND_FRAMING_UNSUPPORTED", "NEGOTIATION_FAILED "].contains(where: line.hasPrefix) {
            let lastResponse = signalingTrace.last { $0.hasPrefix("RESPONSE_REJECTED ") || $0.hasPrefix("RESPONSE_ACCEPTED ") }
            let cause = line.hasPrefix("NEGOTIATION_FAILED ") && lastResponse?.hasPrefix("RESPONSE_REJECTED ") == true
                ? lastResponse! : Self.helperFailureSummary(line)
            fail(cause, stage: "signaling")
        }
        if (source == "probe" || source == "media"), line.hasPrefix("NO_OPEN ") {
            diagnose(Self.helperFailureSummary(line), stage: source, isFailure: !shouldStop)
        }
        if (source == "probe" || source == "media"),
           line.hasPrefix("RAW_CHANNEL_OPEN ") || line.hasPrefix("RAW_CHANNEL_OPEN_OBSERVER ") {
            diagnose(Self.helperFailureSummary(line), stage: source)
        }
        if ["probe", "media", "preflight", "capture"].contains(source),
           ["NO_PLAYBACK ", "CONTROL_FAILED ", "PCM_FAILED ", "ENCODER_FAILED ", "AUDIO_PERMISSION_FAILED"].contains(where: line.hasPrefix) {
            diagnose(Self.helperFailureSummary(line), stage: source, isFailure: !shouldStop)
        }
        if trace == nil && !line.hasPrefix("SEND ") && !line.hasPrefix("DRAIN ") && !line.hasPrefix("RX ") {
            record("\(source) \(line)")
        }
        if source == "probe" || source == "media" {
            if line.contains("UNCONFIRMED") || line.contains("INDETERMINATE") || line.hasPrefix("OWNED_CALLBACKS_LOST ") {
                diagnose(Self.helperFailureSummary(line), stage: source, isFailure: !shouldStop)
                unverifiedAcquisitions.insert(source)
                fail("The \(source) helper could not confirm its owned Bluetooth channel state.", stage: source)
            }
            if source == "probe" { try signalingGate.owned(line) }
            else { try mediaGate.owned(line) }
            if let signalCID = signalingGate.cid, signalCID == mediaGate.cid {
                throw LDACSessionError("The signaling and media helpers reported the same owned channel.")
            }
            if !shouldStop, line.hasPrefix("OWNED_CLOSED ") {
                if warmHandoffInProgress { stop(restoreAudio: false) }
                else { connectionLost("The LDAC Bluetooth connection ended.") }
            }
            if !shouldStop, line.hasPrefix("NO_OPEN ") || line.hasPrefix("NO_PLAYBACK ") || line.hasPrefix("PARSE_REJECT ") || line.hasPrefix("NOT_READY ") {
                fail("Bluetooth could not open the LDAC audio connection. Try LDAC again.")
            }
        }
        if try handleWarmHold(source, line: line) || handleRateChange(source, line: line) { return }
        if source == "preflight" {
            if line.hasPrefix("AUDIO_PERMISSION_ALLOWED") {
                guard let values = LDACChannelGate.captures("^AUDIO_PERMISSION_ALLOWED cleanup=1 callbacks=([0-9]+)$", line),
                      let callbacks = UInt64(values[0]), callbacks > 0 else {
                    throw LDACSessionError(String(localized: "System audio recording could not be checked. Try LDAC again."))
                }
                preflightReady = true
            } else if line.hasPrefix("AUDIO_PERMISSION_DENIED ") {
                capturePermissionDenied()
            } else if line.hasPrefix("AUDIO_PERMISSION_FAILED") {
                if !shouldStop || LDACChannelGate.captures("^AUDIO_PERMISSION_FAILED cleanup=1 callbacks=([0-9]+) error=0 interrupted=(?:\(SIGINT)|\(SIGTERM))$", line) == nil {
                    failForUser(String(localized: "System audio recording could not be checked. Try LDAC again."))
                }
            }
        } else if source == "connector" {
            if ["CONNECT_RETURN ", "CONNECTION_CALLBACK ", "ACL_OBSERVATION_FAILED ", "NATIVE_AUDIO_UNCONFIRMED ",
                "CONNECT_CANCEL_CLOSE ", "CONNECT_CANCELED ", "CONNECT_CANCELLATION_UNCONFIRMED ",
                "CONNECT_TERMINAL_UNCONFIRMED ", "CONNECT_LOCK_UNAVAILABLE ", "AFTER "].contains(where: line.hasPrefix) {
                let summary = Self.helperFailureSummary(line)
                let failed = ["ACL_OBSERVATION_FAILED ", "NATIVE_AUDIO_UNCONFIRMED ", "CONNECT_CANCELLATION_UNCONFIRMED ",
                              "CONNECT_TERMINAL_UNCONFIRMED "].contains(where: line.hasPrefix) || summary == "CONNECT_LOCK_UNAVAILABLE canceled=0"
                let status = LDACChannelGate.captures("(?:^| )status=0x([0-9a-f]{8})(?: |$)", line)?.first.flatMap { UInt32($0, radix: 16) }
                diagnose(summary, stage: source, isFailure: (failed || status.map { $0 != 0 } == true) && !shouldStop)
            }
            if line.hasPrefix("ACL_CONNECTED "), !shouldStop {
                let now = clock_gettime_nsec_np(CLOCK_MONOTONIC)
                guard let armed = signalingArmed, !connected,
                      let values = LDACChannelGate.captures("^ACL_CONNECTED baseline_ns=([0-9]+) connected_ns=([0-9]+)$", line),
                      let baseline = UInt64(values[0]), let connection = UInt64(values[1]),
                      armed <= baseline, baseline < connection, connection <= now, now - connection <= 1_000_000_000 else {
                    throw LDACSessionError("The Bluetooth connection did not provide a fresh acquisition event.")
                }
                try send("probe", "acquire \(baseline) \(connection)")
                connected = true
                emit(.connecting)
                deadline = DispatchTime.now() + 45
            }
            if line.hasPrefix("NATIVE_AUDIO_PRESENT"), !shouldStop {
                connectionLost("Ordinary Bluetooth audio replaced the LDAC connection.")
            }

            if line.hasPrefix("CONNECT_READY") {
                guard connected, !connectorReady,
                      let values = LDACChannelGate.captures("^CONNECT_READY handle=([0-9A-Fa-f]{4}) guarded=1$", line),
                      let handle = Int(values[0], radix: 16), handle != 0xFFFF else {
                    throw LDACSessionError("The paired Bluetooth audio connection reported invalid readiness.")
                }
                connectorReady = true
                diagnose("paired connection ready", stage: "signaling")
                connectorHandle = handle
            } else if connectorReady && (line == "CONNECT_RETIRED reason=original-connection-ended" ||
                LDACChannelGate.captures("^CONNECTION_DISCONNECTED handle=([0-9A-Fa-f]{4}) connected=[01]$", line)?.first.flatMap({ Int($0, radix: 16) }) == connectorHandle) {
                originalConnectionEnded = true
                connectorSettled = true
                if !shouldStop { connectionLost("The paired Bluetooth audio connection ended.") }
            }
            if line.hasPrefix("CONNECT_DISARMED explicit=1 ") || line.hasPrefix("CONNECT_CANCELED ") &&
                (line.contains("settled=1") || line.contains("retired=1")) {
                connectorSettled = true
            }
            if recoveryAttempt, !shouldStop,
               let values = LDACChannelGate.captures("^AFTER callback=1 status=0x([0-9A-Fa-f]{8}) connected=0$", line),
               let status = UInt32(values[0], radix: 16), status != 0 {
                connectorSettled = true
                connectionLost("The headphones are still unavailable. LDAC will reconnect when they return.")
            }
            if line.hasPrefix("CONNECT_CANCELLATION_UNCONFIRMED ") || line.hasPrefix("CONNECT_TERMINAL_UNCONFIRMED ") {
                connectorSettlementUnverified = true
                fail("The pending Bluetooth connection could not be confirmed stopped.", stage: source)
            }
        } else if source == "restore-disconnect" {
            if LDACChannelGate.captures("^BEFORE time=[0-9.]+ address=\(LDACChannelGate.addressPattern(address.replacingOccurrences(of: ":", with: "-"))) paired=[01] connected=(0)$", line) != nil {
                targetUnavailableBeforeRestore = true
            }
            if line == "RESTORE_DISCONNECTED disconnected=1" { restoreDisconnected = true }
            if line == "RESTORE_PRESERVED native=1 connected=1" { nativeAudioRestored = true }
        } else if source == "restore" {
            if line == "RESTORE_CONNECTED native=1 connected=1" ||
                line == "RESTORE_PRESERVED native=1 connected=1" { nativeAudioRestored = true }
        } else if source == "probe" {
            if line == "STOP_COMPLETE protocolCleanup=1", lock.withLock({ requestedStop }) {
                signalingStopConfirmed = true
            }
            if line.hasPrefix("SIGNALING_ARMED"), !shouldStop {
                guard signalingArmed == nil,
                      let values = LDACChannelGate.captures("^SIGNALING_ARMED time_ns=([0-9]+)$", line),
                      let armed = UInt64(values[0]), armed > 0, armed <= clock_gettime_nsec_np(CLOCK_MONOTONIC) else {
                    throw LDACSessionError("The signaling helper reported invalid or repeated readiness.")
                }
                signalingArmed = armed
                try checkPriorityPreparation(stage: "priority before disconnect")
                try launch("disconnect", executable: helpers.connection, arguments: ["--address", address, "--disconnect"])
                deadline = DispatchTime.now() + 45
            } else if line == "LDAC_UNAVAILABLE rate=\(configuration.sampleRate.rawValue) channels=2" && !shouldStop {
                failForUser(String(localized: "The headphones did not offer a compatible LDAC stream. Check their audio settings, then retry."))
            } else if line == "PREPARE_MEDIA" && !shouldStop {
                diagnose("peer requested media preparation", stage: "media")
                guard !mediaRequested, signalingGate.opened, !signalingGate.closed else {
                    throw LDACSessionError("LDAC requested invalid or repeated media preparation.")
                }
                mediaRequested = true
            } else if line.hasPrefix("OPEN_ACCEPTED") && !shouldStop {
                guard preparedSent, mediaGate.cid == nil else { throw LDACSessionError("LDAC Open arrived outside media preparation.") }
                if let values = LDACChannelGate.captures("^OPEN_ACCEPTED signalingCID=([0-9a-f]{4}) remoteSEID=([0-9]{1,2}) rateMask=([0-9a-f]{2})$", line),
                   let cid = Int(values[0], radix: 16), cid == signalingGate.cid,
                   let seid = Int(values[1]), (1...62).contains(seid),
                   let mask = UInt8(values[2], radix: 16), mask & configuration.sampleRate.avdtpBit != 0 {
                    sinkRateMask = mask
                }
                try send("media", "open")
            } else if line.hasPrefix("START_ACCEPTED") && !shouldStop {
                guard readySent, !startAccepted, !mediaCloseSent else { throw LDACSessionError("LDAC Start arrived without independent live media readiness.") }
                startAccepted = true
                diagnose("peer accepted stream start", stage: "priority")
                if let priority {
                    priorityPhase = .configuring
                    deadline = DispatchTime.now() + 45
                    record("PRIORITY_CONFIGURE_REQUESTED")
                    try priority.request(true, false)
                }
            } else if !shouldStop, line == "PEER_COMMAND_UNSUPPORTED" || line.hasPrefix("CONTROL_FAILED ") {
                diagnose(Self.helperFailureSummary(line), stage: source, isFailure: true)
                if active { connectionLost("The LDAC Bluetooth connection ended.") }
                else { failForUser(String(localized: "The LDAC audio connection could not finish setup. Try LDAC again.")) }
            } else if line.hasPrefix("STREAM_CLOSED") || line.hasPrefix("MEDIA_CLOSE_REQUIRED") {
                mediaCloseRequired = true
                if !shouldStop {
                    if warmHandoffInProgress, line == "STREAM_CLOSED peerSignal=08" || line == "STREAM_CLOSED peerSignal=0A" {
                        stop(restoreAudio: false)
                    } else {
                        connectionLost("The LDAC Bluetooth connection ended.")
                    }
                }
            } else if line == "WAIT_MEDIA_CLOSED" {
                waitingMediaClosed = true
            }
        } else if source == "media" {
            if let timing = Self.senderTimingSummary(line) { lastSenderTiming = timing }
            if line == "PCM_STOP_READY started=0", mediaStopSent, !started, shouldStop { mediaStopReady = true }
            if line == "MEDIA_PREPARED" { mediaPrepared = true }
            if line.hasPrefix("READY ") {
                guard mediaReady == nil,
                      let values = LDACChannelGate.captures("^READY CID=([0-9A-Fa-f]+) outgoingMTU=([0-9]+) ", line),
                      let cid = Int(values[0], radix: 16), let mtu = Int(values[1]),
                      mediaGate.opened, !mediaGate.closed, cid == mediaGate.cid, mtu == mediaGate.mtu,
                      cid != signalingGate.cid else { throw LDACSessionError("The media helper reported invalid or repeated channel readiness.") }
                mediaReady = (cid, mtu)
                guard LDACChannelGate.captures("^READY CID=[0-9A-Fa-f]+ outgoingMTU=[0-9]+ socketFD=[0-9]+ PSM=0019 rate=\(configuration.sampleRate.rawValue) channels=2 bitrateKbps=\(configuration.bitrateKbps) eqmid=\(configuration.quality.encoderMode)$", line) != nil else {
                    throw LDACSessionError(String(localized: "LDAC did not start with the selected audio format."))
                }
                diagnose("media channel ready; mtu=\(mtu)", stage: "capture")
            } else if line.hasPrefix("PCM_READY ") {
                guard captureStartSent, !pcmReady, Self.matchesPCMReady(line, configuration.sampleRate) else {
                    throw LDACSessionError("Live PCM prefill did not match the verified format.")
                }
                pcmReady = true
                diagnose("PCM prefill ready", stage: "stream start")
            } else if line.hasPrefix("LIVE_SENT ") {
                guard line == "LIVE_SENT packets=1 rate=\(configuration.sampleRate.rawValue) channels=2 bitrateKbps=\(configuration.bitrateKbps) eqmid=\(configuration.quality.encoderMode)" else {
                    throw LDACSessionError(String(localized: "LDAC did not start with the selected audio format."))
                }
                guard started, readySent, captureReady, pcmReady, !active,
                      signalingGate.opened, !signalingGate.closed, mediaGate.opened, !mediaGate.closed else {
                    throw LDACSessionError("Live LDAC transmission was reported outside its owned channel lifetime.")
                }
                active = true
                diagnose("live transmission verified", stage: "active")
                deadline = .distantFuture
                if !shouldStop { emit(.active(capturedFormat(configuration))) }
            } else if line.hasPrefix("LIVE_FORMAT ") {
                let rate = activeConfiguration.sampleRate.rawValue
                let frameSamples = rate > 48000 ? 256 : 128
                guard active, activeConfiguration.quality == .adaptive || qualityChanged,
                      let values = LDACChannelGate.captures("^LIVE_FORMAT rate=\(rate) channels=2 bitrateKbps=([0-9]+) frameBytes=([0-9]+)$", line),
                      let bitrate = Int(values[0]), let frameBytes = Int(values[1]),
                      (49...330).contains(frameBytes), bitrate == frameBytes * 8 * rate / frameSamples / 1000 else {
                    throw LDACSessionError(String(localized: "LDAC reported an invalid audio format."))
                }
                if !shouldStop { emit(.formatChanged(LDACFormat(sampleRateHz: rate, bitrateKbps: bitrate, channels: 2, sourceSampleRateHz: captureSourceRate))) }
            } else if let values = LDACChannelGate.captures("^GAIN_APPLIED gain=([0-9.eE+-]+)$", line),
                      let applied = Double(values[0]), applied.isFinite, (0...1).contains(applied) {
                emit(.gainApplied(applied))
            } else if line.hasPrefix("DRAIN_LIMIT "), active, !shouldStop {
                connectionLost("The Bluetooth connection stalled. LDAC will reconnect.")
            } else if line.hasPrefix("ENCODER_FAILED ") {
                if !shouldStop { diagnose(Self.helperFailureSummary(line), stage: source, isFailure: true) }
                fail("Live LDAC transmission ended with an error.")
            } else if line.hasPrefix("FEED_COMPLETE ") {
                feedFinished = true
                if active, line.range(of: "\\bclosed=1\\b", options: .regularExpression) != nil {
                    if warmHandoffInProgress, mediaGate.closed {
                        if !shouldStop { stop(restoreAudio: false) }
                        return
                    }
                    if !shouldStop { connectionLost("The LDAC Bluetooth connection ended.") }
                }
                guard line.range(of: "\\bresult=0\\b", options: .regularExpression) != nil else {
                    if recoverableFailure { return }
                    throw LDACSessionError("Live LDAC transmission ended with an error.")
                }
                if !shouldStop { throw LDACSessionError("The live LDAC stream ended unexpectedly.") }

            } else if line.hasPrefix("PCM_FAILED ") {
                if line.hasPrefix("PCM_FAILED reason=persistent-degradation ") {
                    if !shouldStop { connectionLost(String(localized: "The Bluetooth connection couldn’t keep up. LDAC will reconnect.")) }
                    else if !recoverableFailure { failForUser(String(localized: "LDAC stopped because the Bluetooth connection couldn’t keep up.")) }
                } else {
                    fail(line)
                }
            }
        } else if source == "capture" {
            if line == "SET_SELF_EXCLUSION status=560492391" || line.hasPrefix("AUDIO_PERMISSION_DENIED ") {
                capturePermissionDenied()
            }
            if !shouldStop, line.hasPrefix("PCM_CAPTURE_OVERFLOW ") {
                fail("System audio capture ran out of buffer space.", stage: source)
            }
            if line.hasPrefix("PCM_CAPTURE_SOURCE ") {
                guard !captureReady, captureSourceRate == nil,
                      let rate = LDACChannelGate.captures("^PCM_CAPTURE_SOURCE rate=([0-9]+)$", line)?.first.flatMap(Int.init),
                      LDACSampleRate(rawValue: rate) != nil else {
                    throw LDACSessionError("System audio capture reported an invalid source rate.")
                }
                captureSourceRate = rate
            }
            if line.hasPrefix("PCM_CAPTURE_READY ") {
                guard captureStartSent, !captureReady, line == "PCM_CAPTURE_READY rate=\(configuration.sampleRate.rawValue) channels=2 format=F32 interleaved=1 bytesPerFrame=8" else {
                    throw LDACSessionError("System audio capture did not match the verified format.")
                }
                captureReady = true
                diagnose("capture format verified", stage: "PCM prefill")
            }
            if line == "DESTROY_TAP status=0" { captureDestroyed = true }
            if !started, shouldStop,
               LDACChannelGate.captures("^PCM_CAPTURE_CANCELLED cleanup=1 error=0 interrupted=(\(SIGINT)|\(SIGTERM))$", line) != nil {
                captureCancelledBeforeStream = true
            }
        }
    }

    private static func matchesPCMReady(_ line: String, _ rate: LDACSampleRate) -> Bool {
        let prefill = rate.rawValue / 4
        let capacity = (rate.rawValue + 127) / 128 * 128
        guard let values = LDACChannelGate.captures("^PCM_READY frames=\(prefill) rate=\(rate.rawValue) channels=2 format=F32(?: bufferedFrames=([0-9]+))?$", line) else {
            return false
        }
        return values[0].isEmpty || (prefill...capacity).contains(Int(values[0]) ?? -1)
    }

    private func handleWarmHold(_ source: String, line: String) throws -> Bool {
        let relevant = line.hasPrefix("PARK_") || (warmPhase != nil && source == "media" && line.hasPrefix("PCM_READY "))
        guard relevant else { return false }
        if shouldStop { return true }
        let error = LDACSessionError("Unexpected response while holding the LDAC stream.")
        guard DispatchTime.now() < warmDeadline, let signalCID = signalingGate.cid, let mediaCID = mediaGate.cid,
              signalingGate.opened, !signalingGate.closed, mediaGate.opened, !mediaGate.closed else { throw error }
        let cids = String(format: "signalingCID=%04X mediaCID=%04X", signalCID, mediaCID)
        let rate = activeConfiguration.sampleRate.rawValue
        switch (warmPhase, source) {
        case (.parking, "capture") where line == "PARK_CAPTURE_PAUSED rate=\(rate)":
            warmCapturePaused = true
        case (.parking, "media") where LDACChannelGate.captures("^PARK_MEDIA_PAUSED CID=\(String(format: "%04X", mediaCID)) packets=([0-9]+)$", line) != nil:
            warmMediaReady = true
        case (.suspending, "probe") where line == "PARK_SUSPENDED \(cids)":
            warmPhase = .held
            warmDeadline = .distantFuture
            emit(.warmHeld)
        case (.preparingPrefill, "media") where line == "PARK_MEDIA_PREFILL_PREPARED rate=\(rate)":
            warmPhase = .prefilling
            try send("capture", "warm-resume")
        case (.prefilling, "capture") where LDACChannelGate.captures("^PARK_CAPTURE_RESUMED rate=\(rate) discardedFrames=([0-9]+)$", line) != nil:
            let authorization = UUID()
            warmPhase = .awaitingStart
            lock.withLock {
                if !requestedStop { warmStartAuthorization = authorization }
            }
            if !shouldStop { emit(.warmCaptureReady(authorization)) }
        case (.prefilling, "media"), (.awaitingStart, "media"), (.starting, "media"), (.startAccepted, "media"):
            guard !warmMediaReady, Self.matchesPCMReady(line, activeConfiguration.sampleRate) else { throw error }
            warmMediaReady = true
        case (.starting, "probe") where line == "PARK_START_ACCEPTED rate=\(rate) \(cids)":
            warmPhase = .startAccepted
        case (.resuming, "media") where LDACChannelGate.captures("^PARK_MEDIA_DISCARDED bytes=([0-9]+)$", line) != nil:
            break
        case (.resuming, "media") where LDACChannelGate.captures("^PARK_LIVE CID=\(String(format: "%04X", mediaCID)) rate=\(rate) packets=([1-9][0-9]*)$", line) != nil:
            let resumed = lock.withLock {
                guard !requestedStop else { return false }
                warmPhase = nil
                requestedGain = nil
                warmGainLocked = false
                return true
            }
            if resumed { emit(.warmResumed(capturedFormat(activeConfiguration))) }
        default:
            throw error
        }
        if warmPhase == .parking, warmCapturePaused, warmMediaReady {
            warmPhase = .suspending
            try send("probe", "park")
        } else if warmPhase == .startAccepted, warmMediaReady {
            try lock.withLock {
                if !requestedStop {
                    warmPhase = .resuming
                    try send("media", "resume")
                }
            }
        }
        return true
    }

    private func advanceWarmHold(_ command: WarmCommand?) throws {
        if warmPhase != nil, DispatchTime.now() >= warmDeadline {
            throw LDACSessionError("LDAC could not complete its warm hold within the deadline.")
        }
        if let command {
            let error = LDACSessionError("LDAC cannot hold or resume the current stream.")
            guard active, rateChange == nil, !signalingGate.closed, !mediaGate.closed else { throw error }
            warmCapturePaused = false
            warmMediaReady = false
            switch (command, warmPhase) {
            case (.park, nil):
                warmPhase = .parking
                warmDeadline = .now() + 2
                gain = 0
                try send("media", "park")
                try send("capture", "park")
            case (.resume, .held):
                warmPhase = .preparingPrefill
                warmDeadline = .now() + 2
                try send("media", "warm-prefill")
            default:
                throw error
            }
        }
        if warmPhase == .awaitingStart {
            try lock.withLock {
                if !requestedStop, warmStartAllowed {
                    warmStartAllowed = false
                    warmStartAuthorization = nil
                    warmPhase = .starting
                    try send("probe", "resume")
                }
            }
        }
    }

    private func handleRateChange(_ source: String, line: String) throws -> Bool {
        let report = (source == "media" && line.hasPrefix("RATE_")) || (source == "probe" && line.hasPrefix("RATE_")) ||
            (source == "capture" && (line.hasPrefix("CAPTURE_FROZEN") || line.hasPrefix("CAPTURE_FREEZE_DECLINED") ||
                line.hasPrefix("PCM_CAPTURE_RESUMED") || line.hasPrefix("PCM_CAPTURE_CLOCK_PREPARED") ||
                (rateChange?.sourceClock != nil && (line.hasPrefix("PCM_CAPTURE_SOURCE ") || line.hasPrefix("PCM_CAPTURE_READY ")))))
        let prefill = source == "media" && line.hasPrefix("PCM_READY ") && rateChange != nil
        guard report || prefill else { return false }
        if shouldStop { return true }
        let error = LDACSessionError("An audio helper reported an invalid live rate transition.")
        guard var change = rateChange else { throw error }
        guard DispatchTime.now() < deadline else {
            throw LDACSessionError("LDAC could not confirm the live sample rate change.")
        }
        let selected = change.selected
        let previous = activeConfiguration.sampleRate
        switch (source, change.phase) {
        case ("capture", .freezing) where line.hasPrefix("CAPTURE_FREEZE_DECLINED"):
            guard let values = LDACChannelGate.captures("^CAPTURE_FREEZE_DECLINED rate=\(previous.rawValue) queuedFrames=([0-9]+) reserveFrames=([0-9]+) capacityFrames=([0-9]+)$", line),
                  let queued = UInt64(values[0]), let reserve = UInt64(values[1]), let capacity = UInt64(values[2]),
                  capacity > 0, queued <= capacity, reserve > capacity - queued else { throw error }
            rateChange = nil
            deadline = .distantFuture
            try applyQuality(change.requested.quality)
            emit(.sampleRateChangeDeferred(requested: change.requested, active: previous))
            return true
        case ("capture", .freezing):
            guard let values = LDACChannelGate.captures("^CAPTURE_FROZEN rate=\(previous.rawValue) bytes=([0-9]+) sourceFrames=([0-9]+)$", line),
                  let local = UInt64(values[0]), local.isMultiple(of: 8), UInt64(values[1]) != nil,
                  captureEpochBytes <= UInt64.max - local else { throw error }
            let bytes = captureEpochBytes + local
            try send("media", "drain \(bytes)")
            change.phase = .draining(bytes)
            if let from = change.sourceClock, let clock {
                applyClock(clock, from: from, to: change.requested.sampleRate, change: &change)
            }
        case ("media", let .draining(bytes)):
            guard let values = LDACChannelGate.captures("^RATE_DRAINED rate=\(previous.rawValue) bytes=\(bytes) sourceFrames=([0-9]+) paddingFrames=([0-9]+)$", line),
                  let frames = UInt64(values[0]), frames <= bytes / 8,
                  let padding = UInt64(values[1]), padding < (previous.rawValue > 48_000 ? 512 : 256) else { throw error }
            if change.sourceClock != nil {
                change.phase = .drained(bytes)
            } else {
                try selectPeerRate(&change)
            }
        case ("probe", _) where change.awaitingPeerSelection && line.hasPrefix("RATE_SELECTED "):
            guard let values = LDACChannelGate.captures("^RATE_SELECTED rate=([0-9]+) suspended=([01]) rejected=([01])$", line) else { throw error }
            let rejected = values[2] == "1"
            let rate = rejected ? previous : change.requested.sampleRate
            guard values[0] == String(rate.rawValue), rejected || values[1] == "1" else { throw error }
            change.awaitingPeerSelection = false
            change.peerSuspended = values[1] == "1"
            change.selected = LDACConfiguration(sampleRate: rate, quality: change.requested.quality)
            switch change.phase {
            case .preparing: break
            case .capturePreparing, .capturePrepared:
                if change.mediaRate != rate {
                    children["capture"]?.signal(SIGTERM)
                    change.phase = .retiringCandidate
                } else if change.phase == .capturePrepared {
                    try authorizePreparedCapture(&change)
                }
            case .candidateRetired:
                try prepareAfterCaptureRetired(&change)
            default:
                try prepareRate(&change)
            }
        case ("probe", .rollingBackPeer) where line == "RATE_ROLLBACK rate=\(previous.rawValue)":
            change.selected.sampleRate = previous
            change.peerRolledBack = true
            try prepareRate(&change)
        case ("probe", .recoveringStartedPeer) where line == "RATE_SELECTED rate=\(previous.rawValue) suspended=1 rejected=0":
            change.selected.sampleRate = previous
            change.peerSuspended = true
            change.peerRolledBack = true
            try prepareRate(&change)
        case ("media", .preparing) where line == change.mediaRate.map({ "RATE_PREPARED rate=\($0.rawValue)" }):
            if change.mediaRate != selected.sampleRate {
                try prepareRate(&change)
                break
            }
            change.captureResumed = false
            change.captureFormatWitness = false
            change.pcmReady = false
            if let sourceClock = change.sourceClock {
                guard sourceClock == selected.sampleRate else { throw error }
                captureClockClosedBytes = nil
                if children["capture"] != nil {
                    try send("capture", "clock-rate \(sourceClock.rawValue)")
                    change.reusingCapture = true
                } else {
                    change.reusingCapture = false
                    try launchNativeCapture(rate: sourceClock)
                }
                change.phase = .capturePreparing
            } else if change.peerSuspended {
                try send("probe", "resume")
                change.phase = .starting
            } else {
                try send("capture", "rate \(selected.sampleRate.rawValue)")
                change.phase = .prefilling
            }
        case ("capture", .capturePreparing) where line == "PCM_CAPTURE_CLOCK_PREPARED rate=\(selected.sampleRate.rawValue)":
            change.phase = .capturePrepared
            if !change.awaitingPeerSelection { try authorizePreparedCapture(&change) }
        case ("capture", .retiringCandidate) where line == change.mediaRate.map({ "PCM_CAPTURE_CLOCK_PREPARED rate=\($0.rawValue)" }):
            break
        case ("capture", .prefilling) where change.sourceClock != nil &&
            line == "PCM_CAPTURE_SOURCE rate=\(selected.sampleRate.rawValue)":
            guard !change.captureFormatWitness else { throw error }
            change.captureFormatWitness = true
            captureSourceRate = selected.sampleRate.rawValue
        case ("capture", .prefilling) where change.sourceClock != nil &&
            line == "PCM_CAPTURE_READY rate=\(selected.sampleRate.rawValue) channels=2 format=F32 interleaved=1 bytesPerFrame=8":
            guard change.captureFormatWitness, !change.captureResumed else { throw error }
            change.captureResumed = true
        case ("capture", .prefilling) where change.sourceClock == nil &&
            line == "PCM_CAPTURE_RESUMED rate=\(selected.sampleRate.rawValue)" && !change.captureResumed:
            change.captureResumed = true
        case ("media", .prefilling) where !change.pcmReady && Self.matchesPCMReady(line, selected.sampleRate):
            change.pcmReady = true
        case ("probe", .starting) where selected.sampleRate != previous && line == "RATE_ROLLBACK rate=\(previous.rawValue)":
            change.selected.sampleRate = previous
            change.peerRolledBack = true
            deadline = min(deadline, DispatchTime.now() + 7)
            if change.sourceClock != nil {
                children["capture"]?.signal(SIGTERM)
                change.phase = .retiringCandidate
            } else {
                try prepareRate(&change)
            }
        case ("probe", .starting):
            guard let signal = signalingGate.cid, let media = mediaGate.cid,
                  line == "RATE_START_ACCEPTED rate=\(selected.sampleRate.rawValue) signalingCID=\(String(format: "%04X", signal)) mediaCID=\(String(format: "%04X", media))" else { throw error }
            try send("capture", change.sourceClock == nil ? "rate \(selected.sampleRate.rawValue)" : "capture")
            change.phase = .prefilling
        case ("media", .sending) where line == "RATE_LIVE rate=\(selected.sampleRate.rawValue) channels=2 bitrateKbps=\(selected.bitrateKbps) eqmid=\(selected.quality.encoderMode)":
            activeConfiguration = selected
            rateChange = nil
            deadline = .distantFuture
            emit(.formatChanged(capturedFormat(selected)))
            if selected.sampleRate != change.requested.sampleRate {
                lock.withLock {
                    if requestedConfiguration?.sampleRate == change.requested.sampleRate {
                        requestedConfiguration?.sampleRate = selected.sampleRate
                    }
                }
                emit(.sampleRateChangeRejected(requested: change.requested.sampleRate, active: selected.sampleRate))
            }
            return true
        default:
            throw error
        }
        if change.phase == .prefilling, change.captureResumed, change.pcmReady {
            try send("media", "resume")
            change.phase = .sending
        }
        rateChange = change
        return true
    }

    private func applyQuality(_ quality: LDACQuality) throws {
        guard quality != activeConfiguration.quality else { return }
        qualityChanged = true
        activeConfiguration.quality = quality
        try send("media", "quality \(quality.rawValue)")
    }


    private func applyClock(_ clock: LDACNativeClockControl, from: LDACSampleRate, to: LDACSampleRate,
                            change: inout RateChange) {
        let request = UUID()
        let restoring = to == activeConfiguration.sampleRate
        let cutoff = shouldStop ? DispatchTime.now() + 3 : min(deadline, DispatchTime.now() + 3)
        change.clockRequest = to
        lock.withLock { clockApplication = .queued(request) }
        Task { @MainActor [weak self] in
            guard let self, self.lock.withLock({
                guard case let .queued(pending) = self.clockApplication, pending == request else { return false }
                if !restoring && (self.requestedStop || self.failure != nil) {
                    self.clockApplication = .skipped
                    return false
                }
                if DispatchTime.now() >= cutoff {
                    self.clockApplication = .settled(.failure(LDACSessionError("The native clock request expired before application.")))
                    return false
                }
                self.clockApplication = .applying
                return true
            }) else { return }
            let result: Result<Bool, Error>
            do { result = .success(try await clock.change(from, to, cutoff)) }
            catch { result = .failure(error) }
            self.lock.withLock { self.clockApplication = .settled(result) }
        }
    }

    private func settleClock(_ change: inout RateChange, stopping: Bool = false) throws {
        guard let requested = change.clockRequest else { return }
        let application: ClockApplication? = lock.withLock {
            switch clockApplication {
            case .queued where stopping && requested != activeConfiguration.sampleRate:
                clockApplication = nil
                return ClockApplication.skipped
            case .settled, .skipped:
                let application = clockApplication
                clockApplication = nil
                return application
            default: return nil
            }
        }
        guard let application else { return }
        change.clockRequest = nil
        if case let .settled(result) = application {
            switch result {
            case .success(true): change.sourceClock = requested
            case .success(false):
                if requested == activeConfiguration.sampleRate {
                    change.sourceClock = nil
                    throw LDACSessionError("The original LDAC audio clock could not be restored.")
                }
                change.refusedClock = requested
            case let .failure(error):
                change.sourceClock = nil
                throw error
            }
        }
    }

    private func selectPeerRate(_ change: inout RateChange) throws {
        try send("probe", "rate \(change.requested.sampleRate.rawValue)")
        change.phase = .selecting
        change.awaitingPeerSelection = true
    }

    private func authorizePreparedCapture(_ change: inout RateChange) throws {
        guard children["capture"]?.finished == false else { return }
        if change.peerSuspended {
            try send("probe", "resume")
            change.phase = .starting
        } else {
            try send("capture", "capture")
            change.phase = .prefilling
        }
    }

    private func prepareRate(_ change: inout RateChange) throws {
        let rate = change.selected.sampleRate
        if change.clockRequest != nil {
            change.phase = .awaitingClock
        } else if let from = change.sourceClock, from != rate, let clock {
            if change.refusedClock == rate {
                guard !change.peerRolledBack, from == activeConfiguration.sampleRate, change.peerSuspended else {
                    throw LDACSessionError("The original LDAC audio clock could not be restored.")
                }
                try send("probe", "rollback")
                change.phase = .rollingBackPeer
            } else {
                applyClock(clock, from: from, to: rate, change: &change)
                change.phase = .awaitingClock
            }
        } else {
            try send("media", "rate \(rate.rawValue) \(change.selected.quality.rawValue)")
            change.mediaRate = rate
            change.phase = .preparing
        }
    }

    private func settleClockBeforeRelease() throws {
        guard var change = rateChange else { return }
        defer { rateChange = change }
        try settleClock(&change, stopping: true)
        let previous = activeConfiguration.sampleRate
        if change.clockRequest == nil, let from = change.sourceClock, from != previous, let clock,
           children["capture"] == nil || children["capture"]?.finished == true {
            guard captureStoppedCleanly else { return }
            applyClock(clock, from: from, to: previous, change: &change)
        }
    }

    private func launchNativeCapture(rate: LDACSampleRate) throws {
        guard let uid = outputDeviceUID else { throw LDACSessionError("The LDAC capture output is unavailable.") }
        captureClockClosedBytes = nil
        captureDestroyed = false
        captureCancelledBeforeStream = false
        try launch("capture", executable: helpers.capture, arguments: ["--stream", "3", "0", "--live-rate", "--await-start", "--native-epoch",
            "--device-uid", uid, "--device-rate", String(rate.rawValue), "--sample-rate", String(rate.rawValue)]
            + captureSelectionArguments, pcm: pcmWrite)
    }

    private var captureSelectionArguments: [String] {
        captureSelection.map { ["--exclusive-app", $0.rawValue] } ?? []
    }

    private func advanceNativeRate() throws {
        guard var change = rateChange, change.sourceClock != nil else { return }
        defer { rateChange = change }
        try settleClock(&change)
        switch change.phase {
        case let .drained(bytes):
            guard let capture = children["capture"], !capture.finished else {
                throw LDACSessionError("The quiesced LDAC audio tap ended before the format change.")
            }
            captureEpochBytes = bytes
            try selectPeerRate(&change)
        case .selecting: break
        case .awaitingClock:
            guard change.clockRequest == nil else { return }
            try prepareRate(&change)
        case .prefilling where !change.pcmReady &&
            change.selected.sampleRate != activeConfiguration.sampleRate:
            guard children["capture"]?.finished == true else { return }
            guard captureClockClosedBytes == 0 else {
                throw LDACSessionError("The replacement tap could not confirm cleanup without submitting new PCM.")
            }
            children.removeValue(forKey: "capture")
            try send("probe", "rate \(activeConfiguration.sampleRate.rawValue)")
            deadline = min(deadline, DispatchTime.now() + 7)
            change.phase = .recoveringStartedPeer
        case .retiringCandidate, .capturePreparing, .capturePrepared:
            guard children["capture"]?.finished == true else { return }
            guard captureClockClosedBytes == 0 else {
                throw LDACSessionError("The replacement tap could not confirm cleanup without submitting new PCM.")
            }
            children.removeValue(forKey: "capture")
            if change.phase != .retiringCandidate, change.reusingCapture {
                change.reusingCapture = false
                change.phase = .capturePreparing
                try launchNativeCapture(rate: change.selected.sampleRate)
            } else {
                try prepareAfterCaptureRetired(&change)
            }
        default: return
        }
        if change.phase == .selecting, change.awaitingPeerSelection, change.clockRequest == nil,
           change.sourceClock == change.requested.sampleRate {
            try prepareRate(&change)
        }
    }

    private func prepareAfterCaptureRetired(_ change: inout RateChange) throws {
        if change.awaitingPeerSelection {
            change.phase = .candidateRetired
        } else if change.mediaRate != change.selected.sampleRate || change.peerRolledBack {
            try prepareRate(&change)
        } else {
            guard change.selected.sampleRate != activeConfiguration.sampleRate, change.peerSuspended else {
                throw LDACSessionError("The original LDAC audio tap could not be recreated.")
            }
            try send("probe", "rollback")
            change.phase = .rollingBackPeer
        }
    }

    private func advance() throws {
        let pendingPriority = lock.withLock {
            let pending = pendingPriorityObservation
            pendingPriorityObservation = nil
            return pending
        }
        if let pendingPriority, priorityObservation == nil {
            priorityObservation = pendingPriority
            priorityObservationDeadline = DispatchTime.now() + 5
            record("PRIORITY_OBSERVATION_PENDING \(pendingPriority)")
        }
        let recoveryReason = lock.withLock {
            let reason = self.recoveryReason
            self.recoveryReason = nil
            return reason
        }
        if let recoveryReason { connectionLost(recoveryReason) }
        if lock.withLock({ requestedStop }) { priorityObservation = nil }
        if let observation = priorityObservation {
            if recoverableFailure {
                priorityObservation = nil
            } else if originalConnectionEnded {
                priorityObservation = nil
                connectionLost(observation)
            } else if DispatchTime.now() >= priorityObservationDeadline {
                priorityObservation = nil
                fail(observation)
            }
        }
        if shutdownChecked {
            let name = children["restore"] == nil ? "restore-disconnect" : "restore"
            if let child = children[name], !child.finished, DispatchTime.now() >= restoreDeadline {
                child.closeInput()
                child.signal(restoreTerminationSent ? SIGKILL : SIGTERM)
                record("RESTORE_TERMINATION helper=\(name) signal=\(restoreTerminationSent ? "SIGKILL" : "SIGTERM") restorationVerified=0")
                fail("Ordinary Bluetooth audio restoration timed out during \(name == "restore" ? "reconnection" : "disconnection").", userMessage: String(localized: "Bluetooth audio could not be restored. Reconnect the headphones in Bluetooth settings."))
                restoreDeadline = restoreTerminationSent ? .distantFuture : DispatchTime.now() + 2
                restoreTerminationSent = true
            }
            return
        }
        if !preflightCompleted, capturePermissionMode == .verified || children["preflight"] != nil {
            if let preflight = children["preflight"] {
                if !shouldStop && DispatchTime.now() >= deadline {
                    failForUser(String(localized: "System audio recording access was not confirmed. Try LDAC again."))
                }
                if shouldStop {
                    if preflight.status == nil && !preflightStopSent {
                        preflight.signal(SIGTERM)
                        preflightStopSent = true
                        preflightStopDeadline = DispatchTime.now() + 5
                    }
                    if preflight.status == nil && DispatchTime.now() >= preflightStopDeadline {
                        preflight.signal(SIGKILL)
                        preflightStopDeadline = .distantFuture
                        failForUser(String(localized: "The system audio access check could not stop cleanly."))
                    }
                    return
                }
                guard preflight.finished else { return }
                guard preflight.status == 0 && preflightReady else {
                    failForUser(String(localized: "System audio recording could not be checked. Try LDAC again."))
                    return
                }
            } else if shouldStop {
                return
            }
            preflightCompleted = true
            if capturePermissionMode == .checkOnly {
                diagnose("audio permission verified", stage: "preflight")
                finish()
                return
            }
            try checkPriorityPreparation(stage: "priority before handoff")
            diagnose("audio permission verified", stage: "handoff")
            emit(.audioCaptureAccess(.ready))
            deadline = DispatchTime.now() + 10
        }
        if preflightCompleted, children["probe"] == nil, !shouldStop {
            lock.lock()
            let allowed = handoffAllowed || outputDeviceUID == nil
            lock.unlock()
            if !allowed {
                if !handoffRequested { handoffRequested = true; emit(.handoffReady) }
                if DispatchTime.now() >= deadline { throw LDACSessionError("The silent LDAC output could not be selected before Bluetooth handoff.") }
                return
            }
            guard let rawURL else { throw LDACSessionError("The LDAC receive file is unavailable.") }
            try launch("probe", executable: helpers.signaling, arguments: ["--playback-disconnected", rawURL.path, "--address", address, "--continuous"] + configuration.helperArguments)
            deadline = DispatchTime.now() + 10
        }
        if !shouldStop, let disconnect = children["disconnect"], disconnect.finished, children["connector"] == nil {
            guard disconnect.status == 0 else { throw LDACSessionError("The headphones could not leave their ordinary audio connection.") }
            if !shouldStop {
                let priorityArguments = priority != nil ? (outputDeviceUID.map { ["--priority-device-uid", $0] } ?? []) : []
                try launch("connector", executable: helpers.connection, arguments: ["--address", address, "--watch-parent"] + priorityArguments)
                deadline = DispatchTime.now() + 45
            }
        }
        if !shouldStop {
            if let connector = children["connector"], connector.finished || connector.outputEnded {
                throw LDACSessionError("The paired Bluetooth audio connection failed.")
            }
            if mediaRequested && children["media"] == nil {
                var descriptors: [Int32] = [0, 0]
                guard pipe(&descriptors) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                pcmRead = descriptors[0]
                pcmWrite = descriptors[1]
                try launch("media", executable: helpers.media, arguments: ["--media", "--pcm-fd", "3", "--address", address] + configuration.helperArguments, pcm: pcmRead)
                Darwin.close(pcmRead)
                pcmRead = -1
                try launch("capture", executable: helpers.capture, arguments: ["--stream", "3", "0", "--live-rate", "--await-start"]
                    + captureDeviceArguments + captureSelectionArguments, pcm: pcmWrite)
                if clock == nil {
                    Darwin.close(pcmWrite)
                    pcmWrite = -1
                }
            }
            if mediaPrepared && !preparedSent && connectorReady {
                try send("probe", "media-prepared")
                preparedSent = true
            }
            if let ready = mediaReady, mediaGate.opened, !readySent {
                guard !mediaGate.closed, mediaGate.mtu == ready.mtu else { throw LDACSessionError("The media channel disagreed with its owned callback readiness.") }
                if !captureStartSent {
                    try send("capture", "capture")
                    captureStartSent = true
                    deadline = DispatchTime.now() + 5
                    if !recoveryAttempt, signalingGate.opened, !signalingGate.closed, !shouldStop { emit(.ownedMediaReady) }
                }
                if captureReady && pcmReady {
                    try send("probe", "media-ready \(String(ready.cid, radix: 16)) \(ready.mtu)")
                    readySent = true
                    deadline = DispatchTime.now() + 30
                }
            }
            try advanceNativeRate()
            if DispatchTime.now() >= deadline {
                throw LDACSessionError(rateChange == nil ? "LDAC did not complete its required connection or live audio readiness checks." : "LDAC could not confirm the live sample rate change.")
            }
            if startAccepted && !started {
                if let priority {
                    let state = try priority.state()
                    if state.error != nil { throw LDACSessionError(state.diagnosticDescription) }
                    guard state.phase == "configuring" || state.phase == "configured" ||
                            state.phase == "idle" && state.prioritySent == false else {
                        throw LDACSessionError("Bluetooth could not configure LDAC playback priority. Try LDAC again.")
                    }
                    if state.phase == "configured" {
                        priorityPhase = .configured
                        record("PRIORITY_CONFIGURATION_ATTEMPT_COMPLETED controllerAcknowledgment=0")
                    } else if state.phase == "idle" {
                        priorityPhase = .removed
                        record("PRIORITY_CONFIGURATION_SKIPPED unavailable=1 prioritySent=0")
                        diagnose("Bluetooth playback hint unavailable; skipped without sending.", stage: "priority")
                    }
                }
                if priority == nil || priorityPhase == .configured || priorityPhase == .removed {
                    started = true
                    try send("media", "start live \(gain) 0")
                    deadline = DispatchTime.now() + 10
                }
            }
            for name in ["probe", "media", "capture"] where children[name]?.finished == true {
                throw LDACSessionError("The \(name) audio helper exited before LDAC was stopped.")
            }
        }
        lock.lock()
        let changedGain = requestedGain
        requestedGain = nil
        let requestedWarmCommand = warmCommand
        warmCommand = nil
        let latestConfiguration = requestedConfiguration
        let configuration = active && rateChange == nil && warmPhase == nil && requestedWarmCommand == nil ? requestedConfiguration : nil
        if configuration != nil { requestedConfiguration = nil }
        lock.unlock()
        if !shouldStop, active, rateChange == nil, let latestConfiguration, latestConfiguration.exclusiveSource != captureSelection {
            let source = latestConfiguration.exclusiveSource
            try send("capture", "source \(source?.rawValue ?? "all")")
            captureSelection = source
        }
        if !shouldStop { try advanceWarmHold(requestedWarmCommand) }
        if var configuration, !shouldStop {
            if configuration.sampleRate != activeConfiguration.sampleRate,
               let sinkRateMask, sinkRateMask & configuration.sampleRate.avdtpBit == 0 {
                emit(.sampleRateChangeRejected(requested: configuration.sampleRate, active: activeConfiguration.sampleRate))
                configuration.sampleRate = activeConfiguration.sampleRate
            }
            if configuration.sampleRate != activeConfiguration.sampleRate {
                let sourceClock = clock == nil ? nil : captureSourceRate.flatMap(LDACSampleRate.init(rawValue:))
                guard clock == nil || sourceClock != nil else { throw LDACSessionError("The current LDAC capture clock was unverified.") }
                rateChange = RateChange(configuration, sourceClock: sourceClock)
                deadline = DispatchTime.now() + 18
                try send("capture", sourceClock == nil ? "freeze" : "clock-freeze")
            } else {
                try applyQuality(configuration.quality)
            }
        }
        if let changedGain, warmPhase == nil {
            gain = changedGain
            if started && !shouldStop { try send("media", "gain \(gain)") }
        }
        if shouldStop {
            do { try settleClockBeforeRelease() }
            catch { fail(error.localizedDescription) }
            if pcmWrite >= 0 { Darwin.close(pcmWrite); pcmWrite = -1 }
            if ["probe", "media", "capture"].allSatisfy({ children[$0] == nil || children[$0]?.finished == true }),
               let connector = children["connector"], !connector.finished {
                if !connectorStopSent {
                    if !connectorSettled {
                        do { try send("connector", "disarm") }
                        catch { fail("The Bluetooth connection guardian could not be disarmed: \(error.localizedDescription)") }
                    }
                    connector.closeInput()
                    connectorStopSent = true
                    connectorStopDeadline = DispatchTime.now() + 3
                    record("CONNECTOR_INPUT_CLOSED")
                }
                if connector.status == nil && DispatchTime.now() >= connectorStopDeadline {
                    connector.signal(connectorTerminationSent ? SIGKILL : SIGTERM)
                    record("CONNECTOR_TERMINATION signal=\(connectorTerminationSent ? "SIGKILL" : "SIGTERM") settlementVerified=0")
                    connectorStopDeadline = connectorTerminationSent ? .distantFuture : DispatchTime.now() + 1
                    connectorTerminationSent = true
                    connectorSettlementUnverified = true
                    fail("The pending Bluetooth connection could not be confirmed stopped.")
                }
            }
            if (started || captureStartSent) && !mediaStopSent, let media = children["media"], media.status == nil {
                mediaStopSent = true
                mediaStopDeadline = DispatchTime.now() + 5
                try send("media", "stop")
            }
            if mediaStopSent, !feedFinished, !mediaStopReady, let media = children["media"], media.status == nil,
               DispatchTime.now() >= mediaStopDeadline {
                media.signal(SIGKILL)
                mediaStopDeadline = .distantFuture
                fail("The LDAC audio stream did not stop within five seconds.")
            }
            if !started || feedFinished || children["media"]?.finished == true {
                advancePriorityStop()
            }
            let canStopCapture = started ? feedFinished || failure != nil
                : !captureStartSent || children["media"] == nil || mediaStopReady || children["media"]?.finished == true
            if canStopCapture && !captureStopSent, let capture = children["capture"], capture.status == nil {
                capture.signal(SIGTERM)
                captureStopSent = true
                captureStopDeadline = DispatchTime.now() + 5
            }
            if captureStopSent, let capture = children["capture"], capture.status == nil, DispatchTime.now() >= captureStopDeadline {
                capture.signal(SIGKILL)
                captureStopDeadline = .distantFuture
                fail("System audio capture did not finish its tap cleanup within five seconds.")
            }
            if children["capture"] == nil || children["capture"]?.finished == true {
                if !captureStoppedCleanly {
                    fail("System audio capture could not confirm clean tap destruction.")
                }
                if priorityCanClose && ownerExitDeadline == .distantFuture && !ownerInputsClosed {
                    ownerExitDeadline = DispatchTime.now() + 10
                }
                if ownerInputsClosed || DispatchTime.now() >= ownerExitDeadline {
                    if priorityPhase != .unused && priorityPhase != .removed && priorityPhase != .uncertain {
                        priorityCleanupFailed("Bluetooth disconnected before playback priority cleanup could be confirmed.")
                    }
                    if !ownerInputsClosed {
                        fail("Bluetooth did not confirm LDAC transport shutdown within ten seconds.")
                        if !connectorStopSent, children["connector"]?.status == nil {
                            try? send("connector", "disarm")
                        }
                        for name in ["disconnect", "connector", "probe", "media"] { children[name]?.closeInput() }
                        ownerInputsClosed = true
                        ownerExitDeadline = DispatchTime.now() + 10
                        record("OWNER_INPUTS_CLOSED reason=shutdown-timeout closureVerified=0")
                    }
                    if DispatchTime.now() >= ownerExitDeadline {
                        for name in ["disconnect", "connector", "probe", "media"] {
                            children[name]?.signal(ownerTerminationSent ? SIGKILL : SIGTERM)
                        }
                        record("OWNER_TERMINATION signal=\(ownerTerminationSent ? "SIGKILL" : "SIGTERM") closureVerified=0")
                        ownerExitDeadline = ownerTerminationSent ? .distantFuture : DispatchTime.now() + 2
                        ownerTerminationSent = true
                    }
                    return
                }
                if priorityCanClose && !signalingStopSent && !mediaCloseRequired,
                   let probe = children["probe"], probe.status == nil {
                    try send("probe", failure == nil && feedFinished && rateChange == nil ? "media-finished" : "stop")
                    signalingStopSent = true
                }
                if priorityCanClose && mediaCloseRequired && !mediaCloseSent, let media = children["media"], media.status == nil {
                    try send("media", "close")
                    mediaCloseSent = true
                }
            }
        }
        if waitingMediaClosed && !mediaClosedSent && (children["media"] == nil || children["media"]?.finished == true) {
            if mediaGate.cid == nil && !unverifiedAcquisitions.contains("media") || mediaGate.closed {
                mediaClosedSent = try sendClosureAcknowledgment("probe", "media-closed")
            } else {
                children["probe"]?.closeInput()
            }
        }
        if priorityCanClose, children["probe"]?.finished == true, let media = children["media"], media.status == nil, !mediaCloseSent {
            if children["capture"] == nil || children["capture"]?.finished == true {
                try send("media", "close")
                mediaCloseSent = true
            }
        }
    }

    private var captureStoppedCleanly: Bool {
        guard let capture = children["capture"] else { return true }
        return captureClockClosedBytes != nil || captureDestroyed && (capture.status == 0 || capture.exitCode == 1 && captureCancelledBeforeStream)
    }

    private var canRestore: Bool {
        !restoring && shouldStop && rateChange?.clockRequest == nil && priorityCanClose && ["preflight", "disconnect", "connector", "probe", "media", "capture"].allSatisfy {
            children[$0] == nil || children[$0]?.finished == true
        }
    }

    private func checkPriorityPreparation(stage: String) throws {
        guard let priority else { return }
        let state = try priority.state()
        guard state.error == nil && state.phase != "preparation-failed" && state.phase != "cleanup-required" else {
            throw LDACSessionError(state.diagnosticDescription)
        }
        diagnose(state.diagnosticDescription, stage: stage)
    }

    private var priorityCanClose: Bool {
        priorityPhase == .unused || priorityPhase == .removed || priorityPhase == .uncertain
    }

    private func advancePriorityStop() {
        guard let priority, priorityPhase == .configuring || priorityPhase == .configured || priorityPhase == .stopping else { return }
        do {
            if priorityPhase != .stopping {
                priorityPhase = .stopping
                priorityDeadline = DispatchTime.now() + 45
                record("PRIORITY_STOP_REQUESTED feedFinished=\(feedFinished) mediaExited=\(children["media"]?.finished == true)")
                try priority.request(false, false)
            }
            let state = try priority.state()
            if state.error != nil { throw LDACSessionError(state.diagnosticDescription) }
            if state.phase == "idle" {
                priorityPhase = .removed
                record("PRIORITY_CLEANUP_ATTEMPT_COMPLETED controllerAcknowledgment=0")
            } else if state.phase == "cleanup-required" || DispatchTime.now() >= priorityDeadline {
                throw LDACSessionError("Bluetooth playback priority cleanup could not be confirmed.")
            }
        } catch {
            priorityCleanupFailed(error.localizedDescription)
        }
    }

    private func priorityCleanupFailed(_ message: String) {
        priorityPhase = .uncertain
        record("PRIORITY_CLEANUP_UNCONFIRMED \(message)")
        if recoverableFailure || lock.withLock({ requestedStop }) { priorityRecoveryFailure = message }
        else { fail(message) }
    }

    private var priorityRemovalFinished: Bool {
        guard let priority, priorityPhase == .removing else { return true }
        do {
            let state = try priority.state()
            if state.phase == "idle" {
                priorityPhase = .removed
                record("PRIORITY_REMOVAL_COMPLETED oldACLDisconnected=1")
                return true
            }
            if state.error != nil { throw LDACSessionError(state.diagnosticDescription) }
            if DispatchTime.now() >= priorityDeadline {
                throw LDACSessionError("Bluetooth playback priority cleanup is still pending after reconnection.")
            }
            return false
        } catch {
            priorityCleanupFailed(error.localizedDescription)
            return true
        }
    }

    private func beginRestore() throws {
        if !shutdownChecked {
            shutdownChecked = true
            if children["probe"] != nil {
                shutdownUnverified = (signalingGate.cid != nil && !signalingGate.closed) ||
                    (mediaGate.cid != nil && !mediaGate.closed) ||
                    (signalingGate.cid == nil && unverifiedAcquisitions.contains("probe")) ||
                    (mediaGate.cid == nil && unverifiedAcquisitions.contains("media"))
                if shutdownUnverified {
                    let message = "Bluetooth did not confirm closure of the owned LDAC channels."
                    record("SHUTDOWN_UNVERIFIED \(message)")
                    fail(message)
                }
                let interruptedPlayback = recoverableFailure || (active || signalingStopConfirmed) && lock.withLock({ requestedStop })
                if (children["probe"]?.status != 0 && !(interruptedPlayback && children["probe"]?.exitCode == 5)) || (children["media"] != nil && children["media"]?.status != 0 && !(interruptedPlayback && children["media"]?.exitCode == 5)) {
                    fail("The LDAC transport exited with an error.")
                }
            }
        }
        lock.lock()
        let restoreAudio = restoreAudio
        lock.unlock()
        let recover = lock.withLock { recoveryRequested }
        if warmHandoffInProgress || !recover && !restoreAudio && (priorityPhase == .unused || priorityPhase == .removed) {
            restoring = true
            finish()
            return
        }
        if children["disconnect"] == nil { restoring = true; finish(); return }
        if !originalConnectionEnded {
            if children["restore-disconnect"] == nil {
                var arguments = ["--address", address, "--disconnect", "--restore"]
                if let connectorHandle { arguments += ["--expected-handle", String(format: "%04X", connectorHandle)] }
                try launch("restore-disconnect", executable: helpers.connection, arguments: arguments)
                restoreDeadline = DispatchTime.now() + 12
                restoreTerminationSent = false
            }
            guard let disconnect = children["restore-disconnect"], disconnect.finished else { return }
            guard disconnect.status == 0 && (restoreDisconnected || nativeAudioRestored) else {
                fail("Ordinary Bluetooth audio could not be prepared for restoration.", userMessage: String(localized: "Bluetooth audio could not be restored. Reconnect the headphones in Bluetooth settings."))
                restoring = true
                finish()
                return
            }
            if nativeAudioRestored { restoring = true; finish(); return }
        }
        if let priority, priorityPhase != .unused && priorityPhase != .removed {
            priorityPhase = .removing
            priorityDeadline = DispatchTime.now() + 45
            record("PRIORITY_REMOVAL_REQUESTED oldACLDisconnected=1")
            do { try priority.request(false, true) }
            catch { priorityCleanupFailed(error.localizedDescription) }
        }
        if recover || !restoreAudio || originalConnectionEnded || targetUnavailableBeforeRestore { restoring = true; return }
        try launch("restore", executable: helpers.connection, arguments: ["--address", address, "--restore"])
        restoreDeadline = DispatchTime.now() + 52
        restoreTerminationSent = false
        restoring = true
    }

    private func connectionLost(_ message: String) {
        guard failure == nil else { return }
        recoverableFailure = true
        lock.withLock {
            failure = message
            recoveryRequested = true
        }
        diagnose(message, isFailure: true)
        record("CONNECTION_LOST \(message)")
        emit(.connectionLost(String(localized: "The connection to the headphones was lost.")))
    }

    private var failureDescription: String {
        if (restoring || restoringOnly) && !nativeAudioRestored {
            return String(localized: "Bluetooth audio could not be restored. Reconnect the headphones in Bluetooth settings.")
        }
        if restoring || restoringOnly || lock.withLock({ requestedStop }) || captureStopSent || mediaStopSent {
            return String(localized: "LDAC did not stop completely.")
        }
        return active ? String(localized: "LDAC playback stopped unexpectedly. Try again.")
            : String(localized: "LDAC could not start. Try again.")
    }

    private func fail(_ message: String, userMessage: String? = nil, stage: String? = nil) {
        hardFailure = true
        lock.withLock {
            if failure == nil { failure = message }
        }
        if attentionFailure == nil {
            attentionFailure = message
            let description = userMessage ?? failureDescription
            publicFailureMessage = description
            diagnose(message, stage: stage, isFailure: true)
            record("FAILED \(message)")
            emit(.failed(description))
        }
    }

    private func failForUser(_ message: String) {
        fail(message, userMessage: message)
    }

    private func capturePermissionDenied() {
        let message = LDACAudioCaptureAccess.permissionGuidance
        capturePermissionFailure = message
        record("CAPTURE_PERMISSION_FAILED \(message)")
        emit(.audioCaptureAccess(.permissionRequired))
        failForUser(message)
    }

    private func finish() {
        guard !finalized else { return }
        finalized = true
        if priorityPhase != .unused && priorityPhase != .removed {
            record("PRIORITY_CLEANUP_PENDING_AT_EXIT")
            fail("Bluetooth playback priority cleanup could not be confirmed.")
        }
        for child in children.values { child.closeInput() }
        for (name, child) in children where child.status == nil {
            child.signal(SIGTERM)
            record("HELPER_TERMINATION helper=\(name) signal=SIGTERM")
        }
        let childDeadline = DispatchTime.now() + 2
        while children.values.contains(where: { $0.status == nil }), DispatchTime.now() < childDeadline {
            for child in children.values { child.reap() }
            if children.values.contains(where: { $0.status == nil }) { Thread.sleep(forTimeInterval: 0.01) }
        }
        for (name, child) in children where child.status == nil {
            child.signal(SIGKILL)
            child.wait()
            fail("The \(name) audio helper did not stop cleanly.")
        }
        if pcmRead >= 0 { Darwin.close(pcmRead); pcmRead = -1 }
        if pcmWrite >= 0 { Darwin.close(pcmWrite); pcmWrite = -1 }
        record("COMPLETE successful=\(failure == nil)")
        let primaryFailure = capturePermissionFailure ?? attentionFailure ?? (priorityPhase != .unused && priorityPhase != .removed ? priorityRecoveryFailure : nil) ?? failure
        var message = shutdownUnverified ? (primaryFailure ?? "LDAC stopped.") + " LDAC channel closure could not be verified." : primaryFailure
        if priorityPhase != .unused && priorityPhase != .removed,
           message?.contains("Bluetooth playback priority cleanup could not be confirmed.") != true {
            message = (message ?? "LDAC stopped.") + " Bluetooth playback priority cleanup could not be confirmed."
        }
        if connectorSettlementUnverified, message?.contains("The pending Bluetooth connection could not be confirmed stopped.") != true {
            message = (message ?? "LDAC stopped.") + " The pending Bluetooth connection could not be confirmed stopped."
        }
        let safe = recoverableFailure && !hardFailure
            && !shutdownUnverified && !connectorSettlementUnverified && unverifiedAcquisitions.isEmpty
            && (priorityPhase == .unused || priorityPhase == .removed)
            && captureStoppedCleanly
            && (children["connector"] == nil || connectorSettled && [0, 4].contains(children["connector"]?.exitCode ?? -1))
            && (children["disconnect"] == nil || children["disconnect"]?.status == 0)
            && (children["restore-disconnect"] == nil || children["restore-disconnect"]?.status == 0 && restoreDisconnected)
            && !nativeAudioRestored
            && (priorityRecoveryFailure == nil || originalConnectionEnded || restoreDisconnected)
        let nativeReplacement = recoverableFailure && nativeAudioRestored && lock.withLock { recoveryRequested }
        if nativeReplacement {
            message = "Ordinary Bluetooth audio replaced the LDAC connection. Retry LDAC to take over this output."
        }
        if recoverableFailure, !safe, !nativeAudioRestored, !hardFailure {
            message = (message ?? "LDAC stopped.") + " LDAC recovery cleanup could not be confirmed."
        }
        record("RECOVERY_READY safe=\(safe)")
        if let message {
            diagnose(message, stage: "cleanup", isFailure: true)
            record("COMPLETION_ERROR \(message)")
        }
        let publicMessage: String?
        if message == nil {
            publicMessage = nil
        } else if shutdownUnverified || connectorSettlementUnverified || (priorityPhase != .unused && priorityPhase != .removed) {
            publicMessage = String(localized: "LDAC did not stop completely.")
        } else if nativeReplacement {
            publicMessage = String(localized: "Another Bluetooth audio connection replaced LDAC. Try LDAC again.")
        } else {
            publicMessage = capturePermissionFailure ?? publicFailureMessage ?? String(localized: "The connection to the headphones was lost.")
        }
        var completion = Completion(message: publicMessage, canRetry: safe,
                                    requiresAttention: hardFailure || !recoverableFailure || !safe && !nativeAudioRestored || nativeReplacement,
                                    targetDisconnected: (originalConnectionEnded || restoreDisconnected) && !nativeAudioRestored,
                                    waitForReconnect: (originalConnectionEnded || targetUnavailableBeforeRestore) && !nativeAudioRestored)
        if capturePermissionMode == .checkOnly {
            if capturePermissionFailure != nil { completion.captureAccess = .permissionRequired }
            else if preflightCompleted && failure == nil { completion.captureAccess = .ready }
        }
        emit(.finished(completion))
    }

    static func beginDiagnostics(in directory: URL) throws -> FileHandle {
        let retention = try lockDiagnostics(at: directory.deletingLastPathComponent().appendingPathComponent("retention.lock"))
        defer { try? retention.close() }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        let active = try lockDiagnostics(at: directory.appendingPathComponent("active.lock"), nonblocking: true)
        try pruneDiagnostics(in: directory)
        return active
    }

    static func completeDiagnostics(in directory: URL, releasing active: FileHandle? = nil) throws {
        let retention = try lockDiagnostics(at: directory.deletingLastPathComponent().appendingPathComponent("retention.lock"))
        defer { try? retention.close() }
        try Data().write(to: directory.appendingPathComponent("completed"), options: .atomic)
        try active?.close()
        try pruneDiagnostics(in: directory)
    }

    private static func lockDiagnostics(at url: URL, nonblocking: Bool = false) throws -> FileHandle {
        let descriptor = Darwin.open(url.path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        guard flock(descriptor, LOCK_EX | (nonblocking ? LOCK_NB : 0)) == 0 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            try? handle.close()
            throw error
        }
        return handle
    }

    private static func pruneDiagnostics(in directory: URL) throws {
        let manager = FileManager.default
        let directories = try manager.contentsOfDirectory(at: directory.deletingLastPathComponent(),
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey])
        let inactive = directories.compactMap { candidate -> (url: URL, date: Date)? in
            guard candidate.lastPathComponent != directory.lastPathComponent,
                  UUID(uuidString: candidate.lastPathComponent) != nil,
                  let values = try? candidate.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey, .contentModificationDateKey]),
                  values.isDirectory == true, values.isSymbolicLink == false,
                  let directoryDate = values.contentModificationDate else { return nil }
            let completedDate = try? candidate.appendingPathComponent("completed")
                .resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            let activeURL = candidate.appendingPathComponent("active.lock")
            if manager.fileExists(atPath: activeURL.path) {
                guard let active = try? lockDiagnostics(at: activeURL, nonblocking: true) else { return nil }
                try? active.close()
            } else if completedDate == nil {
                return nil
            }
            let date = completedDate ?? directoryDate
            return (candidate, date)
        }.sorted { $0.date == $1.date ? $0.url.lastPathComponent > $1.url.lastPathComponent : $0.date > $1.date }
        for candidate in inactive.dropFirst(7) {
            let activeURL = candidate.url.appendingPathComponent("active.lock")
            let active: FileHandle?
            if manager.fileExists(atPath: activeURL.path) {
                active = try? lockDiagnostics(at: activeURL, nonblocking: true)
                if active == nil { continue }
            } else {
                active = nil
            }
            defer { try? active?.close() }
            try manager.removeItem(at: candidate.url)
        }
    }

    static func helperFailureSummary(_ line: String) -> String {
        let kind = line.split(separator: " ", maxSplits: 1).first.map(String.init) ?? "failure"
        if kind == "RAW_CHANNEL_OPEN" || kind == "RAW_CHANNEL_OPEN_OBSERVER" {
            var fields = [kind]
            if let role = LDACChannelGate.captures("(?:^| )role=(signaling|media)(?: |$)", line)?.first {
                fields.append("role=\(role)")
            }
            for key in ["available", "limit", "event", "time_ns"] {
                if let value = LDACChannelGate.captures("(?:^| )\(key)=([0-9]{1,20})(?: |$)", line)?.first {
                    fields.append("\(key)=\(value)")
                }
            }
            let types = "missing|number|null|string|data|array|dictionary|other"
            if let type = LDACChannelGate.captures("(?:^| )info_type=(\(types))(?: |$)", line)?.first {
                fields.append("info=\(type)")
            }
            for key in ["result", "psm", "cid", "mtu", "socket", "incoming"] {
                guard let type = LDACChannelGate.captures("(?:^| )\(key)_type=(\(types))(?: |$)", line)?.first else { continue }
                if type == "number" {
                    let number = "-?(?:[0-9]{1,20}(?:\\.[0-9]{1,17})?(?:e[+-]?[0-9]{1,3})?|inf|nan)"
                    if let value = LDACChannelGate.captures("(?:^| )\(key)_value=(\(number))(?: |$)", line)?.first {
                        fields.append("\(key)=\(value)")
                    } else { fields.append("\(key)=malformed") }
                } else { fields.append("\(key)=\(type)") }
            }
            return fields.joined(separator: " ")
        }
        guard ["NO_OPEN", "NO_PLAYBACK", "CONTROL_FAILED", "PCM_FAILED", "ENCODER_FAILED", "AUDIO_PERMISSION_FAILED",
               "PEER_COMMAND_UNSUPPORTED", "OPEN_INDETERMINATE", "TRANSPORT_CLOSE_UNCONFIRMED", "OWNED_CALLBACKS_LOST",
               "OPEN_CLEANUP_UNCONFIRMED", "MEDIA_CLOSE_UNCONFIRMED", "OWNED_CLOSE_UNCONFIRMED", "CONNECT_RETURN",
               "CONNECTION_CALLBACK", "ACL_OBSERVATION_FAILED", "NATIVE_AUDIO_UNCONFIRMED", "CONNECT_CANCEL_CLOSE",
               "CONNECT_CANCELED", "CONNECT_CANCELLATION_UNCONFIRMED", "CONNECT_TERMINAL_UNCONFIRMED",
               "CONNECT_LOCK_UNAVAILABLE", "AFTER", "RESPONSE_FAILED", "RESPONSE_REJECTED", "RESPONSE_ACCEPTED",
               "RESPONSE_FRAMING_REJECT", "UNMATCHED_RESPONSE_DISCARDED", "UNMATCHED_RESPONSE_FRAMING_UNSUPPORTED",
               "PEER_COMMAND_FRAMING_UNSUPPORTED", "CONFIGURATION_VERIFICATION_FAILED", "SIGNALING_COMPLETE",
               "NEGOTIATION_FAILED"].contains(kind) else { return "Unrecognized helper event" }
        var fields = [kind]
        if kind == "NEGOTIATION_FAILED", let stage = LDACChannelGate.captures("(?:^| )stage=([a-z]+)(?: |$)", line)?.first,
           ["discover", "capabilities", "configuration", "readback", "open", "media", "start", "playback", "close"].contains(stage) {
            fields.append("stage=\(stage)")
        }
        if let value = LDACChannelGate.captures("(?:^| )status=(0x[0-9a-f]{8}|-?[0-9]{1,20})(?: |$)", line)?.first {
            fields.append("status=\(value)")
        }
        if let value = LDACChannelGate.captures("(?:^| )transaction=([0-9]{1,2})(?: |$)", line)?.first,
           let transaction = Int(value), transaction < 16 {
            fields.append("transaction=\(transaction)")
        }
        for key in kind == "RESPONSE_REJECTED" ? ["signal", "error"] : ["signal"] {
            if let value = LDACChannelGate.captures("(?:^| )\(key)=([0-9a-f]{2})(?: |$)", line)?.first {
                fields.append("\(key)=\(value.uppercased())")
            }
        }
        for key in ["code", "errno", "openError", "closed", "error", "callback_status", "result", "length",
                    "raw_bytes", "received_bytes", "pending_bytes"] where key != "error" || kind != "RESPONSE_REJECTED" {
            if let value = LDACChannelGate.captures("(?:^| )\(key)=(-?[0-9]{1,20})(?: |$)", line)?.first {
                fields.append("\(key)=\(value)")
            }
        }
        for key in ["nil_channel", "pending", "indeterminate", "closeRequested", "parentEOF", "deadline",
                    "openPending", "openIndeterminate", "inputEOF", "callback", "connected", "disconnected",
                    "issued", "settled", "originalDisconnected", "retired", "canceled", "rejected", "framing_unconfirmed",
                    "marker_sent", "framing_uncertain", "owned_closed", "saved"] {
            if let value = LDACChannelGate.captures("(?:^| )\(key)=([01])(?: |$)", line)?.first {
                fields.append("\(key)=\(value)")
            }
        }
        if LDACChannelGate.captures("(?:^| )cleanup=(unconfirmed)(?: |$)", line) != nil {
            fields.append("cleanup=unconfirmed")
        }
        if let reason = LDACChannelGate.captures("(?:^| )reason=([a-z_-]+)(?: |$)", line)?.first,
           ["nonfinite", "encoder-reset", "encoder-init", "allocation", "ring-overflow", "persistent-degradation",
            "discard-counter-overflow", "packet-boundary", "sample-counter-overflow", "flush-limit",
            "flush-padding", "adaptive-quality", "manual-quality", "rate-prepare", "invalid-read-pipe", "read", "partial-frame",
            "classic-manager-unavailable", "classic-authorization-denied", "classic-initialization-incomplete",
            "classic-target-unavailable", "target_not_paired", "classic_manager_interface_unavailable",
            "classic_manager_not_ready", "classic_peer_interface_unavailable", "unexpected_peer_refresh_abi",
            "classic_peer_not_owned", "missing_or_invalid_fresh_acl_trigger", "canceled_or_owner_unavailable",
            "owned_peer_refresh_owner_mismatch", "owned_peer_refresh_invalid_reply", "owned_peer_refresh_not_connected",
            "owned_peer_refresh_update_failed", "unexpected-peer-refresh-interface", "owned-peer-refresh-owner-mismatch",
            "owned-peer-refresh-invalid-reply", "owned-peer-refresh-not-connected", "owned-peer-refresh-update-failed",
            "nil-channel-zero-status", "peer-selector", "query-selector", "reply-shape", "query-result",
            "state-shape", "state-value", "baseline-connected", "baseline-native-output-present",
            "original-connection-ended", "epoch-retired", "callback-without-fresh-acl", "output-inspection",
            "baseline-output-inspection"].contains(reason) {
            fields.append("reason=\(reason)")
        }
        return fields.joined(separator: " ")
    }

    static func signalingTraceLines(_ line: String) -> [String]? {
        let kind = line.split(separator: " ", maxSplits: 1).first.map(String.init) ?? ""
        if ["RESPONSE_FAILED", "RESPONSE_REJECTED", "RESPONSE_ACCEPTED", "RESPONSE_FRAMING_REJECT",
            "UNMATCHED_RESPONSE_DISCARDED", "UNMATCHED_RESPONSE_FRAMING_UNSUPPORTED", "PEER_COMMAND_FRAMING_UNSUPPORTED",
            "CONFIGURATION_VERIFICATION_FAILED", "SIGNALING_COMPLETE", "NEGOTIATION_FAILED"].contains(kind) {
            return [helperFailureSummary(line)]
        }
        guard kind == "RX" || kind == "TX_BEGIN" else { return nil }
        let direction = kind == "RX" ? "RX" : "TX"
        let timePattern = "([0-9]{1,12}(?:\\.[0-9]{1,6})?)"
        let prefix = kind == "RX"
            ? "^RX time=\(timePattern) channel=(?:0x[0-9a-f]+|\\(nil\\)) length=(-?[0-9]{1,10}) bytes=(.*)$"
            : "^TX_BEGIN time=\(timePattern) bytes=(.*)$"
        guard let values = LDACChannelGate.captures(prefix, line) else { return ["\(direction) malformed=1"] }
        var bytes = values.last!.split(separator: " ").map(String.init)
        let abbreviated = bytes.last == "..."
        if abbreviated { bytes.removeLast() }
        guard bytes.count <= (kind == "RX" ? 256 : 2570),
              bytes.allSatisfy({ $0.utf8.count == 2 && $0.utf8.allSatisfy { (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0) } }) else {
            return ["\(direction) malformed=1"]
        }
        let length = kind == "RX" ? Int(values[1])! : bytes.count
        guard kind == "RX" ? bytes.count == min(max(length, 0), 256) && abbreviated == (length > 256) : !abbreviated else {
            return ["\(direction) malformed=1"]
        }
        let retained = min(bytes.count, 256)
        var result: [String] = []
        for offset in stride(from: 0, to: retained, by: 32) {
            let payload = bytes[offset..<min(offset + 32, retained)].map { $0.uppercased() }.joined(separator: " ")
            result.append("\(direction) time=\(values[0]) length=\(length) offset=\(offset) bytes=\(payload)")
        }
        if retained == 0 { result.append("\(direction) time=\(values[0]) length=\(length)") }
        if length > retained { result.append("\(direction) time=\(values[0]) omitted_bytes=\(length - retained)") }
        return result
    }

    static func senderTimingSummary(_ line: String) -> String? {
        let fields = ["serviceMean", "serviceMax", "sendMax", "waitMax", "localStallMax", "debtMax", "debt"]
            .map { "\($0)=[0-9]+\\.[0-9]{6}" }.joined(separator: " ")
        return LDACChannelGate.captures("^SENDER_TIMING packets=[0-9]+ waits=[0-9]+ (\(fields)) clock=uptime-raw$", line)?.first
    }

    private func diagnose(_ message: String, stage: String? = nil, isFailure: Bool = false) {
        if let stage { diagnosticStage = stage }
        let detail = message.hasPrefix("PCM_FAILED ") ? Self.helperFailureSummary(message) : message
        emit(.diagnostic(Diagnostic(stage: diagnosticStage, detail: detail, isFailure: isFailure)))
        if isFailure {
            if !signalingTraceReported, !signalingTrace.isEmpty {
                signalingTraceReported = true
                if omittedSignalingTraceLines > 0 {
                    emit(.diagnostic(Diagnostic(stage: "signaling trace", detail: "Earlier trace lines omitted=\(omittedSignalingTraceLines)")))
                }
                for line in signalingTrace { emit(.diagnostic(Diagnostic(stage: "signaling trace", detail: line))) }
            }
            if let lastSenderTiming { emit(.diagnostic(Diagnostic(stage: "sender timing (seconds)", detail: lastSenderTiming))) }
            let readiness = "preflight=\(preflightCompleted) armed=\(signalingArmed != nil) acl=\(connected) connector=\(connectorReady) signal=\(signalingGate.opened) media=\(mediaGate.opened) capture=\(captureReady) pcm=\(pcmReady) start=\(startAccepted) priority=\(priorityPhase) active=\(active)"
            emit(.diagnostic(Diagnostic(stage: "readiness", detail: readiness)))
            let statuses = children.keys.sorted().map { name in
                "\(name)=\(children[name]?.exitCode.map(String.init) ?? children[name]?.status.map { "signal-status:\($0)" } ?? "running")"
            }
            emit(.diagnostic(Diagnostic(stage: "helper exits", detail: statuses.isEmpty ? "No helpers launched" : statuses.joined(separator: " "))))
        }
    }

    private func record(_ line: String) {
        let data = Data("\(Date().timeIntervalSince1970) \(line)\n".utf8)
        if loggedBytes + data.count > 8 * 1024 * 1024 {
            do {
                try log?.truncate(atOffset: 0)
                try log?.seek(toOffset: 0)
                loggedBytes = 0
            } catch { return }
        }
        do {
            try log?.write(contentsOf: data)
            loggedBytes += data.count
        } catch {}
    }
}

struct LDACChannelGate {
    private(set) var cid: Int?
    private(set) var opened = false
    private(set) var closed = false
    private(set) var mtu: Int?

    mutating func owned(_ line: String) throws {
        if line.hasPrefix("OWNED_OPEN") {
            guard !opened, !closed,
                  let values = Self.captures("^OWNED_OPEN CID=([0-9a-f]+) outgoingMTU=([0-9]+)$", line),
                  let value = Int(values[0], radix: 16), (1...65535).contains(value),
                  let outgoingMTU = Int(values[1]), (2...65535).contains(outgoingMTU) else {
                throw LDACSessionError("The audio helper reported an invalid or repeated owned channel.")
            }
            cid = value
            mtu = outgoingMTU
            opened = true
        } else if line.hasPrefix("OWNED_CLOSED") {
            guard opened, !closed,
                  let values = Self.captures("^OWNED_CLOSED CID=([0-9a-f]+)$", line),
                  Int(values[0], radix: 16) == cid else {
                throw LDACSessionError("The audio helper reported an unmatched or repeated owned channel closure.")
            }
            closed = true
        }
    }

    static func addressPattern(_ address: String) -> String {
        NSRegularExpression.escapedPattern(for: address) + "(?:\\s+\"[^\"\\n]*\"(?:\\s+-\\s+\"[^\"\\n]*\")?)?"
    }

    static func captures(_ pattern: String, _ line: String) -> [String]? {
        let expression = try! NSRegularExpression(pattern: pattern, options: .caseInsensitive)
        guard let match = expression.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else { return nil }
        return (1..<match.numberOfRanges).map {
            Range(match.range(at: $0), in: line).map { String(line[$0]) } ?? ""
        }
    }
}

final class LDACNativeChild {
    let pid: pid_t
    let output: Int32
    private var input: Int32
    private var pending = Data()
    private var buffer = [UInt8](repeating: 0, count: 65_536)
    private(set) var status: Int32?
    private(set) var outputEnded = false
    var finished: Bool { status != nil && outputEnded }
    var exitCode: Int32? {
        guard let status, status & 0x7F == 0 else { return nil }
        return (status >> 8) & 0xFF
    }

    init(executable: URL, arguments: [String], inheritedPCM: Int32?, blockStopSignals: Bool = false, mergeDiagnostics: Bool = true) throws {
        var incoming: [Int32] = [0, 0]
        var outgoing: [Int32] = [0, 0]
        guard pipe(&incoming) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard pipe(&outgoing) == 0 else {
            for fd in incoming { Darwin.close(fd) }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard fcntl(incoming[1], F_SETNOSIGPIPE, 1) != -1,
              fcntl(incoming[1], F_SETFL, O_NONBLOCK) != -1,
              fcntl(outgoing[0], F_SETFL, O_NONBLOCK) != -1 else {
            let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            for fd in incoming + outgoing { Darwin.close(fd) }
            throw error
        }
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attributes)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attributes)
        }
        var signalMask = sigset_t()
        sigemptyset(&signalMask)
        if blockStopSignals {
            sigaddset(&signalMask, SIGINT)
            sigaddset(&signalMask, SIGTERM)
        }
        posix_spawnattr_setsigmask(&attributes, &signalMask)
        posix_spawnattr_setpgroup(&attributes, 0)
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_SETPGROUP))
        posix_spawn_file_actions_adddup2(&actions, incoming[0], STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&actions, outgoing[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&actions, mergeDiagnostics ? outgoing[1] : STDERR_FILENO, STDERR_FILENO)
        if let inheritedPCM { posix_spawn_file_actions_adddup2(&actions, inheritedPCM, 3) }
        var strings = ([executable.path] + arguments).map { strdup($0) }
        strings.append(nil)
        var environment = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") }
        environment.append(nil)
        defer {
            for string in strings { free(string) }
            for string in environment { free(string) }
        }
        var identifier: pid_t = 0
        let result = posix_spawn(&identifier, executable.path, &actions, &attributes, &strings, &environment)
        Darwin.close(incoming[0])
        Darwin.close(outgoing[1])
        guard result == 0 else {
            Darwin.close(incoming[1])
            Darwin.close(outgoing[0])
            throw POSIXError(POSIXErrorCode(rawValue: result) ?? .EIO)
        }
        pid = identifier
        input = incoming[1]
        output = outgoing[0]
    }

    func readLines() throws -> [String] {
        guard !outputEnded else { return [] }
        let count = Darwin.read(output, &buffer, buffer.count)
        if count == 0 { outputEnded = true }
        else if count < 0 {
            if errno != EAGAIN && errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        } else { pending.append(contentsOf: buffer.prefix(count)) }
        var lines: [String] = []
        while let newline = pending.firstIndex(of: 0x0A) {
            let line = pending.prefix(upTo: newline)
            pending.removeSubrange(...newline)
            guard line.count <= 8192 else { throw LDACSessionError("An audio helper returned an oversized status line.") }
            lines.append(String(decoding: line, as: UTF8.self))
        }
        if pending.count > 8192 {
            pending = Data()
            throw LDACSessionError("An audio helper returned an unterminated status line.")
        }
        if outputEnded && !pending.isEmpty {
            lines.append(String(decoding: pending, as: UTF8.self))
            pending = Data()
        }
        return lines
    }

    func send(_ line: String) throws {
        let data = Data((line + "\n").utf8)
        let sent = data.withUnsafeBytes { Darwin.write(input, $0.baseAddress, data.count) }
        guard sent == data.count else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPIPE) }
    }

    func reap() {
        guard status == nil else { return }
        var value: Int32 = 0
        if waitpid(pid, &value, WNOHANG) == pid {
            status = value == 0 ? 0 : value
            kill(-pid, SIGKILL)
        }
    }

    func signal(_ value: Int32) {
        if status == nil { kill(pid, value) }
    }

    func wait() {
        guard status == nil else { return }
        var value: Int32 = 0
        while waitpid(pid, &value, 0) < 0 && errno == EINTR {}
        status = value == 0 ? 0 : value
        kill(-pid, SIGKILL)
    }

    func closeInput() {
        if input >= 0 { Darwin.close(input); input = -1 }
    }

    deinit {
        closeInput()
        Darwin.close(output)
    }
}

private struct LDACSessionError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}
#endif
