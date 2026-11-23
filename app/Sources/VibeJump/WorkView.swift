import SwiftUI

/// The Tasks and Subagents boxes under a card's header.
struct WorkSections: View {
    let work: SessionWork
    let cardId: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let summary = work.taskSummary {
                WorkBox(title: "Tasks", detail: "(\(summary))", symbol: nil) {
                    ForEach(work.tasks) { task in
                        TaskRow(task: task)
                    }
                }
                .reportFrame("tasks:\(cardId)")
            }
            if !work.subagents.isEmpty {
                WorkBox(title: "Subagents", detail: "(\(work.subagents.count))", symbol: "arrow.triangle.branch") {
                    TimelineView(.periodic(from: .now, by: 1)) { context in
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(work.subagents) { run in
                                SubagentRow(run: run, now: context.date)
                            }
                        }
                    }
                }
                .reportFrame("subagents:\(cardId)")
            }
        }
    }
}

private struct WorkBox<Content: View>: View {
    let title: String
    let detail: String
    let symbol: String?
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                if let symbol { Image(systemName: symbol).font(.caption).foregroundStyle(.secondary) }
                Text(title).font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                Text(detail).font(.caption).foregroundStyle(.tertiary)
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.05)))
    }
}

private struct TaskRow: View {
    let task: TaskItem

    private var symbol: String {
        switch task.state {
        case .inProgress: "circle.fill"
        case .pending: "square"
        case .completed: "checkmark.square"
        }
    }

    private var tint: AnyShapeStyle {
        switch task.state {
        case .inProgress: AnyShapeStyle(Color.accentColor)
        case .pending: AnyShapeStyle(.secondary)
        case .completed: AnyShapeStyle(.tertiary)
        }
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Image(systemName: symbol)
                .font(.system(size: task.state == .inProgress ? 8 : 11))
                .foregroundStyle(tint)
                .frame(width: 12)
            Text(task.subject)
                .font(.callout)
                .strikethrough(task.state == .completed)
                .foregroundStyle(task.state == .completed ? AnyShapeStyle(.tertiary) : AnyShapeStyle(.primary))
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .help(task.activeForm ?? task.subject)
    }
}

private struct SubagentRow: View {
    let run: SubagentRun
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Circle()
                    .fill(run.isRunning ? Color.accentColor : Color.green)
                    .frame(width: 6, height: 6)
                    .alignmentGuide(.firstTextBaseline) { $0[.bottom] - 1 }
                Text(run.title)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(run.stateLine(now: now))
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
                Spacer(minLength: 6)
                if let badge = run.badge {
                    Text(badge).font(.caption).foregroundStyle(.tertiary).fixedSize()
                }
            }
            if run.isRunning, let command = run.lastCommand {
                HStack(spacing: 4) {
                    Text("└").foregroundStyle(.tertiary)
                    Text(command).lineLimit(1).truncationMode(.tail).foregroundStyle(.secondary)
                }
                .font(.system(.caption, design: .monospaced))
                .padding(.leading, 12)
            }
        }
    }
}
