import Foundation

/// Release-visible fixtures for the App Review "Try Demo" mode.
///
/// Everything in this file is hand-written, sanitized sample data: no real Mac,
/// no real session ids, no real host names, no user content. The demo profile is
/// only mirrored in `MacProfileController`'s memory — it is never written to the
/// Keychain / `MacProfileStore` and never dials the network.
enum DemoFixtures {
    static let macName = "Demo Mac"
    static let hostId = "demo"
    static let deviceId = "demo-device"

    struct Workspace {
        var id: String
        var path: String
        var title: String
        var sessionIds: [String]
    }

    enum ConversationTemplate {
        case rich
        case simple
    }

    struct Session {
        var id: String
        var title: String
        var cwd: String
        var running: Bool
        var minutesAgo: Int
        var template: ConversationTemplate
    }

    static let workspaces: [Workspace] = [
        Workspace(
            id: "demo-workspace-product",
            path: "~/demo/product",
            title: "Demo Workspace",
            sessionIds: ["demo-session-001", "demo-session-002", "demo-session-003"]
        ),
        Workspace(
            id: "demo-workspace-labs",
            path: "~/demo/labs",
            title: "Demo Labs",
            sessionIds: ["demo-session-004", "demo-session-005", "demo-session-006"]
        ),
    ]

    static let sessions: [Session] = [
        Session(
            id: "demo-session-001",
            title: "Add a --dry-run flag to deploy.sh",
            cwd: "~/demo/product",
            running: true,
            minutesAgo: 2,
            template: .rich
        ),
        Session(
            id: "demo-session-002",
            title: "Fix flaky token refresh test",
            cwd: "~/demo/product",
            running: false,
            minutesAgo: 42,
            template: .simple
        ),
        Session(
            id: "demo-session-003",
            title: "Draft release notes for v2.28",
            cwd: "~/demo/product",
            running: false,
            minutesAgo: 60 * 5,
            template: .rich
        ),
        Session(
            id: "demo-session-004",
            title: "Explore markdown rendering edge cases",
            cwd: "~/demo/labs",
            running: false,
            minutesAgo: 60 * 26,
            template: .simple
        ),
        Session(
            id: "demo-session-005",
            title: "Refactor session cache invalidation",
            cwd: "~/demo/labs",
            running: false,
            minutesAgo: 60 * 50,
            template: .rich
        ),
        Session(
            id: "demo-session-006",
            title: "Set up a new workspace theme",
            cwd: "~/demo/labs",
            running: false,
            minutesAgo: 60 * 24 * 2,
            template: .simple
        ),
    ]

    /// Fake profile shown as "Demo Mac". `origin` is a reserved, never-dialed
    /// host: the demo channel is adopted directly, so no request is ever made.
    static var profile: MacProfile {
        let now = Date()
        let credentials = PairingCredentials(
            origin: "https://demo.invalid:443",
            leafPin: String(repeating: "0", count: 64),
            caCertBase64: nil,
            deviceId: deviceId,
            credential: "demo",
            deviceName: "iPhone",
            pairedAt: Int64(now.timeIntervalSince1970 * 1000) - 86_400_000,
            keyId: nil,
            originCandidates: nil,
            supportsMuxRPC: true,
            connectTickets: nil,
            p1Epoch: nil,
            p1Sid: nil,
            takeoverWindowMs: 800,
            hostId: hostId
        )
        return MacProfile(
            id: stableUUID("dshm-demo-profile"),
            credentials: credentials,
            computerName: macName,
            lastUsedAt: now,
            lastSeenAt: now,
            lastOutcome: .online
        )
    }

    /// `session/list` value (the unary result body).
    static func sessionListValue(now: Date = Date()) -> JSONValue {
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let items = sessions.map { session -> JSONValue in
            let updatedAt = nowMs - Int64(session.minutesAgo * 60) * 1000
            return .object([
                "sessionId": .string(session.id),
                "cwd": .string(session.cwd),
                "running": .bool(session.running),
                "blank": .bool(false),
                "updatedAt": .int(updatedAt),
                "projections": .object([
                    "asOfSeq": .int(1),
                    "values": .object([
                        "title": .string(session.title),
                        "sessionListMetadata": .object([
                            "lastPromptAt": .int(updatedAt),
                        ]),
                    ]),
                ]),
            ])
        }
        return .object(["items": .array(items)])
    }

    /// `workspace/follow` baseline item value.
    static func workspaceBaselineValue() -> JSONValue {
        let items = workspaces.map { workspace -> JSONValue in
            .object([
                "workspaceId": .string(workspace.id),
                "path": .string(workspace.path),
                "title": .string(workspace.title),
                "sessionIds": .array(workspace.sessionIds.map { .string($0) }),
            ])
        }
        return .object([
            "type": .string("baseline"),
            "value": .object([
                "items": .array(items),
                "archivedSessionIds": .array([]),
                "pinnedSessionIds": .array([]),
            ]),
        ])
    }

