import AppKit
import SwiftUI

// MARK: - User Preferences (Per-Mac UI Scale & Log Font Size)

enum TypographyPreferences {
    static let uiZoomScaleKey = "ToolDock.uiZoomScale"
    static let logFontSizeKey = "ToolDock.logFontSize"
    static let fullScreenAutoBoostKey = "ToolDock.fullScreenAutoBoost"

    static let defaultUIZoomScale: Double = 1.0
    static let minUIZoomScale: Double = 0.85
    static let maxUIZoomScale: Double = 1.60
    static let uiZoomStep: Double = 0.10

    static let defaultLogFontSize: Double = 13.5
    static let minLogFontSize: Double = 10.0
    static let maxLogFontSize: Double = 24.0
    static let logFontStep: Double = 1.0

    static let fullScreenBoostMultiplier: Double = 1.08

    static func clampUIZoom(_ value: Double) -> Double {
        let clamped = min(maxUIZoomScale, max(minUIZoomScale, value))
        return (clamped * 100).rounded() / 100
    }

    static func clampLogFontSize(_ value: Double) -> Double {
        min(maxLogFontSize, max(minLogFontSize, value)).rounded()
    }

    static func currentUIZoomScale() -> Double {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: uiZoomScaleKey) != nil else {
            return defaultUIZoomScale
        }
        return clampUIZoom(defaults.double(forKey: uiZoomScaleKey))
    }

    static func currentLogFontSize() -> Double {
        let defaults = UserDefaults.standard
        guard defaults.object(forKey: logFontSizeKey) != nil else {
            return defaultLogFontSize
        }
        return clampLogFontSize(defaults.double(forKey: logFontSizeKey))
    }

    static func zoomIn() {
        UserDefaults.standard.set(clampUIZoom(currentUIZoomScale() + uiZoomStep), forKey: uiZoomScaleKey)
    }

    static func zoomOut() {
        UserDefaults.standard.set(clampUIZoom(currentUIZoomScale() - uiZoomStep), forKey: uiZoomScaleKey)
    }

    static func resetZoom() {
        UserDefaults.standard.set(defaultUIZoomScale, forKey: uiZoomScaleKey)
    }

    static func increaseLogFont() {
        UserDefaults.standard.set(clampLogFontSize(currentLogFontSize() + logFontStep), forKey: logFontSizeKey)
    }

    static func decreaseLogFont() {
        UserDefaults.standard.set(clampLogFontSize(currentLogFontSize() - logFontStep), forKey: logFontSizeKey)
    }

    static func resetLogFont() {
        UserDefaults.standard.set(defaultLogFontSize, forKey: logFontSizeKey)
    }
}

// MARK: - Scaled Desktop Typography Tokens

struct DesktopTypography: Equatable {
    let uiZoomScale: Double
    let logFontSize: Double
    let isFullScreen: Bool
    let fullScreenAutoBoost: Bool

    static let `default` = DesktopTypography(
        uiZoomScale: TypographyPreferences.defaultUIZoomScale,
        logFontSize: TypographyPreferences.defaultLogFontSize,
        isFullScreen: false,
        fullScreenAutoBoost: true
    )

    var effectiveScale: Double {
        let boost = (isFullScreen && fullScreenAutoBoost) ? TypographyPreferences.fullScreenBoostMultiplier : 1.0
        return uiZoomScale * boost
    }

    func size(_ base: CGFloat) -> CGFloat {
        (base * CGFloat(effectiveScale)).rounded(.toNearestOrAwayFromZero)
    }

    var pageTitle: Font { .system(size: size(20), weight: .semibold) }
    var title: Font { .system(size: size(16), weight: .semibold) }
    var sectionHeader: Font { .system(size: size(12.5), weight: .semibold) }
    var rowTitle: Font { .system(size: size(14.5), weight: .semibold) }
    var monoRowTitle: Font { .system(size: size(14), weight: .semibold, design: .monospaced) }

    var body: Font { .system(size: size(13.5), weight: .regular) }
    var bodyMedium: Font { .system(size: size(13.5), weight: .medium) }
    var bodySemibold: Font { .system(size: size(13.5), weight: .semibold) }
    var monoBody: Font { .system(size: size(13), weight: .regular, design: .monospaced) }
    var monoBodyMedium: Font { .system(size: size(13), weight: .medium, design: .monospaced) }

