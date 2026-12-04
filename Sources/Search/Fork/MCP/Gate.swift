import AppKit
import WebKit

// browser_gate: a human check between the agent and the page, found and
// given to the person.
//
//   detect — the checks on the agent's tab now (GateDetect): a vendor's frame,
//            a tile grid by its look, or a whole check page — which one, the
//            frame it is in and its box.
//   auto   — watch the tab up to `seconds` for one; when one shows, outline
//            it and hand the tab to the person through the existing handoff
//            (Handoff.swift: the bar, the Dock bounce, Show / Done / Not now)
//            until they say Done, or `handoffWait` passes with the bar still
//            up (browser_handoff then keeps waiting).
//
// The entry is short on purpose: every agent session pays for it in
// tools/list (PageToolsTests' budget), so its arguments carry no descriptions.
//
// No action answers a check. Copper's rule stands (Tools.snapshotHints,
// Ultrafast.humanCheck): a human check is the user's, and an agent's part
// is to notice it and hand it over. `clear` is refused in words the agent
// can pass on, and nothing here clicks or types into a check.
//
// One transcript line per call — Breadcrumbs `gate` and the call's
// `_meta.summary`: the action, the check's provider and shape, what came of
// it, how long it took, and on a failure why.

extension Tools {
@MainActor
enum Gate {
    nonisolated static let name = "browser_gate"

    /// How long `auto` holds the call open for the person once it has handed over.
    static let handoffWait: TimeInterval = 120

    nonisolated static var tool: [String: Any] { [
        "name": name,
        "description": "Find a human check on your tab: kind, frame, box. auto waits seconds for one and hands it to the user, who answers it.",
        "inputSchema": [
            "type": "object",
            "properties": [
                "action": ["type": "string", "enum": ["detect", "auto"]] as [String: Any], // detect is the default
                "seconds": ["type": "number"], // auto: default 10, at most 60
                "reason": Tools.reasonProperty,
                "tab": Tools.tabProperty,
            ] as [String: Any],
            "required": [String](),
        ] as [String: Any],
    ] }

    static func call(_ args: [String: Any], tab: Tab, in browser: Browser) async throws -> [Tools.Content] {
        let action = ((args["action"] as? String) ?? "detect").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let began = Date()
        switch action {
        case "detect":
            let found = try await look(tab, action: action, since: began)
            note(action, found.first, outcome: found.isEmpty ? "none" : "found", since: began)
            return [.text(report(found, tab: tab))]
        case "auto":
            return try await auto(args, tab: tab, since: began)
        case "clear":
            note(action, nil, outcome: "refused", since: began, reason: "not-offered")
            throw Tools.Failure(text: "browser_gate does not answer human checks: they are the user's. Call it with action auto (or call browser_handoff) so the user answers it, then take a fresh browser_snapshot.")
        default:
            note(String(action.prefix(24)), nil, outcome: "error", since: began, reason: "unknown-action")
            throw Tools.Failure(text: "action must be detect or auto; got \(Tools.oneLine(action, limit: 40))")
        }
    }

    // MARK: - auto

