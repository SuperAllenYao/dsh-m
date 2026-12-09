import UIKit
import UserNotifications

extension Notification.Name {
 /// object = device token hex string; userInfo["error"] on failure.
    static let dshmPushTokenReceived = Notification.Name("com.dshm.pushTokenReceived")
 /// object = sessionId (String?) from the tapped notification.
    static let dshmPushNotificationTapped = Notification.Name("com.dshm.pushNotificationTapped")
 /// object = `PushApprovalRoute` (allow/deny decision or invalid-payload
 /// fallback) from an approval notification action (M4 §3).
    static let dshmPushApprovalAction = Notification.Name("com.dshm.pushApprovalAction")
 /// object = `SilentPushEnvelope`; userInfo carries reason/sessionId (M4 §4).
    static let dshmSilentPushReceived = Notification.Name("com.dshm.silentPushReceived")
}

/// UIKit delegate needed for remote-notification registration callbacks. SwiftUI
/// `App` receives it through `@UIApplicationDelegateAdaptor`.
final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
 /// App 层模型，由 `DSHmApp` 注入：前台通知展示判定需要当前路由与当前 Mac。
    weak var appModel: AppModel?

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
 // netlog T-02：常开网络日志从进程启动即开始写；`env` 每次启动只写一次
 //（schema/app/os/model/interfaces/vpnHint，AC-02/AC-12）。
        NetworkLog.start()
        NetworkLog.record("env", NetlogEnv.fields())
        NetlogLifecycle.record("launch")
        UNUserNotificationCenter.current().delegate = self
 // M4 §3: register the approval category before any notification arrives.
 // Both actions require the device to be unlocked before iOS hands the
 // response to the app.
        UNUserNotificationCenter.current().setNotificationCategories([PushActionRouter.makeApprovalCategory()])
        return true
    }

 /// netlog T-02（DD-02）：进后台用一次短后台任务把写者队列排空后立即结束。
 /// `NetworkLog.flush()` 在写者串行队列上同步执行（阻塞到已入队事件写盘），
 /// 因此 begin/endBackgroundTask 成对且不需要额外等待。
    func applicationDidEnterBackground(_ application: UIApplication) {
        let task = application.beginBackgroundTask(withName: "com.dshm.netlog.flush") {}
        NetworkLog.flush()
        application.endBackgroundTask(task)
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        NotificationCenter.default.post(
            name: .dshmPushTokenReceived,
            object: PushTokenFormatter.hex(deviceToken)
        )
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        NotificationCenter.default.post(
            name: .dshmPushTokenReceived,
            object: nil,
            userInfo: ["error": error.localizedDescription]
        )
    }

 // Foreground presentation: keep the notification visible while the app is open,
 // except when the user is already looking at the very session that push belongs
 // to — that banner is pure noise (the detail page already shows live content).
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let userInfo = notification.request.content.userInfo
        Task { @MainActor [weak self] in
            let payload = PushNotificationPayload(userInfo: userInfo)
            let suppress = AppModel.shouldSuppressForegroundPush(
                appIsActive: UIApplication.shared.applicationState == .active,
                currentRoute: self?.appModel?.route ?? .pairing,
                payloadSessionId: payload.sessionId,
                payloadHostId: payload.hostId,
                currentHostId: self?.appModel?.macController.current?.credentials.hostId
            )
            if !suppress {
 // AC-13/AC-14：前台展示了推送（提问/审批/状态变化）时广播一次
 // 「列表可刷新」提示。`$events` 之外的这条通道保证用户**停在列表页**时，
 // 卡片状态也能在推送到达后立即收敛，而不是等下一次 15s 兜底快照。
 // 被抑制时不广播：用户正停在会话详情页，列表不可见，页面本身有实时流。
                NotificationCenter.default.post(
                    name: .dshmPushPresentedInForeground,
                    object: nil,
                    userInfo: userInfo
                )
            }
            completionHandler(suppress ? [] : [.banner, .list, .sound])
        }
    }

 // Notification response: default tap deep-links to the session; the approval
 // actions are routed to AppModel, which answers `$events/result` with a
 // bounded retry and falls back to opening the session (M4 §3).
    func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        let route = PushActionRouter.route(userInfo: userInfo, actionIdentifier: response.actionIdentifier)
        switch route {
        case .approval, .fallback:
 // UIKit can deliver this response before SwiftUI builds AppModel
 // (app launched from a locked-screen action); park the route so the
 // cold-launch path is not lost, then post it for the normal path.
            PushActionInbox.shared.store(route)
            NotificationCenter.default.post(name: .dshmPushApprovalAction, object: route)
        case .deepLink(let sessionId):
 // Cold launch: AppModel may not exist yet, so park the id for
 // `AppModel.init` to drain; the NotificationCenter post remains the
 // primary path when the app is already running.
 // 多 Mac（DD-09）：把 payload 里的来源 `hostId` 一起带上——AppModel 先按它定位 / 切换 Mac 再开会话；
 // 旧插件不带 → nil → 沿用在当前连接里打开。
            let hostId = PushNotificationPayload(userInfo: userInfo).hostId
            PushDeepLinkInbox.shared.store(sessionId: sessionId, hostId: hostId)
            NotificationCenter.default.post(
                name: .dshmPushNotificationTapped,
                object: sessionId,
                userInfo: ["hostId": hostId as Any]
            )
        case .ignored:
            break
        }
        completionHandler()
    }

 // M4 §4: silent (content-available) pushes only pre-warm data; they never
 // approve or answer anything. Alert pushes report `.noData`.
    func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        let envelope = SilentPushEnvelope(userInfo: userInfo)
        guard envelope.isSilent else {
            completionHandler(.noData)
            return
        }
        NotificationCenter.default.post(
            name: .dshmSilentPushReceived,
            object: envelope,
            userInfo: envelope.notificationUserInfo
        )
        completionHandler(.newData)
    }
}

extension Notification.Name {
 /// 前台展示了推送横幅：列表页据此静默刷新一次卡片状态（AC-13/AC-14）。
    static let dshmPushPresentedInForeground = Notification.Name("dshmPushPresentedInForeground")
}
