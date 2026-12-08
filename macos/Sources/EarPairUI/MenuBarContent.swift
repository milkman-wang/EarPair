import AppKit
import EarPairCore
import SwiftUI

/// 菜单栏弹出面板：收起后自动卸载内部视图树，彻底停掉隐藏状态下的 SwiftUI 布局与动画重绘。
public struct MenuBarContent: View {
    let controller: ReceiverController
    @State private var isVisible = true

    public init(controller: ReceiverController) {
        self.controller = controller
    }

    public var body: some View {
        Group {
            if isVisible || !controller.isLiveMode {
                MenuBarBody(controller: controller)
                    .environment(\.earPairUIVisible, isVisible || !controller.isLiveMode)
            } else {
                Color.clear.frame(width: 300, height: 1)
            }
        }
        .background {
            if controller.isLiveMode {
                WindowVisibilityProbe { visible in
                    if isVisible != visible { isVisible = visible }
                    controller.setPanelVisible(visible)
                }
                .frame(width: 0, height: 0)
            }
        }
        .onDisappear {
            if controller.isLiveMode {
                isVisible = false
                controller.setPanelVisible(false)
            }
        }
    }
}

private struct MenuBarBody: View {
    @ObservedObject var controller: ReceiverController
    @ObservedObject var spatial: SpatialController
    @Environment(\.openWindow) private var openWindow

    init(controller: ReceiverController) {
        self.controller = controller
        spatial = controller.spatial
    }

    private var updates: UpdateController { controller.updates }

    var body: some View {
        VStack(spacing: 0) {
            RouteView(nodes: [controller.senderNode, controller.outputNode], links: [controller.panelLink],
                      metrics: .panel)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(controller.routeAccessibilityLabel)
                .padding(.top, 18)
            if let message = controller.failureMessage {
                ErrorRow(message: message).padding(.top, 16)
            } else if controller.linkState == .waiting {
                AddressRows(addresses: controller.localAddresses, centered: false).padding(.top, 16)
            }
            VolumeRow(controller: controller, style: .panel).padding(.top, 14)
            HStack(spacing: 8) {
                ToggleTile(title: Text("Mute", bundle: .module), systemImage: "speaker.slash.fill",
                           isOn: $controller.muted)
                ToggleTile(title: Text("Auto level", bundle: .module), systemImage: "wand.and.stars",
                           isOn: $controller.autoLevel)
            }
            .padding(.top, 12)
            HStack(spacing: 8) {
                // 还没设置过位置时，点它打开主窗口的空间音频页
                ToggleTile(title: Text("Spatial audio", bundle: .module), systemImage: "headphones",
                           isOn: Binding(get: { spatial.enabled }, set: { _ in spatial.toggleFromPanel() }))
                Spacer(minLength: 0).frame(maxWidth: .infinity)
            }
            .padding(.top, 8)
            Divider().padding(.vertical, 8)
            UpdateRow(updates: updates)
            MenuRow(title: Text("Open EarPair", bundle: .module)) {
                NSApp.activate()
                openWindow(id: MainWindow.id)
            }
            MenuRow(title: Text("Check for Updates…", bundle: .module)) { updates.checkFromMenu() }
            MenuRow(title: Text("Quit EarPair", bundle: .module), shortcut: "⌘Q") {
                NSApplication.shared.terminate(nil)
            }
            .keyboardShortcut("q")
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 8)
        .frame(width: 300)
        .animation(.smooth(duration: 0.3), value: controller.linkState)
    }
}
