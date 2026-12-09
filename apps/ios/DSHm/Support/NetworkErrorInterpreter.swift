import Foundation
import Network

/// Turns Network.framework / POSIX / link errors into localized, readable text
/// while keeping the raw code for diagnostics.
///
/// This is the single display bridge used by views and view models. The enums
/// themselves (`LinkError`, `UserQuestionSubmitError`, `RemoteError`) live in
/// `Protocol/` and keep canonical zh-Hans `errorDescription` values for the
/// unit tests; localize here so English mode gets translations without touching
/// the wire models.
enum NetworkErrorInterpreter {
 /// Localized user-facing text for any error. Use this instead of
 /// `error.localizedDescription` in view models / views.
    static func message(for error: Error) -> String {
        if let linkError = error as? LinkError {
            return linkErrorMessage(linkError)
        }
        if let p1Failure = error as? P1Failure {
            return p1FailureMessage(p1Failure)
        }
        if let protocolError = error as? P1ProtocolError {
            return p1ProtocolErrorMessage(protocolError)
        }
        if let submitError = error as? UserQuestionSubmitError {
            return submitErrorMessage(submitError)
        }
        if let posix = error as? POSIXError {
            return message(posixCode: posix.code.rawValue, detail: posix.localizedDescription)
        }
        if let nwError = error as? NWError {
            switch nwError {
            case .posix(let code):
                return message(posixCode: code.rawValue, detail: nwError.localizedDescription)
            case .dns(let code):
                return L10n.f("无法解析 Mac 地址（DNS code: %lld）", Int(code))
            case .tls(let status):
                return L10n.f("TLS 握手失败（OSStatus %lld）：请确认桌面端在线、二维码未过期，或重新配对", Int(status))
            @unknown default:
                return nwError.localizedDescription
            }
        }
        let nsError = error as NSError
        if nsError.domain == NSPOSIXErrorDomain {
            return message(posixCode: Int32(nsError.code), detail: nsError.localizedDescription)
        }
        return nsError.localizedDescription
    }

 // MARK: - LinkError (Protocol/RemoteModels.swift, display bridge only)

    private static func linkErrorMessage(_ error: LinkError) -> String {
        switch error {
        case .notPaired:
            return L10n.t("尚未配对")
        case .notConnected:
            return L10n.t("连接未就绪")
        case .tlsPinMismatch(let expected, let actual):
            return L10n.f("TLS 证书指纹不匹配（期望 %@…，实际 %@…）", expected, actual ?? L10n.t("无"))
        case .transport(let message):
 // Transport details are composed at the throw site and localized there.
            return message
        case .httpStatus(let status, let body):
            return L10n.f("HTTP %lld: %@", status, String(body.prefix(160)))
        case .malformedEnvelope(let message):
            return L10n.f("协议信封非法: %@", message)
        case .rpcMismatch(let expected, let actual):
            return L10n.f("rpcId 不匹配: %@ != %@", expected, actual)
        case .remote(let remoteError):
 // Host-provided business error text stays as-is (server content).
            return remoteError.message.isEmpty ? remoteError.code : "\(remoteError.code): \(remoteError.message)"
        case .cancelled:
            return L10n.t("已取消")
        case .timeout(let what):
            return L10n.f("超时: %@", what)
        }
    }

 // MARK: - P1Failure (Net/P1Protocol.swift; display bridge only)

    /// `P1Failure.userMessage` keeps the canonical zh-Hans text for netlog and
    /// unit tests; every user-facing surface goes through this bridge so English
    /// mode never shows raw Chinese protocol diagnostics.
    private static func p1FailureMessage(_ failure: P1Failure) -> String {
        /// `": <reason>"` suffix only when the peer supplied a close reason.
        func closeSuffix(_ reason: String) -> String {
            reason.isEmpty ? "" : ": \(reason)"
        }
        switch failure {
        case .fallbackLegacy(let code, let reason):
            return L10n.f("dsh-m/2 不可用（close %lld%@），回退旧连接", code, closeSuffix(reason))
        case .authRetry(let code, let reason):
            return L10n.f("dsh-m/2 认证失败（close %lld%@），重试认证", code, closeSuffix(reason))
        case .helloRequired(let code, let reason):
            return L10n.f("dsh-m/2 握手异常（close %lld%@）", code, closeSuffix(reason))
        case .connectionConflict(let code, let reason):
            return L10n.f("dsh-m/2 连接冲突（close %lld%@）", code, closeSuffix(reason))
        case .upstreamClosed(let code, let reason):
            return L10n.f("上游 mux 已断开（close %lld%@）", code, closeSuffix(reason))
        case .bufferOverflow(let code, let reason):
            return L10n.f("dsh-m/2 缓冲溢出（close %lld%@）", code, closeSuffix(reason))
        case .frameTooLarge(let reason):
            return L10n.f("dsh-m/2 帧过大：%@", reason)
        case .socketClosed(let code, let reason):
            return L10n.f("dsh-m/2 连接关闭（close %lld%@）", code, closeSuffix(reason))
        case .protocolViolation(let message):
            return L10n.f("dsh-m/2 协议异常：%@", message)
        case .notConnected:
            return L10n.t("连接未就绪")
        case .timeout(let what):
            return L10n.f("超时：%@", what)
        case .cancelled:
            return L10n.t("已取消")
        case .rpcError(_, let error):
            // Plugin-owned business error text stays as-is (server content).
            return error.message.isEmpty ? error.code : "\(error.code): \(error.message)"
        }
    }

 // MARK: - P1ProtocolError (Net/P1Protocol.swift; display bridge only)

    private static func p1ProtocolErrorMessage(_ error: P1ProtocolError) -> String {
        switch error {
        case .violation(let message):
            return L10n.f("dsh-m/2 协议异常：%@", message)
        case .frameTooLarge(let bytes, let limit):
            return L10n.f("dsh-m/2 单帧 %lldB 超过上限 %lldB", bytes, limit)
        }
    }

 // MARK: - UserQuestionSubmitError (Protocol/UserQuestionModels.swift)

    private static func submitErrorMessage(_ error: UserQuestionSubmitError) -> String {
        switch error {
        case .callNotFound(let callId):
            return L10n.f("该问答已不在等待队列中（callId: %@），已刷新状态", callId)
        case .noLiveRequest:
            return L10n.t("本机没有这条问答的实时等待请求（可能已在桌面端作答或等待已超时），请刷新后重试")
        case .unsupportedState(let raw):
            return L10n.f("不支持的问答状态：%@", raw.isEmpty ? L10n.t("未知") : raw)
        case .alreadySubmitting:
            return L10n.t("该问答正在提交中，请稍候")
        }
    }

 // MARK: - POSIX / Network.framework

    static func message(posixCode: Int32, detail: String) -> String {
        let readable: String
        switch posixCode {
        case 61: readable = L10n.t("无法连接 Mac（连接被拒绝：地址或端口不可达）")
        case 60: readable = L10n.t("连接 Mac 超时")
        case 65: readable = L10n.t("Mac 主机不可达，请确认 iPhone 与 Mac 在同一 Wi-Fi")
        case 51: readable = L10n.t("网络不可达，请检查 Wi-Fi 或蜂窝网络设置")
        case 54: readable = L10n.t("连接被重置，请重试")
        case 57: readable = L10n.t("网络连接已断开")
        case 50: readable = L10n.t("网络接口异常，请重试")
        default: readable = L10n.f("网络错误：%@", detail)
        }
        return L10n.f("%@（code: %lld）", readable, Int(posixCode))
    }
}
