import AppKit
import OmnisCore
import UserNotifications

/// Mac notifications for project sessions: Claude finished, or Claude needs you. Clicking one opens the
/// dashboard on that session's tab. macOS asks the user once whether OMNIS may show notifications.
@MainActor
final class ProjectNotifier: NSObject, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()
    private var asked = false
    /// Opens a tab when its notification is clicked.
    var open: ((UUID) -> Void)?

    override init() {
        super.init()
        center.delegate = self
    }

    func post(title: String, body: String, tab: UUID) {
        let send = { [center] in
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body.isEmpty ? "Open project mode to see it." : body
            content.sound = .default
            content.userInfo = ["tab": tab.uuidString]
            // One notification per tab at a time: a newer one replaces the last.
            center.add(UNNotificationRequest(identifier: "project-\(tab.uuidString)", content: content, trigger: nil))
        }
        if asked { send(); return }
        asked = true
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            if granted { send() }
        }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                            withCompletionHandler completionHandler: @escaping () -> Void) {
        let tab = (response.notification.request.content.userInfo["tab"] as? String).flatMap(UUID.init(uuidString:))
        Task { @MainActor in
            if let tab { self.open?(tab) }
            completionHandler()
        }
    }

    /// Shown even while OMNIS is in front, since the user may be in another tab or window of it.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                            withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }
}

/// Gives OMNIS's assistant the open project sessions. The model behind it is set once project mode exists.
final class ProjectBridge: ProjectSessionsProviding, @unchecked Sendable {
    @MainActor weak var model: ProjectModeModel?

    func sessions() async -> [ProjectSessionInfo] {
        await MainActor.run { model?.sessionInfos() ?? [] }
    }

    func send(_ id: UUID, prompt: String) async throws {
        try await MainActor.run {
            guard let model else { throw ToolRefusal("project mode is not available") }
            try model.send(id, prompt: prompt)
        }
    }
}
