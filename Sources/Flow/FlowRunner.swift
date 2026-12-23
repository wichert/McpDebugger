import AppKit
import Observation

@dynamicMemberLookup
struct FlowStep: Identifiable {
    let kind: StepKind
    /// State from before this step ran, so that a retry can go back to it.
    let before: FlowState
    var exchange: HTTPExchange
    var overridden = false

    var id: HTTPExchange.ID { exchange.id }
    var canContinueAnyway: Bool { exchange.status == .failed && exchange.outcome.next != nil && !overridden }

    subscript<T>(dynamicMember path: KeyPath<HTTPExchange, T>) -> T { exchange[keyPath: path] }
}

enum Pane: String, CaseIterable { case authorization = "Authorization", tools = "Tools" }

@MainActor @Observable
final class FlowRunner {
    var config: FlowConfig { didSet { save() } }
    private(set) var steps: [FlowStep] = []
    private(set) var state: FlowState?
    var selection: FlowStep.ID?
    var pane = Pane.authorization
    let tools = ToolRunner()

    private var task: Task<Void, Never>?
    private var runAll = false
    private let openBrowser: @MainActor (URL) -> Void
    private let defaults: UserDefaults?

    init(config: FlowConfig? = nil, defaults: UserDefaults? = .standard,
         openBrowser: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        let saved = defaults?.data(forKey: "config").flatMap { try? JSONDecoder().decode(FlowConfig.self, from: $0) }
        self.config = config ?? saved ?? FlowConfig()
        self.defaults = defaults
        self.openBrowser = openBrowser
        tools.tokensChanged = { [weak self] in self?.state?.tokens = $0 }
    }

    private func save() {
        defaults?.set(try? JSONEncoder().encode(config), forKey: "config")
    }

    // MARK: Status

    var isRunning: Bool { steps.contains(where: \.running) }
    var isComplete: Bool { state != nil && state?.next == nil }
    private var isBlocked: Bool { steps.last.map { $0.status == .failed && !$0.overridden } ?? false }
    var canAdvance: Bool { !isRunning && !isBlocked && config.problem == nil }
    var selectedStep: FlowStep? { steps.first { $0.id == selection } }

    /// Steps still to come, for the greyed-out part of the diagram.
    var upcoming: [StepKind] {
        let config = state?.config ?? config
        let sequence = StepKind.sequence(for: config)
        guard let last = steps.last else { return sequence }
        let pending = last.canContinueAnyway ? last.outcome.next : state
        guard let next = pending?.next else { return [] }
        // A refresh is not part of the usual sequence: it comes before the step it repeats.
        let refreshing = next == .refresh
        guard let index = sequence.firstIndex(of: refreshing ? pending?.resumeAfterRefresh ?? .toolsList : next) else { return [] }
        let remaining = (refreshing ? [StepKind.refresh] : []) + Array(sequence[index...])
        // While a step runs, or has failed for good, the state still points at that step.
        let isCurrent = last.running || (isBlocked && !last.canContinueAnyway)
        return Array(remaining.dropFirst(isCurrent ? 1 : 0))
    }

    // MARK: Actions

    func nextStep() { start(all: false) }
    func runToEnd() { start(all: true) }

    private func start(all: Bool) {
        guard canAdvance else { return }
        runAll = all
        launch { [self] in
            if state == nil || isComplete {
                leaveTools()
                steps = []
                state = FlowState(config: config)
            }
            await run()
        }
    }

    func stop() { task?.cancel() }

    func reset() {
        launch { [self] in
            leaveTools()
            steps = []
            state = nil
            selection = nil
        }
    }

    /// Goes back to the moment before this step, drops everything after it, and sends the
    /// same request again. A callback can only be repeated by reopening the browser.
    func retry(_ id: FlowStep.ID) {
        runAll = false
        launch { [self] in
            leaveTools()
            await rewind(to: id)
        }
    }

    /// Fetches the tools again while the Tools pane stays open. If that fails, the diagram
    /// shows why.
    func refreshTools() {
        guard isComplete, !tools.isRunning, let first = steps.first(where: { $0.kind == .toolsList }) else { return }
        runAll = true
        launch { [self] in
            await rewind(to: first.id)
            if !isComplete { leaveTools() }
        }
    }

    private func rewind(to id: FlowStep.ID) async {
        guard var index = steps.firstIndex(where: { $0.id == id }) else { return }
        if steps[index].kind == .callback, index > 0 { index -= 1 }
        var before = steps[index].before
        // The session goes on here, and IDs may not be used twice within a session.
        if steps[index].kind == .toolsList { before.listID = max(tools.nextID, (state?.listID ?? 0) + 1) }
        // Use the newest token: the old one may have expired, and with a rotated refresh token it may be the only one that works.
        if steps[index].kind.usesAccessToken, let latest = state?.tokens, !latest.access.isEmpty {
            before.tokens = latest
            before.refreshTried = false
        }
        state = before
        steps.removeSubrange(index...)
        await run()
    }

