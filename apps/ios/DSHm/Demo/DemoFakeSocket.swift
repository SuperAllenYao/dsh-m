import Foundation

/// In-process P1 socket used by App Review demo mode.
///
/// Speaks the same dsh-m/2 envelopes as a real Host for the few endpoints the
/// list/detail screens need (`session/list`, `workspace/follow`,
/// `session/follow`, `session/page`). It never opens a socket: `connect()` is a
/// no-op and every response is generated from `DemoFixtures`.
final class DemoFakeSocket: P1Socket {
    var onText: ((String) -> Void)?
    var onBinary: ((Data) -> Void)?
    var onClose: ((P1SocketClose) -> Void)?

    private var helloAnswered = false
    /// Server→client sequence for `down` frames. `welcome.sid` is 0 and every
    /// following frame must be exactly +1 (P1Channel enforces contiguity).
    private var lastSid: Int64 = 0

    func connect() async throws {}

    func send(text: String) throws {
        guard let data = text.data(using: .utf8),
              let frame = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = frame["type"] as? String else { return }
        switch type {
        case "hello":
            guard !helloAnswered else { return }
            helloAnswered = true
            onText?("{\"type\":\"welcome\",\"v\":2,\"proto\":\"dsh-m/2\",\"deviceId\":\"demo\",\"epoch\":\"demo\",\"sid\":0,"
                + "\"resume\":{\"ok\":true,\"mode\":\"replay\",\"replayed\":0},"
                + "\"caps\":{\"unary\":true,\"resume\":true,\"maxInFlight\":8,\"replayBytes\":4194304},\"ticket\":\"demo\"}")
        case "ping":
            let ts = (frame["ts"] as? Int64) ?? 0
            onText?("{\"type\":\"pong\",\"ts\":\(ts)}")
        case "rpc":
            handleRPC(frame)
        case "open":
            handleOpen(frame)
        case "cancel", "end":
            break
        default:
            break
        }
    }

    func close(code: Int, reason: String) {}

    // MARK: - Unary

    private func handleRPC(_ frame: [String: Any]) {
        guard let id = frame["id"] as? String, !id.isEmpty,
              let endpoint = frame["endpoint"] as? String else { return }
        let value: JSONValue
        switch endpoint {
        case "session/list":
            value = DemoFixtures.sessionListValue()
        case "session/modelCatalog":
            // Keeps the composer's model chip from spinning forever; the
            // catalog itself is sanitized demo data.
            value = .object([
                "default": .object([
                    "provider": .string("demo"),
                    "model": .string("demo-1"),
                ]),
                "routableProviders": .array([.string("demo")]),
                "groups": .array([
                    .object([
                        "id": .string("demo"),
                        "name": .string("Demo"),
                        "models": .array([
                            .object([
                                "id": .string("demo-1"),
                                "name": .string("Demo 1"),
                            ]),
                        ]),
                    ]),
                ]),
                "failures": .array([]),
            ])
        case "session/page":
            // The demo snapshots advertise `hasMore: false`, so the detail page
            // never pages back. Keep an empty page for safety.
            value = .object([
                "records": .array([]),
                "hasMore": .bool(false),
            ])
        default:
            return
        }
        let envelope = JSONValue.object([
            "type": .string("server-response"),
            "rpcId": .string(id),
            "result": .object(["ok": .bool(true), "value": value]),
        ])
        emit(.object([
            "type": .string("rpc/result"),
            "id": .string(id),
            "status": .int(200),
            "body": envelope,
        ]))
    }

    // MARK: - Logical streams

    private func handleOpen(_ frame: [String: Any]) {
        guard let streamId = frame["streamId"] as? String,
              let endpoint = frame["endpoint"] as? String else { return }
        switch endpoint {
        case "workspace/follow":
            emitDown(item: DemoFixtures.workspaceBaselineValue(), streamId: streamId)
        case "session/follow":
            let sessionId = requestedSessionId(frame) ?? DemoFixtures.sessions[0].id
            guard let snapshot = DemoFixtures.followSnapshotValue(sessionId: sessionId) else { return }
            emitDown(item: snapshot, streamId: streamId)
        default:
            // Other streams are outside the demo's sample surface. Staying open
            // silently is better than surfacing a fake error banner.
            break
        }
    }

    private func requestedSessionId(_ frame: [String: Any]) -> String? {
        guard let payload = frame["payload"] as? [String: Any],
              let args = payload["args"] as? [String: Any],
              let request = args["request"] as? [String: Any],
              let address = request["address"] as? [String: Any] else { return nil }
        return address["sessionId"] as? String
    }

    // MARK: - Frames

    private func emitDown(item: JSONValue, streamId: String) {
        lastSid += 1
        let down = JSONValue.object([
            "type": .string("down"),
            "sid": .int(lastSid),
            "frame": .object([
                "type": .string("item"),
                "streamId": .string(streamId),
                "value": item,
            ]),
        ])
        emit(down)
    }

    private func emit(_ value: JSONValue) {
        guard let data = try? JSONEncoder().encode(value),
              let text = String(data: data, encoding: .utf8) else { return }
        onText?(text)
    }
}