    /// `session/follow` first item (a snapshot). Unknown ids fall back to the
    /// first demo session so a stale card can never hang the detail page.
    static func followSnapshotValue(sessionId: String, now: Date = Date()) -> JSONValue? {
        let session = sessions.first { $0.id == sessionId } ?? sessions[0]
        let records = session.running ? runningRecords(session: session) : idleRecords(session: session)
        let cursor = records.compactMap { $0["event"]?["seq"]?.intValue }.max() ?? 1
        return .object([
            "type": .string("snapshot"),
            "header": .object([
                "version": .int(1),
                "id": .string(session.id),
                "createdAt": .int(Int64(now.timeIntervalSince1970 * 1000) - 86_400_000),
                "cwd": .string(session.cwd),
                "isSeeded": .bool(false),
            ]),
            "cursor": .int(Int64(cursor)),
            "records": .array(records),
            "hasMore": .bool(false),
            "projections": .object([
                "asOfSeq": .int(Int64(cursor)),
                "values": .object([
                    "title": .string(session.title),
                    "workingDirectory": .string(session.cwd),
                ]),
            ]),
        ])
    }

    // MARK: - Conversations

    private static func runningRecords(session: Session) -> [JSONValue] {
        records(session.template == .rich ? richRunningJSON : simpleIdleJSON)
    }

    private static func idleRecords(session: Session) -> [JSONValue] {
        records(session.template == .rich ? richIdleJSON : simpleIdleJSON)
    }

    /// Raw JSON arrays of `session/follow` snapshot records. Raw strings keep
    /// the JSON exactly as handwritten (escapes stay escapes).
    private static func records(_ json: String) -> [JSONValue] {
        guard let data = json.data(using: .utf8),
              let records = try? JSONDecoder().decode([JSONValue].self, from: data) else {
            return []
        }
        return records
    }