    var secondary: Font { .system(size: size(12.5), weight: .regular) }
    var secondaryMedium: Font { .system(size: size(12.5), weight: .medium) }
    var monoSecondary: Font { .system(size: size(12), weight: .regular, design: .monospaced) }
    var monoSecondaryMedium: Font { .system(size: size(12), weight: .medium, design: .monospaced) }

    var badge: Font { .system(size: size(11.5), weight: .semibold) }
    var monoBadge: Font { .system(size: size(11), weight: .semibold, design: .monospaced) }

    var emptyIcon: Font { .system(size: size(42)) }

    var effectiveLogFontSize: CGFloat {
        CGFloat(logFontSize * effectiveScale).rounded(.toNearestOrAwayFromZero)
    }

    var logFont: Font { .system(size: effectiveLogFontSize, design: .monospaced) }

    var primaryControlSize: ControlSize {
        effectiveScale >= 1.25 ? .large : .regular
    }

    var secondaryControlSize: ControlSize {
        effectiveScale >= 1.20 ? .regular : .small
    }
}

private struct DesktopTypographyKey: EnvironmentKey {
    static let defaultValue: DesktopTypography = .default
}

extension EnvironmentValues {
    var desktopTypography: DesktopTypography {
        get { self[DesktopTypographyKey.self] }
        set { self[DesktopTypographyKey.self] = newValue }
    }
}

// MARK: - Window Full-Screen Observer (macOS 14+ AppKit Bridge)

private struct WindowFullScreenObserver: NSViewRepresentable {
    @Binding var isFullScreen: Bool

    func makeNSView(context: Context) -> ObserverNSView {
        let view = ObserverNSView()
        view.onFullScreenChange = { fullScreen in
            DispatchQueue.main.async {
                if self.isFullScreen != fullScreen {
                    self.isFullScreen = fullScreen
                }
            }
        }
        return view
    }

    func updateNSView(_ nsView: ObserverNSView, context: Context) {
        nsView.onFullScreenChange = { fullScreen in
            DispatchQueue.main.async {
                if self.isFullScreen != fullScreen {
                    self.isFullScreen = fullScreen
                }
            }
        }
        nsView.syncCurrentWindowState()
    }

    final class ObserverNSView: NSView {
        var onFullScreenChange: ((Bool) -> Void)?
        private weak var observedWindow: NSWindow?
        private var observers: [NSObjectProtocol] = []

        deinit {
            removeObservers()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if observedWindow !== window {
                removeObservers()
                observedWindow = window
                if let window {
                    let center = NotificationCenter.default
                    let enter = center.addObserver(
                        forName: NSWindow.didEnterFullScreenNotification,
                        object: window,
                        queue: .main
                    ) { [weak self] _ in
                        self?.onFullScreenChange?(true)
                    }
                    let exit = center.addObserver(
                        forName: NSWindow.didExitFullScreenNotification,
                        object: window,
                        queue: .main
                    ) { [weak self] _ in
                        self?.onFullScreenChange?(false)
                    }
                    observers = [enter, exit]
                }
            }
            syncCurrentWindowState()
        }

        func syncCurrentWindowState() {
            guard let window else { return }
            onFullScreenChange?(window.styleMask.contains(.fullScreen))
        }

        private func removeObservers() {
            let center = NotificationCenter.default
            for observer in observers {
                center.removeObserver(observer)
            }
            observers.removeAll()
        }
    }
}

private struct DesktopTypographyRootModifier: ViewModifier {
    @AppStorage(TypographyPreferences.uiZoomScaleKey)
    private var uiZoomScale: Double = TypographyPreferences.defaultUIZoomScale

    @AppStorage(TypographyPreferences.logFontSizeKey)
    private var logFontSize: Double = TypographyPreferences.defaultLogFontSize

    @AppStorage(TypographyPreferences.fullScreenAutoBoostKey)
    private var fullScreenAutoBoost: Bool = true

    @State private var isFullScreen = false

    func body(content: Content) -> some View {
        let typography = DesktopTypography(
            uiZoomScale: TypographyPreferences.clampUIZoom(uiZoomScale),
            logFontSize: TypographyPreferences.clampLogFontSize(logFontSize),
            isFullScreen: isFullScreen,
            fullScreenAutoBoost: fullScreenAutoBoost
        )

        content
            .environment(\.desktopTypography, typography)
            .font(typography.body)
            .background(
                WindowFullScreenObserver(isFullScreen: $isFullScreen)
                    .frame(width: 0, height: 0)
            )
    }
}

