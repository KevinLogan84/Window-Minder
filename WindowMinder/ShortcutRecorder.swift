import AppKit
import SwiftUI

/// Records a global shortcut. The key code comes from the key-down event so it can be registered with Carbon.
struct ShortcutRecorder: View {
    let title: String
    @Binding var hotkey: StoredHotkey
    var otherHotkey: StoredHotkey = .cleared
    var onClear: (() -> Void)?
    @State private var recording = false
    @State private var hint: String?

    var body: some View {
        Button {
            recording.toggle()
            hint = nil
            if recording {
                NSApp.activate()
                NSApp.keyWindow?.makeKey()
            }
        } label: {
            HStack(alignment: .center, spacing: 12) {
                Text(title)
                    .font(.body)
                    .foregroundStyle(.primary)
                Spacer(minLength: 12)
                Text(capsuleText)
                    .font(.body.monospaced())
                    .foregroundStyle(recording ? Color.accentColor : Color.primary)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background {
                        RoundedRectangle(cornerRadius: 6)
                            .fill(recording ? Color.accentColor.opacity(0.15) : Color(nsColor: .controlBackgroundColor))
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 6)
                            .strokeBorder(recording ? Color.accentColor : Color.secondary.opacity(0.45), lineWidth: recording ? 2 : 1)
                    }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title) shortcut")
        .accessibilityValue(recording ? (hint ?? "Recording") : HotkeyFormatting.displayString(for: hotkey))
        .accessibilityHint(HotkeyPolicy.recorderHint)
        .background {
            KeyDownCatcher(isRecording: recording) { event in
                handle(event)
            } onStopped: {
                recording = false
            }
        }
    }

    private var capsuleText: String {
        if recording {
            return hint ?? "Type shortcut…"
        }
        return HotkeyFormatting.displayString(for: hotkey)
    }

    private func handle(_ event: NSEvent) {
        let relevant = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let modifiers = CarbonModifiers.carbon(from: relevant)
        switch HotkeyPolicy.recorderDecision(keyCode: UInt32(event.keyCode), modifiers: modifiers) {
        case .cancel:
            recording = false
            hint = nil
        case .clear:
            recording = false
            hint = nil
            if let onClear {
                onClear()
            } else {
                hotkey = .cleared
            }
        case .reject(let reason):
            hint = reason
        case .accept(let combo):
            if HotkeyPolicy.conflicts(combo, otherHotkey.combo) {
                hint = HotkeyPolicy.duplicateShortcut
                return
            }
            hotkey = StoredHotkey(combo)
            recording = false
            hint = nil
        }
    }
}

private struct KeyDownCatcher: NSViewRepresentable {
    var isRecording: Bool
    var onKey: @MainActor (NSEvent) -> Void
    var onStopped: @MainActor () -> Void

    func makeNSView(context: Context) -> KeyMonitorView {
        let view = KeyMonitorView()
        view.onKey = onKey
        view.onStopped = onStopped
        return view
    }

    func updateNSView(_ nsView: KeyMonitorView, context: Context) {
        nsView.onKey = onKey
        nsView.onStopped = onStopped
        nsView.isRecording = isRecording
    }
}

@MainActor
private final class KeyMonitorView: NSView {
    var onKey: (@MainActor (NSEvent) -> Void)?
    var onStopped: (@MainActor () -> Void)?
    var isRecording = false {
        didSet {
            guard isRecording != oldValue else { return }
            if isRecording {
                start()
            } else {
                stop()
            }
        }
    }

    private var monitor: Any?
    private var windowObservers: [NSObjectProtocol] = []
    private static weak var active: KeyMonitorView?

    override func isAccessibilityElement() -> Bool { false }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil, isRecording {
            cancelRecording()
        }
    }

    private func start() {
        if let other = Self.active, other !== self {
            other.cancelRecording()
        }
        Self.active = self
        observeWindowLifecycle()
        guard monitor == nil else { return }
        // The handler is @Sendable and must return before the event is delivered.
        // AppKit calls it on the main thread.
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consume = MainActor.assumeIsolated { [weak self] () -> Bool in
                guard let view = self, view.isRecording else { return false }
                view.onKey?(event)
                return true
            }
            return consume ? nil : event
        }
    }

    private func observeWindowLifecycle() {
        removeWindowObservers()
        guard let window else { return }
        let names: [Notification.Name] = [
            NSWindow.willCloseNotification,
            NSWindow.didResignKeyNotification,
        ]
        for name in names {
            let token = NotificationCenter.default.addObserver(
                forName: name,
                object: window,
                queue: .main
            ) { [weak self] _ in
                guard let view = self else { return }
                MainActor.assumeIsolated {
                    view.cancelRecording()
                }
            }
            windowObservers.append(token)
        }
    }

    private func removeWindowObservers() {
        for token in windowObservers {
            NotificationCenter.default.removeObserver(token)
        }
        windowObservers.removeAll()
    }

    private func cancelRecording() {
        let wasRecording = isRecording || monitor != nil
        stop()
        if wasRecording {
            onStopped?()
        }
    }

    private func stop() {
        removeWindowObservers()
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
        if Self.active === self {
            Self.active = nil
        }
    }

    deinit {
        let monitor = self.monitor
        let observers = self.windowObservers
        let view = self
        // The view is released on the main thread. deinit itself is nonisolated.
        MainActor.assumeIsolated {
            for token in observers {
                NotificationCenter.default.removeObserver(token)
            }
            if let monitor {
                NSEvent.removeMonitor(monitor)
            }
            if Self.active === view {
                Self.active = nil
            }
        }
    }
}
