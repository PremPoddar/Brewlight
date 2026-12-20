import Foundation
import Observation

/// One brew invocation tracked in the Activity panel.
@MainActor @Observable
final class BrewOperation: Identifiable {
    enum State: Equatable {
        case queued, running, succeeded, failed(Int32), cancelled

        var isFinished: Bool {
            switch self {
            case .succeeded, .failed, .cancelled: true
            default: false
            }
        }
    }

    let id = UUID()
    let title: String
    let args: [String]
    let packages: [String]
    let isMutating: Bool
    var state: State = .queued
    var phase: OperationPhase = .queued
    /// The package brew last named, used to say "Downloading hello…" instead of just "Downloading…".
    var subject: String?
    var percent: Double?
    private(set) var log: [OutputLine] = []
    var needsTerminal = false
    /// Things in the output the user should act on (e.g. untrusted taps).
    private(set) var notices: [OperationNotice] = []
    @ObservationIgnored private var classifier = LogClassifier()
    @ObservationIgnored private var detector = NoticeDetector()

    /// Adds a line, classifying it once. Returns a notice if this line completed one.
    @discardableResult
    func append(_ line: OutputLine) -> OperationNotice? {
        var l = line
        l.kind = classifier.classify(line.text)
        log.append(l)
        return record(detector.feed(line.text))
    }

    /// Ends output; returns a notice still being collected.
    func finishOutput() -> OperationNotice? { record(detector.flush()) }

    /// Awaits completion (queued → running → succeeded/failed/cancelled), polled like the
    /// app's other main-actor waiters; the caller may watch `state` for the outcome.
    func waitUntilFinished() async {
        while !state.isFinished { try? await Task.sleep(for: .milliseconds(100)) }
    }

    func replaceLog(_ lines: [OutputLine]) {
        log = []
        for l in lines { append(l) }
    }

    private func record(_ notice: OperationNotice?) -> OperationNotice? {
        guard let notice, !notices.contains(notice) else { return nil }
        notices.append(notice)
        return notice
    }
    let queuedAt = Date()
    var startedAt: Date?
    var finishedAt: Date?

    init(title: String, args: [String], packages: [String], isMutating: Bool) {
        self.title = title
        self.args = args
        self.packages = packages
        self.isMutating = isMutating
    }

    var command: String { "brew " + args.joined(separator: " ") }
    var duration: TimeInterval? {
        guard let s = startedAt else { return nil }
        return (finishedAt ?? .now).timeIntervalSince(s)
    }
    /// Phase with the package name when brew gave one; a single-package command always has one.
    var statusLabel: String {
        phase.label(subject: subject ?? (packages.count == 1 ? packages.first : nil))
    }
    /// Status for one package in a multi-package command: don't name another package.
    func statusLabel(for token: String) -> String {
        guard let subject, subject != token, !subject.hasSuffix("/" + token) else { return statusLabel }
        return phase.label
    }
    /// Download percentage as text while a download is in progress.
    var percentText: String? {
        guard phase == .downloading, let percent else { return nil }
        return "\(Int(percent * 100))%"
    }
    /// Status label with the download percentage, when one is known.
    var statusLabelWithPercent: String {
        guard let percentText else { return statusLabel }
        return "\(statusLabel) \(percentText)"
    }
    /// Per-package status; only append the percentage when it belongs to this package.
    func statusLabelWithPercent(for token: String) -> String {
        let base = statusLabel(for: token)
        let ownsPercent = packages.count == 1 || subject.map { $0 == token || $0.hasSuffix("/" + token) } ?? false
        guard ownsPercent, let percentText else { return base }
        return "\(base) \(percentText)"
    }
    var statusText: String {
        switch state {
        case .queued: String(localized: "Queued")
        case .running: statusLabelWithPercent
        case .succeeded: String(localized: "Done in \(Int(duration ?? 0))s")
        case .failed(let c): String(localized: "Failed (exit \(c))")
        case .cancelled: String(localized: "Cancelled")
        }
    }
    /// Commands that fetch bottles or casks, and so want a terminal for Homebrew's
    /// download progress bars.
    var usesDownloadTerminal: Bool {
        guard isMutating else { return false }
        switch args.first {
        case "install", "upgrade", "reinstall", "fetch": return true
        case "bundle": return args.dropFirst().first == "install"
        default: return false
        }
    }
    /// Whether this operation is installing, upgrading or removing the given package token.
    func covers(_ token: String) -> Bool {
        packages.contains { $0 == token || $0.hasSuffix("/" + token) }
    }
    func applyProgress(_ u: ProgressParser.Update) {
        if let p = u.phase {
            phase = p
            // A new heading starts a new step, so any percentage from the previous one is stale.
            if u.percent == nil { percent = nil }
        }
        if let subject = u.subject { self.subject = subject }
        // Percentages come from download progress bars; don't let a later one
        // (e.g. an installer's own progress) flip the phase back to downloading.
        if let pct = u.percent, phase == .starting || phase == .downloading {
            phase = .downloading
            percent = pct
        }
    }
    var errorLines: [String] { log.filter { $0.kind == .error }.map(\.text) }
    var fullLog: String { log.map(\.text).joined(separator: "\n") }

