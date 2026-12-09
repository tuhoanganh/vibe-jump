import AppKit
import Foundation

extension SelfTest {
    static let planMarkdown = """
    # Kế hoạch: Dashboard Netflow-overview vào folder Grafana

    ## Context

    The Netflow overview dashboard lives in the `netflow` repository. The Grafana folder
    `Grafana` holds the dashboards the team edits by hand.

    ## Steps

    1. Export the dashboard JSON from staging.
    2. Replace the datasource variable with `$datasource`.
    3. Import it into the `Grafana` folder.
       - Keep the existing uid so links survive.
    4. Run `make dashboards-check` and fix any drift.

    > The plan file is `~/.claude/plans/netflow-overview.md`.
    """

    static let planCwd = "/Users/user/Dropbox/git/svtech/grafana-entities"
    static let planTitle = "Dashboard Netflow-overview vào folder Grafana"

    static func planInput(_ plan: String? = nil) -> JSONValue {
        .object(["plan": .string(plan ?? planMarkdown), "planFilePath": .string("/Users/user/.claude/plans/netflow-overview.md")])
    }

    static func planTool(_ plan: String? = nil) -> ToolCall {
        tool("ExitPlanMode", input: planInput(plan))
    }

    /// A local iTerm session whose `claude agents` listing carries the unstable `<folder>-<hex>` name.
    static func planStore(_ engine: Engine) async -> (store: SessionStore, request: HookRequest)? {
        setenv("FAKE_MODE", "planrepro", 1)
        defer { unsetenv("FAKE_MODE") }
        let store = await loadedStore(engine)
        store.apply(hook(.userPromptSubmit(prompt: "plan the dashboard move"), session: "planrepro",
                         host: nil, pane: nil, iterm: "w0t0p0:PLAN", cwd: planCwd))
        let post = Data(#"{"session_id":"planrepro","session_name":"\#(planTitle)","model":{"id":"cc/claude-combo-opus-5-5","display_name":"claude-combo-opus-5-5"},"effort":{"level":"high"},"workspace":{"project_dir":"\#(planCwd)"}}"#.utf8)
        store.applyStatusline(StatuslinePost(host: SessionKey.local, usage: nil, meta: SessionMeta.decode(post)))
        let request = hook(.permissionRequest(planTool(), suggestions: []), session: "planrepro",
                           host: nil, pane: nil, iterm: "w0t0p0:PLAN", cwd: planCwd)
        store.apply(request)
        Task { _ = await store.reply(to: request) }
        guard await waitFor({ store.held[SessionKey(request)] != nil }) else { return nil }
        store.resetForOpen()
        return (store, request)
    }

    static func renderPlans(prefix: String, engine: Engine) async {
        guard let (store, request) = await planStore(engine) else {
            print("plan render: no held plan ask")
            return
        }
        defer { finishTool(store, SessionKey(request)) }
        store.presentAttention(SessionKey(request), done: false)
        for dark in [false, true] {
            guard let (data, size) = await PanelRender.png(of: store, dark: dark) else { continue }
            let file = "\(prefix)-plan\(dark ? "-dark" : "").png"
            try? data.write(to: URL(fileURLWithPath: file))
            print("wrote \(file) \(Int(size.width))x\(Int(size.height)) statuses: \(store.filtered.map { $0.status.label }.joined(separator: ", "))")
        }
    }
}