extension View {
    /// Injects user-scaled desktop typography and automatic full-screen boost
    /// for windowed views and sheets. Do not apply to `MenuBarPopoverView`.
    func desktopTypographyRoot() -> some View {
        modifier(DesktopTypographyRootModifier())
    }
}

// MARK: - Toolbar Text Size Menu

struct TextSizeToolbarMenu: View {
    @AppStorage(TypographyPreferences.uiZoomScaleKey)
    private var uiZoomScale: Double = TypographyPreferences.defaultUIZoomScale

    @AppStorage(TypographyPreferences.logFontSizeKey)
    private var logFontSize: Double = TypographyPreferences.defaultLogFontSize

    @AppStorage(TypographyPreferences.fullScreenAutoBoostKey)
    private var fullScreenAutoBoost: Bool = true

    var body: some View {
        Menu {
            Text("Interface Zoom: \(Int(round(uiZoomScale * 100)))%")
            Button("Zoom In (⌘+)") {
                TypographyPreferences.zoomIn()
            }
            .disabled(uiZoomScale >= TypographyPreferences.maxUIZoomScale)

            Button("Zoom Out (⌘-)") {
                TypographyPreferences.zoomOut()
            }
            .disabled(uiZoomScale <= TypographyPreferences.minUIZoomScale)

            Button("Actual Size (100%)") {
                TypographyPreferences.resetZoom()
            }
            .disabled(abs(uiZoomScale - TypographyPreferences.defaultUIZoomScale) < 0.001)

            Toggle("Auto-Boost in Full Screen (+8%)", isOn: $fullScreenAutoBoost)

            Divider()

            Text("Log Font: \(Int(round(logFontSize))) pt")
            Button("Larger Log Text (⌥⌘+)") {
                TypographyPreferences.increaseLogFont()
            }
            .disabled(logFontSize >= TypographyPreferences.maxLogFontSize)

            Button("Smaller Log Text (⌥⌘-)") {
                TypographyPreferences.decreaseLogFont()
            }
            .disabled(logFontSize <= TypographyPreferences.minLogFontSize)

            Button("Reset Log Text") {
                TypographyPreferences.resetLogFont()
            }
            .disabled(abs(logFontSize - TypographyPreferences.defaultLogFontSize) < 0.001)
        } label: {
            Label("Text Size", systemImage: "textformat.size")
        }
        .help("Adjust interface zoom and log viewer font size")
    }
}

// MARK: - Shared Desktop Banners & Toast Overlay

struct DesktopDaemonBanner: View {
    @Environment(\.desktopTypography) private var typo
    let message: String
    let onRetry: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Circle()
                .fill(Color.orange)
                .frame(width: 9, height: 9)
            Text(message)
                .font(typo.body)
                .foregroundStyle(.primary)
                .lineLimit(3)
                .textSelection(.enabled)
            Spacer(minLength: 8)
            Button("Retry", action: onRetry)
                .controlSize(typo.secondaryControlSize)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.14))
    }
}

struct DesktopErrorBanner: View {
    @Environment(\.desktopTypography) private var typo
    let message: String
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .foregroundStyle(.red)
                .font(typo.bodyMedium)
            Text(message)
                .font(typo.body)
                .lineLimit(4)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(message, forType: .string)
            } label: {
                Label("Copy", systemImage: "doc.on.doc")
                    .font(typo.secondaryMedium)
            }
            .buttonStyle(.borderless)
            .frame(minWidth: 24, minHeight: 24)
            .contentShape(Rectangle())
            .help("Copy error message")
            .accessibilityLabel("Copy error message")

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(typo.secondaryMedium)
                    .frame(minWidth: 24, minHeight: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("Dismiss error")
            .accessibilityLabel("Dismiss error")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.red.opacity(0.12))
    }
}

struct DesktopToastOverlay: View {
    @Environment(\.desktopTypography) private var typo
    let message: String?

    var body: some View {
        Group {
            if let message, !message.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                        .font(typo.bodyMedium)
                    Text(message)
                        .font(typo.bodyMedium)
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color.secondary.opacity(0.25)))
                .shadow(color: Color.black.opacity(0.16), radius: 10, y: 4)
                .padding(.trailing, 20)
                .padding(.bottom, 20)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.18), value: message)
        .allowsHitTesting(false)
    }
}