    var bugReport: String {
        """
        Command: \(command)
        Result: \(state)
        Brewlight \(AppInfo.version) (\(AppInfo.build)) · \(ProcessInfo.processInfo.operatingSystemVersionString)

        \(log.suffix(80).map(\.text).joined(separator: "\n"))
        """
    }
}

/// Runs brew commands. Mutating operations go through a strict FIFO queue because Homebrew
/// holds a global lock; read-only commands run immediately alongside.
@MainActor @Observable
final class OperationCenter {
    private(set) var operations: [BrewOperation] = []
    private var runner: (any BrewRunning)?
    private var queueTask: Task<Void, Never>?
    private var pending: [BrewOperation] = []
    /// Called on the main actor when an operation finishes (refresh state, record history).
    var onFinish: ((BrewOperation) -> Void)?
    /// Called when brew's output contains something the user should act on.
    var onNotice: ((BrewOperation, OperationNotice) -> Void)?

    /// Seconds without any output after which an operation is assumed stuck (e.g. a hidden prompt).
    var stallTimeout: TimeInterval = 15 * 60

    var running: BrewOperation? { operations.first { $0.state == .running && $0.isMutating } }
    var active: [BrewOperation] { operations.filter { !$0.state.isFinished } }
    var hasActive: Bool { !active.isEmpty }

    /// Overall progress for the toolbar ring: running op's percent, or indeterminate.
    var overallProgress: Double? {
        guard let r = running else { return nil }
        return r.percent
    }

    func configure(runner: any BrewRunning) { self.runner = runner }

    @discardableResult
    func enqueue(_ title: String, _ args: [String], packages: [String] = [], mutating: Bool = true) -> BrewOperation {
        let op = BrewOperation(title: title, args: args, packages: packages, isMutating: mutating)
        operations.insert(op, at: 0)
        if mutating {
            pending.append(op)
            pumpQueue()
        } else {
            Task { await execute(op) }
        }
        return op
    }

    func cancel(_ op: BrewOperation) {
        if op.state == .queued {
            pending.removeAll { $0.id == op.id }
            op.state = .cancelled
            op.finishedAt = .now
            return
        }
        guard op.state == .running, let runner else { return }
        let args = op.args
        Task { await runner.cancel(args) }
        cancelledIDs.insert(op.id)
        streamTasks[op.id]?.cancel()
    }

    func cancelAll() {
        for op in active { cancel(op) }
    }

    func retry(_ op: BrewOperation) {
        enqueue(op.title, op.args, packages: op.packages, mutating: op.isMutating)
    }

    func clearFinished() {
        operations.removeAll { $0.state.isFinished }
    }

    // MARK: Execution

    private var cancelledIDs: Set<UUID> = []
    private var streamTasks: [UUID: Task<Void, Never>] = [:]

    private func pumpQueue() {
        guard queueTask == nil else { return }
        queueTask = Task {
            while !pending.isEmpty {
                let op = pending.removeFirst()
                await execute(op)
            }
            queueTask = nil
        }
    }

    private func execute(_ op: BrewOperation) async {
        guard let runner else {
            op.state = .failed(-1)
            op.append(OutputLine(stream: .stderr, text: String(localized: "Error: Homebrew is not available.")))
            return
        }
        op.state = .running
        op.phase = .starting
        op.startedAt = .now
        var lastOutput = Date()
        var status: Int32 = -1

        let watchdog = Task { [stallTimeout] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(10))
                if Date().timeIntervalSince(lastOutput) > stallTimeout {
                    op.append(OutputLine(stream: .stderr, text: String(localized: "Error: No output for a long time. It may be waiting for input it can't get; cancelling.")))
                    op.needsTerminal = true
                    self.cancel(op)
                    return
                }
            }
        }

        let task = Task {
            for await event in runner.stream(op.args, extraEnv: [:], tty: op.usesDownloadTerminal) {
                switch event {
                case .line(let line):
                    lastOutput = .now
                    if let notice = op.append(line) { self.onNotice?(op, notice) }
                    let u = ProgressParser.parse(line.text)
                    op.applyProgress(u)
                    if u.needsTerminal { op.needsTerminal = true }
                case .exit(let s):
                    status = s
                }
            }
        }
        streamTasks[op.id] = task
        await task.value
        watchdog.cancel()
        streamTasks[op.id] = nil

        if let notice = op.finishOutput() { onNotice?(op, notice) }
        op.finishedAt = .now
        if cancelledIDs.remove(op.id) != nil {
            op.state = .cancelled
        } else {
            op.state = status == 0 ? .succeeded : .failed(status)
        }
        op.phase = .done
        op.percent = op.state == .succeeded ? 1 : op.percent
        onFinish?(op)
    }
}
