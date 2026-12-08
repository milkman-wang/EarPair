import AppKit
import SwiftUI

private struct EarPairUIVisibleKey: EnvironmentKey {
    static let defaultValue = true
}

extension EnvironmentValues {
    var earPairUIVisible: Bool {
        get { self[EarPairUIVisibleKey.self] }
        set { self[EarPairUIVisibleKey.self] = newValue }
    }
}

/// 跟踪宿主 NSWindow 是否真正在屏幕上可见（包含菜单栏面板收起、窗口关闭、最小化、完全被遮挡）。
/// SwiftUI 的 MenuBarExtra(.window) 在收起后不会触发 onDisappear，必须靠 NSWindow 状态才能停掉隐藏动画和重排。
struct WindowVisibilityProbe: NSViewRepresentable {
    var onChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> ProbeView {
        let view = ProbeView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: ProbeView, context: Context) {
        nsView.onChange = onChange
        nsView.refresh()
    }

    final class ProbeView: NSView {
        var onChange: (@MainActor (Bool) -> Void)?
        private weak var observedWindow: NSWindow?
        private var observers: [NSObjectProtocol] = []
        private var visibleKVO: NSKeyValueObservation?
        private var lastReported: Bool?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            attach(to: window)
            refresh()
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        deinit {
            let center = NotificationCenter.default
            for token in observers { center.removeObserver(token) }
            visibleKVO?.invalidate()
        }

        private func attach(to newWindow: NSWindow?) {
            guard newWindow !== observedWindow else { return }
            let center = NotificationCenter.default
            for token in observers { center.removeObserver(token) }
            observers.removeAll()
            visibleKVO?.invalidate()
            visibleKVO = nil
            observedWindow = newWindow
            guard let newWindow else { return }

            let names: [Notification.Name] = [
                NSWindow.didBecomeKeyNotification,
                NSWindow.didResignKeyNotification,
                NSWindow.didExposeNotification,
                NSWindow.willCloseNotification,
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
                NSWindow.didChangeOcclusionStateNotification,
            ]
            for name in names {
                observers.append(center.addObserver(forName: name, object: newWindow, queue: .main) { [weak self] note in
                    let closing = note.name == NSWindow.willCloseNotification
                    Task { @MainActor [weak self] in
                        self?.report(closing ? false : self?.computeVisible() ?? false)
                    }
                })
            }
            visibleKVO = newWindow.observe(\.isVisible, options: [.initial, .new]) { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.refresh()
                }
            }
        }

        private func computeVisible() -> Bool {
            guard let window else { return false }
            return window.isVisible && !window.isMiniaturized && window.occlusionState.contains(.visible)
        }

        func refresh() {
            let visible = computeVisible()
            Task { @MainActor [weak self] in
                self?.report(visible)
            }
        }

        @MainActor
        private func report(_ visible: Bool) {
            guard lastReported != visible else { return }
            lastReported = visible
            onChange?(visible)
        }
    }
}