    private func leaveTools() {
        tools.clear()
        pane = .authorization
    }

    func continueAnyway(_ id: FlowStep.ID) {
        guard let last = steps.last, last.id == id, last.canContinueAnyway else { return }
        launch { [self] in
            guard let index = steps.firstIndex(where: { $0.id == id }) else { return }
            steps[index].overridden = true
            state = steps[index].outcome.next
            await run()
        }
    }

    /// Waits for the current work to finish. Used by the tests.
    func settle() async { await task?.value }

    /// Cancels the current work, waits until it has wound down, then starts the new work.
    private func launch(_ work: @escaping @MainActor () async -> Void) {
        let previous = task
        previous?.cancel()
        task = Task {
            await previous?.value
            await work()
        }
    }

    // MARK: Execution

    private func run() async {
        await advance()
        if isComplete, let state { tools.load(state) }
    }

    private func advance() async {
        repeat {
            guard let current = state, let kind = current.next else { return }
            let succeeded = kind == .authorize ? await authorize(current) : await exchange(kind, current)
            guard succeeded else { return }
        } while runAll && !Task.isCancelled
    }

    private func exchange(_ kind: StepKind, _ current: FlowState) async -> Bool {
        let id = append(kind, current, FlowRequests.request(for: kind, current))
        guard let request = FlowRequests.request(for: kind, current) else {
            return finish(id, Outcome().stopped("This request cannot be built from the data so far."))
        }
        do {
            let response = try await HTTPExchange.perform(request, proxyLocalhost: current.config.proxyLocalhost) { update(id, $0) }
            return finish(id, FlowMachine.apply(response, to: current))
        } catch {
            return finish(id, HTTPExchange.failure(error))
        }
    }

    /// Opens the browser and waits for the callback. These are two steps in the diagram, but
    /// the listener has to be up before the browser opens.
    private func authorize(_ current: FlowState) async -> Bool {
        let request = FlowRequests.request(for: .authorize, current)
        let browserStep = append(.authorize, current, request)
        guard let request, let redirect = URL(string: current.config.redirectURI) else {
            return finish(browserStep, Outcome().stopped("The authorization URL cannot be built from the data so far."))
        }
        let proxy = await ProxyResolver.proxy(for: request.url)
        update(browserStep) { $0.transport.proxy = proxy }

        let listener: CallbackListener
        do {
            listener = try CallbackListener(redirect: redirect)
            try await listener.start()
            try Task.checkCancellation()
        } catch {
            return finish(browserStep, HTTPExchange.failure(error))
        }
        defer { listener.stop() }

        var opened = Outcome()
        opened.note("Opened in your default browser. The responses there are not visible to this app.")
        opened.next = current
        _ = finish(browserStep, opened)
        openBrowser(request.url)

        var waiting = current
        waiting.next = .callback
        state = waiting
        let callbackStep = append(.callback, waiting, nil)
        do {
            let callback = try await listener.callback()
            try Task.checkCancellation()
            update(callbackStep) {
                $0.request = callback
                $0.response = HTTPResponseRecord(
                    status: 200, headers: [Parameter("Content-Type", "text/html; charset=utf-8")], body: CallbackListener.page)
            }
            let parameters = FormEncoding.decode(callback.url.query(percentEncoded: true) ?? "")
            return finish(callbackStep, FlowMachine.applyCallback(parameters, to: waiting))
        } catch {
            return finish(callbackStep, HTTPExchange.failure(error))
        }
    }

    private func append(_ kind: StepKind, _ before: FlowState, _ request: HTTPRequestSpec?) -> FlowStep.ID {
        var title = kind.title(before.config.version)
        if kind == .toolsList, !before.toolsCursors.isEmpty { title += ", page \(before.toolsCursors.count + 1)" }
        let step = FlowStep(kind: kind, before: before, exchange: HTTPExchange(title: title, request: request))
        steps.append(step)
        selection = step.id
        return step.id
    }

    private func update(_ id: FlowStep.ID, _ change: (inout HTTPExchange) -> Void) {
        if let index = steps.firstIndex(where: { $0.id == id }) { change(&steps[index].exchange) }
    }

    /// Stores the outcome. Returns whether the flow may go on by itself.
    private func finish(_ id: FlowStep.ID, _ outcome: Outcome) -> Bool {
        update(id) {
            $0.outcome = outcome
            $0.running = false
        }
        guard !outcome.failed, let next = outcome.next else { return false }
        state = next
        return true
    }
}
