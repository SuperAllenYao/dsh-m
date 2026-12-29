import SwiftUI

struct RootView: View {
    @EnvironmentObject private var app: AppModel
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        ZStack {
            Theme.Palette.background.ignoresSafeArea()
            if case .pairing = app.route {
 // 多 Mac（AC-14 / DD-07）：没有档案 → 首次配对整页（#first-run）。
                PairingView()
            } else {
 // (requirement): native iOS navigation. NavigationStack
 // is backed by UINavigationController, so the left-edge swipe and
 // the push/pop transition are Apple's own — the custom
 // DragGesture layer was removed. The workspace list is the stack
 // root and stays mounted under a pushed detail (the list is never
 // torn down while a session is open, so returning is instant).
                NavigationStack(path: navPath) {
                    WorkspaceListView()
                        .toolbar(.hidden, for: .navigationBar)
                        .navigationDestination(for: RootNavTarget.self) { target in
                            switch target {
                            case .search:
                                SessionSearchView(model: app.searchModel)
                                    .toolbar(.hidden, for: .navigationBar)
                            case .session(let sessionTarget):
 // P0：只有栈顶详情参与渲染/发布；被上层子会话覆盖的父页
 // 暂停派生更新（数据加载与订阅不暂停，见 setDetailCovered）。
                                let isTopmost = app.sessionNavPath().last == .session(sessionTarget)
                                SessionDetailView(
                                    address: sessionTarget.address,
                                    subagentContext: sessionTarget.subagentContext
                                )
                                .environment(\.sessionDetailIsTopmost, isTopmost)
 // Identity must change between sessions (
 // device regression): when a deep link REPLACES the
 // top path element, the destination slot survives and
 // @StateObject would otherwise keep the previous
 // session's viewModel (title stayed on the old page).
                                .id(sessionTarget.address.sessionId)
                                .toolbar(.hidden, for: .navigationBar)
 // Re-enable Apple's own edge-swipe pop (bar hidden =>
 // UIKit gates its recognizer; see the file header).
                                .background(SystemEdgePopBridge())
                            }
                        }
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(Theme.Palette.accent)
        .environment(\.locale, app.language.locale ?? Locale.current)
        .overlay(alignment: .bottom) {
            toastOverlay
        }
        .overlay(alignment: .topLeading) {
            VStack(alignment: .leading, spacing: 0) {
                e2ePushMarkers
                e2eFirstScreenMarkers
            }
        }
 // 多 Mac（AC-14 / DD-07）：已有档案时配对页以 sheet 呈现——可取消、可下拉关，当前连接不动。
        .sheet(isPresented: pairingSheetPresented) {
            PairingView()
                .environmentObject(app)
        }
 // 多 Mac（AC-21 / #unpair-offline）：解绑只删了手机这边时弹系统 alert 说明「这台 Mac 仍记得本手机」。
        .alert(
            app.macController.pendingAlert?.title ?? "",
            isPresented: macAlertPresented,
            presenting: app.macController.pendingAlert
        ) { _ in
            Button(app.macController.pendingAlert?.dismissTitle ?? MacProfileTexts.ok) {
                app.macController.dismissAlert()
            }
        } message: { alert in
            Text(alert.message)
        }
        .task {
            app.start()
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .active:
 // P0-5: reuse the live TLS/mux when possible; only reconnect when
 // the transport is actually down (decision lives in AppModel so it
 // is unit-testable and cannot duplicate an in-flight attempt).
                app.handleAppBecameActive()
                app.push.reRegister()
            case .background:
                app.handleAppEnteredBackground()
            default:
                break
            }
        }
    }

 /// 多 Mac：配对面板的呈现绑定——控制器说「显示」且确实有档案（无档案时是整页）才弹 sheet；
 /// 来源是设置页时由 `SettingsView` 自己叠放呈现（DEF-014：设置 sheet 在场时根层 sheet 呈现不了），这里不弹；
 /// 用户下拉 / 点取消时经 `dismissPairingSheet()` 只收面板、不动任何状态（AC-14）。
    private var pairingSheetPresented: Binding<Bool> {
        Binding(
            get: {
                app.macController.showPairingSheet
                    && app.macController.pairingSheetOrigin == .root
                    && !app.macController.profiles.isEmpty
            },
            set: { presented in
                if !presented { app.macController.dismissPairingSheet() }
            }
        )
    }

 /// 多 Mac：AC-21 系统 alert 的呈现绑定（数据在 `macController.pendingAlert`）。
    private var macAlertPresented: Binding<Bool> {
        Binding(
            get: { app.macController.pendingAlert != nil },
            set: { presented in
                if !presented { app.macController.dismissAlert() }
            }
        )
    }

 /// The stack path is a pure function of `route` + `subagentRoute`; pops the
 /// user drives (system back) write back through `applySessionNavPath`.
 /// Pushes only ever originate in the model, so the two can never fight.
    private var navPath: Binding<[RootNavTarget]> {
        Binding(
            get: { app.sessionNavPath() },
 // P0：用户 pop 回写模型必须**瞬时无动画**（见 AppModel
 // applySessionNavPath）——转场进行中带 animated 的 setViewControllers
 // 会触发 NavigationStackCoordinator 断言崩溃（两步真机 ips）。
            set: { app.applySessionNavPath($0) }
        )
    }

 /// M4 §3.5: transient feedback for notification-action approvals
 /// ("allowed" / "rejected" / fallback hint). Auto-dismissed by
 /// `AppModel.showToast`.
    @ViewBuilder
    private var toastOverlay: some View {
        if let toast = app.toast {
            Text(toast)
                .font(Theme.Typography.caption)
                .foregroundStyle(Theme.Palette.textPrimary)
                .padding(.horizontal, Theme.Spacing.m)
                .padding(.vertical, Theme.Spacing.s)
                .background(Theme.Palette.surface, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.Palette.border, lineWidth: 1))
                .padding(.bottom, 48)
                .transition(.opacity)
                .accessibilityIdentifier("app-toast")
        }
    }

