import SwiftUI

enum Lane: Int, CaseIterable {
    case client, browser, server, auth

    var title: String {
        switch self {
        case .client: "Client"
        case .browser: "Browser"
        case .server: "MCP Server"
        case .auth: "Authorization Server"
        }
    }

    var color: Color {
        switch self {
        case .client: .teal
        case .browser: .indigo
        case .server: .brown
        case .auth: .purple
        }
    }

    func x(in width: CGFloat) -> CGFloat { width * (CGFloat(rawValue) + 0.5) / CGFloat(Lane.allCases.count) }
}

extension StepKind {
    /// Lanes the request passes through, in order.
    var route: [Lane] {
        switch self {
        case .unauthenticated, .resourceMetadata, .initialize, .initialized, .toolsList: [.client, .server]
        case .authServerMetadata, .registration, .token, .refresh: [.client, .auth]
        case .authorize: [.client, .browser, .auth]
        case .callback: [.auth, .browser, .client]
        }
    }

    /// Lanes the response passes through. Responses to the browser are not visible to us.
    var responseRoute: [Lane] {
        switch self {
        case .authorize: []
        case .callback: [.client, .browser]
        default: route.reversed()
        }
    }
}

extension HTTPExchange.Status {
    var color: Color {
        switch self {
        case .running: .blue
        case .passed: .green
        case .warning: .orange
        case .failed: .red
        }
    }

    var label: String {
        switch self {
        case .running: "running"
        case .passed: "passed"
        case .warning: "passed with warnings"
        case .failed: "failed"
        }
    }

    var symbol: String {
        switch self {
        case .running: "circle.dotted"
        case .passed: "checkmark.circle.fill"
        case .warning: "exclamationmark.triangle.fill"
        case .failed: "xmark.octagon.fill"
        }
    }
}

struct SequenceDiagram: View {
    @Bindable var runner: FlowRunner

    var body: some View {
        VStack(spacing: 0) {
            header
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(spacing: 0) {
                        ForEach(Array(runner.steps.enumerated()), id: \.element.id) { index, step in
                            Button { runner.selection = step.id } label: {
                                DiagramRow(number: index + 1, title: step.title, kind: step.kind, step: step,
                                           selected: runner.selection == step.id)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Step \(index + 1), \(step.title), \(step.status.label)")
                            .id(step.id)
                        }
                        ForEach(Array(runner.upcoming.enumerated()), id: \.offset) { index, kind in
                            DiagramRow(number: runner.steps.count + index + 1,
                                       title: kind.title((runner.state?.config ?? runner.config).version), kind: kind)
                                .accessibilityElement()
                                .accessibilityLabel("Upcoming: \(kind.title(runner.config.version))")
                        }
                    }
                    .padding(.bottom, 24)
                }
                .onChange(of: runner.steps.last?.id) { _, id in
                    if let id { withAnimation { proxy.scrollTo(id, anchor: .center) } }
                }
            }
        }
    }

    private var header: some View {
        HStack(spacing: 0) {
            ForEach(Lane.allCases, id: \.self) { lane in
                Text(lane.title)
                    .font(.headline)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 130, minHeight: 44)
                    .overlay { RoundedRectangle(cornerRadius: 8).stroke(lane.color, lineWidth: 2) }
                    .padding(.horizontal, 6)
                    .frame(maxWidth: .infinity)
            }
        }
        .padding(.vertical, 12)
        .background(.background)
    }
}

private struct DiagramRow: View {
    let number: Int
    let title: String
    let kind: StepKind
    var step: FlowStep?
    var selected = false

    private let requestY: CGFloat = 50
    private let responseY: CGFloat = 76

    private var color: Color { step?.status.color ?? .secondary.opacity(0.6) }
    private var running: Bool { step?.running ?? false }

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            ZStack(alignment: .topLeading) {
                TimelineView(.animation(paused: !running)) { timeline in
                    Canvas { context, size in
                        draw(context, size, phase: -timeline.date.timeIntervalSinceReferenceDate * 24)
                    }
                }
                titleLabel
                    .position(x: middle(kind.route, width), y: 22)
                if let response = responseLabel {
                    Text(response)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(color)
                        .padding(.horizontal, 6)
                        .background(.background)
                        .position(x: middle(kind.responseRoute, width), y: responseY)
                }
            }
        }
        .frame(height: 100)
        .background { if selected { Color.accentColor.opacity(0.12) } }
        .contentShape(Rectangle())
    }

    private var titleLabel: some View {
        HStack(spacing: 5) {
            if let step { Image(systemName: step.status.symbol).foregroundStyle(color) }
            Text("\(number). \(title)")
                .fontWeight(step == nil ? .regular : .medium)
                .foregroundStyle(step == nil ? .secondary : .primary)
        }
        .font(.callout)
        .lineLimit(1)
        .fixedSize()
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(.background, in: .rect(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).stroke(color.opacity(0.7)) }
    }

    private var responseLabel: String? {
        guard !kind.responseRoute.isEmpty, let status = step?.response?.status else { return nil }
        return "\(status)"
    }

    private func middle(_ lanes: [Lane], _ width: CGFloat) -> CGFloat {
        guard let first = lanes.first, let last = lanes.last else { return width / 2 }
        return (first.x(in: width) + last.x(in: width)) / 2
    }

    private func draw(_ context: GraphicsContext, _ size: CGSize, phase: CGFloat) {
        for lane in Lane.allCases {
            let x = lane.x(in: size.width)
            context.fill(Path(CGRect(x: x - 0.75, y: 0, width: 1.5, height: size.height)), with: .color(lane.color.opacity(0.35)))
            if kind.route.contains(lane) {
                let bar = CGRect(x: x - 5, y: requestY - 10, width: 10, height: responseY - requestY + 20)
                context.fill(Path(roundedRect: bar, cornerRadius: 2), with: .color(lane.color.opacity(step == nil ? 0.35 : 1)))
            }
        }
        arrows(context, size, kind.route, requestY, dashed: step == nil || running, phase: running ? phase : 0)
        if step == nil || step?.response != nil {
            arrows(context, size, kind.responseRoute, responseY, dashed: step == nil, phase: 0)
        }
    }

    private func arrows(_ context: GraphicsContext, _ size: CGSize, _ lanes: [Lane], _ y: CGFloat, dashed: Bool, phase: CGFloat) {
        for (from, to) in zip(lanes, lanes.dropFirst()) {
            let direction: CGFloat = to.rawValue > from.rawValue ? 1 : -1
            let start = from.x(in: size.width) + 7 * direction
            let tip = to.x(in: size.width) - 7 * direction
            var line = Path()
            line.move(to: CGPoint(x: start, y: y))
            line.addLine(to: CGPoint(x: tip - 7 * direction, y: y))
            let style = StrokeStyle(lineWidth: running ? 2.5 : 1.5, dash: dashed ? [6, 5] : [], dashPhase: phase)
            context.stroke(line, with: .color(color), style: style)
            var head = Path()
            head.move(to: CGPoint(x: tip, y: y))
            head.addLine(to: CGPoint(x: tip - 9 * direction, y: y - 5))
            head.addLine(to: CGPoint(x: tip - 9 * direction, y: y + 5))
            head.closeSubpath()
            context.fill(head, with: .color(color))
        }
    }
}
