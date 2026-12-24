import AppKit
import SwiftUI
import UserNotifications

/// Non-activating floating incoming-call HUD (`NSPanel`) that appears over full-screen Spaces
/// without stealing focus, paired with `UNUserNotificationCenter` time-sensitive actions.
@MainActor
final class IncomingCallHUDController {
    private var panel: NSPanel?
    private let onAnswer: () -> Void
    private let onDecline: () -> Void

    init(onAnswer: @escaping () -> Void, onDecline: @escaping () -> Void) {
        self.onAnswer = onAnswer
        self.onDecline = onDecline
        configureNotificationCategories()
    }

    func present(callerName: String, number: String) {
        dismiss()

        let content = IncomingCallBannerView(
            callerName: callerName,
            number: number,
            onAnswer: { [weak self] in
                self?.dismiss()
                self?.onAnswer()
            },
            onDecline: { [weak self] in
                self?.dismiss()
                self?.onDecline()
            }
        )

        let hosting = NSHostingView(rootView: content)
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 340, height: 96),
            styleMask: [.nonactivatingPanel, .hudWindow, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.level = .floating
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.contentView = hosting

        if let screen = NSScreen.main {
            let visible = screen.visibleFrame
            let x = visible.maxX - 360
            let y = visible.maxY - 116
            panel.setFrameOrigin(NSPoint(x: x, y: y))
        }
        panel.orderFrontRegardless()
        self.panel = panel

        postNotification(callerName: callerName, number: number)
    }

    func dismiss() {
        panel?.orderOut(nil)
        panel = nil
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ["jiojoin-incoming"])
    }

    private func configureNotificationCategories() {
        let answer = UNNotificationAction(identifier: "ANSWER_CALL", title: "Answer", options: [.foreground])
        let decline = UNNotificationAction(identifier: "DECLINE_CALL", title: "Decline", options: [.destructive])
        let category = UNNotificationCategory(
            identifier: "INCOMING_CALL",
            actions: [answer, decline],
            intentIdentifiers: [],
            options: []
        )
        UNUserNotificationCenter.current().setNotificationCategories([category])
    }

    private func postNotification(callerName: String, number: String) {
        let content = UNMutableNotificationContent()
        content.title = callerName
        content.body = number == callerName ? "Incoming JioFiber call" : number
        content.categoryIdentifier = "INCOMING_CALL"
        content.interruptionLevel = .timeSensitive
        content.sound = .default

        let req = UNNotificationRequest(identifier: "jiojoin-incoming", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req)
    }
}

private struct IncomingCallBannerView: View {
    let callerName: String
    let number: String
    let onAnswer: () -> Void
    let onDecline: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(callerName)
                    .font(.headline)
                    .lineLimit(1)
                Text(number == callerName ? "Incoming JioFiber call" : number)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button(action: onDecline) {
                Image(systemName: "phone.down.fill")
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .clipShape(Circle())
            .help("Decline")

            Button(action: onAnswer) {
                Image(systemName: "phone.fill")
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.borderedProminent)
            .tint(.green)
            .clipShape(Circle())
            .help("Answer")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.separator, lineWidth: 0.5)
        )
    }
}