 /// E2E-only visibility markers: silent pushes
 /// received and the last notification-action approval result, read by the
 /// real-device release script. Hidden leaf elements — the container carries no
 /// accessibilityIdentifier (a container id would shadow them).
    @ViewBuilder
    private var e2ePushMarkers: some View {
        if app.isE2EMode {
            VStack(alignment: .leading, spacing: 0) {
                Text("push-sync-count")
                    .font(.system(size: 1))
                    .frame(width: 2, height: 2)
                    .opacity(0.02)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("push-sync-count")
                    .accessibilityLabel(String(app.silentPushCount))
                    .accessibilityValue(String(app.silentPushCount))
                Text("push-approval-result")
                    .font(.system(size: 1))
                    .frame(width: 2, height: 2)
                    .opacity(0.02)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("push-approval-result")
                    .accessibilityLabel(app.lastApprovalActionResult ?? "none")
                    .accessibilityValue(app.lastApprovalActionResult ?? "none")
            }
        }
    }

 /// E2E-only first-screen / foreground-resume evidence (P0-4/P0-5). Values are
 /// nil outside E2E, so production builds render nothing. Hidden leaf elements
 /// with their own identifiers; the VStack container carries no id (a 容
 /// a container id would shadow them).
    @ViewBuilder
    private var e2eFirstScreenMarkers: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let metrics = app.firstScreenMetricsValue {
                Text("first-screen-metrics")
                    .font(.system(size: 1))
                    .frame(width: 2, height: 2)
                    .opacity(0.02)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("first-screen-metrics")
                    .accessibilityLabel(metrics)
                    .accessibilityValue(metrics)
            }
            if let metrics = app.foregroundMetricsValue {
                Text("foreground-metrics")
                    .font(.system(size: 1))
                    .frame(width: 2, height: 2)
                    .opacity(0.02)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("foreground-metrics")
                    .accessibilityLabel(metrics)
                    .accessibilityValue(metrics)
            }
 // E2E-only navigation debug trail (device app stdout is not captured
 // by xcodebuild; the hidden marker value is readable from the test).
            if app.isE2EMode {
                Text("nav-debug")
                    .font(.system(size: 1))
                    .frame(width: 2, height: 2)
                    .opacity(0.02)
                    .allowsHitTesting(false)
                    .accessibilityIdentifier("nav-debug")
                    .accessibilityLabel("nav-debug")
                    .accessibilityValue(app.navDebugLog)
            }
        }
    }
}

#Preview {
    RootView().environmentObject(AppModel())
}