    private static func auto(_ args: [String: Any], tab: Tab, since began: Date) async throws -> [Tools.Content] {
        let seconds = try Tools.number(args, "seconds", within: 60) ?? 10
        guard seconds >= 0 else { throw Tools.Failure(text: "seconds must be from 0 to 60; got \(seconds)") }
        let deadline = began.addingTimeInterval(seconds)
        var found = try await look(tab, action: "auto", since: began)
        while found.isEmpty, Date() < deadline {
            try await Task.sleep(nanoseconds: 400_000_000)
            found = try await look(tab, action: "auto", since: began)
        }
        guard let check = found.first else {
            note("auto", nil, outcome: "none", since: began)
            return [.text("No human check showed within \(Int(seconds)) s.\n\(Tools.pageLine(tab))")]
        }
        let web = tab.web
        // Cosmetic only: the check outlined and named, so the person sees what is theirs.
        if check.within == nil, let rect = check.rect {
            Trail.target(web, rect: ["x": rect.minX, "y": rect.minY, "w": rect.width, "h": rect.height], label: check.label, operation: "HANDOFF")
        }
        let ask = Handoff.shared.ask(tab: tab.id, agent: DriveCaller.who?.agent ?? "An agent",
                                     message: "A human check is on this page (\(check.label)): answer it, then press Done.")
        let waited = handoffWait
        let answer = await Handoff.shared.wait(ask, timeout: waited)
        let seen = "Found \(describe(check))."
        switch answer {
        case .done:
            Trail.clear(web)
            note("auto", check, outcome: "done", since: began)
            return [.text("\(seen) Handed to the user, who says it is done. Take a fresh browser_snapshot before going on.\n\(Tools.pageLine(tab))")]
        case .notNow:
            Trail.clear(web)
            note("auto", check, outcome: "not-now", since: began, reason: "user-declined")
            throw Tools.Failure(text: "\(seen) Handed to the user, who said not now. Leave this step undone and tell them in your reply.\n\(Tools.pageLine(tab))")
        case nil:
            note("auto", check, outcome: "waiting", since: began, reason: "no-answer")
            return [.text("\(seen) Handed to the user; no answer yet after \(Int(waited)) s, and the bar is still up for them. Call browser_handoff to keep waiting (timeout up to 600), or go on without this step.\n\(Tools.pageLine(tab))")]
        }
    }

    // MARK: - words

    /// The checks, read back on the tab; a page that can't be read is a
    /// failure with its reason in the transcript.
    private static func look(_ tab: Tab, action: String, since: Date) async throws -> [GateDetect.Finding] {
        do { return try await GateDetect.detect(tab.web) } catch {
            note(action, nil, outcome: "error", since: since, reason: "unreadable")
            throw error
        }
    }

    nonisolated static func report(_ found: [GateDetect.Finding], page: String) -> String {
        guard !found.isEmpty else { return "No human check on this page.\n\(page)" }
        return "A human check is on this page. It is the user's to answer: call browser_gate with action auto (or browser_handoff). Agents don't answer these.\n"
            + found.map { "- " + describe($0) }.joined(separator: "\n")
            + "\n(Boxes are CSS pixels in the viewport of the document that holds them.)\n\(page)"
    }

    static func report(_ found: [GateDetect.Finding], tab: Tab) -> String { report(found, page: Tools.pageLine(tab)) }

    /// `Google reCAPTCHA (recaptcha) · checkbox · frame f4 · on the page at 20,140 304×78`
    nonisolated static func describe(_ check: GateDetect.Finding) -> String {
        var out = "\(check.label) (\(check.provider)) · \(check.shape.rawValue)"
        if check.provider != "tiles", check.provider != "page" { out += " · frame " + (check.frame.map { "f\($0)" } ?? "not heard from yet") }
        out += check.within.map { " · inside f\($0)" } ?? " · on the page"
        if let r = check.rect { out += " at \(Int(r.minX)),\(Int(r.minY)) \(Int(r.width))×\(Int(r.height))" }
        return out
    }

    /// The transcript line: one per call.
    private static func note(_ action: String, _ check: GateDetect.Finding?, outcome: String, since: Date, reason: String? = nil) {
        let ms = Int(Date().timeIntervalSince(since) * 1000)
        var fields: [(String, String)] = [
            ("action", action), ("provider", check?.provider ?? "-"), ("shape", check?.shape.rawValue ?? "-"),
            ("frame", check?.frame.map { "f\($0)" } ?? "-"), ("outcome", outcome), ("ms", String(ms)),
        ]
        if let reason { fields.append(("reason", reason)) }
        Breadcrumbs.note("gate", fields)
        let what = check.map { "\($0.provider) \($0.shape.rawValue)" } ?? "none"
        Tools.summary?.line = "gate \(action) · \(what) · \(outcome)" + (reason.map { " (\($0))" } ?? "") + " · \(ms) ms"
    }
}
}