    private static let richRunningJSON = #"""
    [
      {"type":"event","event":{"type":"turn/start","seq":1,"data":{"turn":1}}},
      {"type":"event","event":{"type":"user/message","seq":2,"data":{"content":[{"type":"text","text":"Add a --dry-run flag to the deploy script. I want to see the upload plan before anything is pushed."}],"source":{"kind":"user"},"role":"user","id":"demo-msg-1"}}},
      {"type":"event","event":{"type":"assistant/message","seq":3,"data":{"message":{"content":[{"type":"text","text":"I'll inspect the script first, then add the flag.\n\nHere's the plan:\n\n1. Parse a new `--dry-run` flag.\n2. Print the upload plan before uploading.\n3. Return early when the flag is set.\n\n```bash\n./scripts/deploy.sh --dry-run\n# planned: 3 files -> dist/\n```\n"}]},"source":{"provider":"demo","model":"demo-1"}}}},
      {"type":"event","event":{"type":"tool/call","seq":4,"data":{"callId":"demo-call-1","name":"read","arguments":"{\"path\":\"scripts/deploy.sh\"}","turn":1,"step":1}}},
      {"type":"event","event":{"type":"tool/result","seq":5,"data":{"name":"read","message":{"content":[{"type":"text","text":"#!/usr/bin/env bash\nset -euo pipefail\n\nbuild\nuploadAll"}],"isError":false,"toolCallId":"demo-call-1"},"meta":{"cwd":"~/demo/product"}}}},
      {"type":"event","event":{"type":"approval/asked","seq":6,"data":{"id":"demo-approval-1","toolName":"bash","callId":"demo-call-2","reason":"Run the test suite before opening the pull request."}}},
      {"type":"event","event":{"type":"approval/decided","seq":7,"data":{"id":"demo-approval-1","outcome":"allowed-once"}}},
      {"type":"event","event":{"type":"assistant/message","seq":8,"data":{"message":{"content":[{"type":"text","text":"Implemented the flag. The script now prints the upload plan and exits before touching the server.\n\n**Changed**\n- `scripts/deploy.sh`: added `--dry-run`\n- `scripts/plan.ts`: extracted the upload plan\n\nRun it with:\n\n```bash\n./scripts/deploy.sh --dry-run\n```\n"}]},"source":{"provider":"demo","model":"demo-1"}}}}
    ]
    """#

    private static let richIdleJSON = #"""
    [
      {"type":"event","event":{"type":"turn/start","seq":1,"data":{"turn":1}}},
      {"type":"event","event":{"type":"user/message","seq":2,"data":{"content":[{"type":"text","text":"Add a --dry-run flag to the deploy script. I want to see the upload plan before anything is pushed."}],"source":{"kind":"user"},"role":"user","id":"demo-msg-1"}}},
      {"type":"event","event":{"type":"assistant/message","seq":3,"data":{"message":{"content":[{"type":"text","text":"I'll inspect the script first, then add the flag.\n\nHere's the plan:\n\n1. Parse a new `--dry-run` flag.\n2. Print the upload plan before uploading.\n3. Return early when the flag is set.\n\n```bash\n./scripts/deploy.sh --dry-run\n# planned: 3 files -> dist/\n```\n"}]},"source":{"provider":"demo","model":"demo-1"}}}},
      {"type":"event","event":{"type":"tool/call","seq":4,"data":{"callId":"demo-call-1","name":"read","arguments":"{\"path\":\"scripts/deploy.sh\"}","turn":1,"step":1}}},
      {"type":"event","event":{"type":"tool/result","seq":5,"data":{"name":"read","message":{"content":[{"type":"text","text":"#!/usr/bin/env bash\nset -euo pipefail\n\nbuild\nuploadAll"}],"isError":false,"toolCallId":"demo-call-1"},"meta":{"cwd":"~/demo/product"}}}},
      {"type":"event","event":{"type":"approval/asked","seq":6,"data":{"id":"demo-approval-1","toolName":"bash","callId":"demo-call-2","reason":"Run the test suite before opening the pull request."}}},
      {"type":"event","event":{"type":"approval/decided","seq":7,"data":{"id":"demo-approval-1","outcome":"allowed-once"}}},
      {"type":"event","event":{"type":"assistant/message","seq":8,"data":{"message":{"content":[{"type":"text","text":"Implemented the flag. The script now prints the upload plan and exits before touching the server.\n\n**Changed**\n- `scripts/deploy.sh`: added `--dry-run`\n- `scripts/plan.ts`: extracted the upload plan\n\nRun it with:\n\n```bash\n./scripts/deploy.sh --dry-run\n```\n"}]},"source":{"provider":"demo","model":"demo-1"}}}},
      {"type":"event","event":{"type":"turn/end","seq":9,"data":{"turn":1,"reason":{"kind":"completed"}}}}
    ]
    """#

    private static let simpleIdleJSON = #"""
    [
      {"type":"event","event":{"type":"turn/start","seq":1,"data":{"turn":1}}},
      {"type":"event","event":{"type":"user/message","seq":2,"data":{"content":[{"type":"text","text":"Why does the token refresh test fail intermittently?"}],"source":{"kind":"user"},"role":"user","id":"demo-msg-1"}}},
      {"type":"event","event":{"type":"assistant/message","seq":3,"data":{"message":{"content":[{"type":"text","text":"The test races the refresh timer. I'll make the clock injectable and freeze it in the test.\n\n```ts\nconst clock = fakeClock({ now: 0 });\nconst token = await refreshToken({ clock });\nassert.equal(token.refreshed, true);\n```\n"}]},"source":{"provider":"demo","model":"demo-1"}}}},
      {"type":"event","event":{"type":"tool/call","seq":4,"data":{"callId":"demo-call-1","name":"bash","arguments":"{\"command\":\"pnpm test token-refresh\",\"description\":\"run the focused test\"}","turn":1,"step":1}}},
      {"type":"event","event":{"type":"tool/result","seq":5,"data":{"name":"bash","message":{"content":[{"type":"text","text":"✓ 12 tests passed"}],"isError":false,"toolCallId":"demo-call-1"},"meta":{"cwd":"~/demo/product"}}}},
      {"type":"event","event":{"type":"assistant/message","seq":6,"data":{"message":{"content":[{"type":"text","text":"The flake came from the real timer firing between the assertion and the cleanup. With the clock injected the test is deterministic.\n\n**Changed**\n- `auth/token.test.ts`: freeze the clock\n- `auth/token.ts`: accept an optional clock"}]},"source":{"provider":"demo","model":"demo-1"}}}},
      {"type":"event","event":{"type":"turn/end","seq":7,"data":{"turn":1,"reason":{"kind":"completed"}}}}
    ]
    """#

    // MARK: - Helpers

    /// Deterministic UUID (FNV-1a) so the demo profile keeps one identity across
    /// launches without random process seeds.
    private static func stableUUID(_ key: String) -> UUID {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in key.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100000001b3
        }
        var second = hash ^ 0x9E3779B97F4A7C15
        second = second &* 0xBF58476D1CE4E5B9
        second ^= second >> 31
        var bytes = [UInt8]()
        for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8((hash >> shift) & 0xff)) }
        for shift in stride(from: 56, through: 0, by: -8) { bytes.append(UInt8((second >> shift) & 0xff)) }
        bytes[6] = (bytes[6] & 0x0f) | 0x40
        bytes[8] = (bytes[8] & 0x3f) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}
