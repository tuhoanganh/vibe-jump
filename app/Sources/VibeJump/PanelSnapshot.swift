import AppKit
import Combine
import SwiftUI

@MainActor
enum PanelRender {
    static func host(_ store: SessionStore, dark: Bool = false, seed: QuestionDraft? = nil, frames: FrameLog? = nil,
                     backdrop: NSColor? = nil) -> (window: NSWindow, view: NSView) {
        let scheme: ColorScheme = dark ? .dark : .light
        let hosting = NSHostingView(rootView: PanelView(store: store)
            .background(Color(nsColor: backdrop ?? .windowBackgroundColor))
            .environment(\.colorScheme, scheme)
            .environment(\.questionDraftSeed, seed)
            .environment(\.frameLog, frames))
        hosting.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: PanelView.width, height: 100),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = hosting
        return (window, hosting)
    }

    static func rep(of store: SessionStore, dark: Bool = false, seed: QuestionDraft? = nil,
                    backdrop: NSColor? = nil, step: Duration = .milliseconds(150)) async -> (rep: NSBitmapImageRep, size: CGSize)? {
        let (window, hosting) = host(store, dark: dark, seed: seed, backdrop: backdrop)
        for _ in 0..<3 {
            hosting.layoutSubtreeIfNeeded()
            try? await Task.sleep(for: step)
        }
        let size = hosting.fittingSize
        window.setContentSize(size)
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.layoutSubtreeIfNeeded()
        try? await Task.sleep(for: step)
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else { return nil }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        return (rep, size)
    }

    static func png(of store: SessionStore, dark: Bool = false, seed: QuestionDraft? = nil,
                    step: Duration = .milliseconds(150)) async -> (data: Data, size: CGSize)? {
        guard let (rep, size) = await rep(of: store, dark: dark, seed: seed, step: step),
              let data = rep.representation(using: .png, properties: [:]) else { return nil }
        return (data, size)
    }
}

@MainActor
final class PanelSnapshotter {
    private let store: SessionStore
    private let path: String
    private let log: (String) -> Void
    private var observer: AnyCancellable?
    private var task: Task<Void, Never>?

    init(store: SessionStore, path: String, log: @escaping (String) -> Void = AppLog.write) {
        self.store = store
        self.path = path
        self.log = log
        observer = Publishers.MergeMany(
            store.$live.map { _ in () }.eraseToAnyPublisher(),
            store.$held.map { _ in () }.eraseToAnyPublisher(),
            store.$state.map { _ in () }.eraseToAnyPublisher(),
            store.$tunnels.map { _ in () }.eraseToAnyPublisher(),
            store.$usage.map { _ in () }.eraseToAnyPublisher())
            .debounce(for: .milliseconds(200), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.schedule() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            MainActor.assumeIsolated { self?.schedule() }
        }
    }

    private func schedule() {
        task?.cancel()
        task = Task { await write() }
    }

    private func write() async {
        guard let (data, _) = await PanelRender.png(of: store, step: .milliseconds(40)), !Task.isCancelled else { return }
        do { try data.write(to: URL(fileURLWithPath: path), options: .atomic) } catch {
            log("panel snapshot failed: \(error.localizedDescription)")
            return
        }
        let entries = store.filtered.map { "\($0.hostLabel) \($0.name) \($0.status.label)".trimmingCharacters(in: .whitespaces) }
        log("panel snapshot: \(entries.joined(separator: "; "))")
    }
}
