import FerryKit
import UIKit
import UserNotifications

/// Ferry's notifications (PLAN.md Phase 5): a finished file passively, in one thread; one that
/// needs attention actively, with Retry, Paste a new link and Remove; nothing while Ferry is in
/// front. Each download posts under its own identifier, so a later state replaces the earlier one.
@MainActor
final class Notifier: NSObject, UNUserNotificationCenterDelegate {
    static let finishedKey = "notifyFinished"
    static let attentionKey = "notifyAttention"
    static let askedKey = "notificationsAsked"
    private static let attentionCategory = "attention"

    /// The owner's two switches, on unless turned off.
    static var finishedOn: Bool { UserDefaults.standard.object(forKey: finishedKey) as? Bool ?? true }
    static var attentionOn: Bool { UserDefaults.standard.object(forKey: attentionKey) as? Bool ?? true }

    private let center = UNUserNotificationCenter.current()
    private(set) var authorized = false
    /// What a notification's action asks of the app; set by the model.
    var retry: (Int64) -> Void = { _ in }
    var pasteNewLink: (Int64) -> Void = { _ in }
    var remove: (Int64) -> Void = { _ in }

    override init() {
        super.init()
        center.delegate = self
        // Each opens Ferry: in the background iOS holds the store suspended and refuses the write,
        // and the pasteboard is read where iOS asks about pasting.
        let retry = UNNotificationAction(identifier: "retry", title: "Retry", options: [.foreground])
        let paste = UNNotificationAction(identifier: "paste", title: "Paste a new link", options: [.foreground])
        let remove = UNNotificationAction(identifier: "remove", title: "Remove", options: [.destructive, .foreground])
        center.setNotificationCategories([UNNotificationCategory(identifier: Self.attentionCategory, actions: [retry, paste, remove],
                                                                 intentIdentifiers: [])])
        Task { await readAuthorization() }
        // The owner may change it in iOS Settings at any time; back in Ferry is when it is read.
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in await self?.readAuthorization() }
        }
    }

    func readAuthorization() async {
        let status = await center.notificationSettings().authorizationStatus
        authorized = [.authorized, .provisional, .ephemeral].contains(status)
    }

    /// Whether iOS refused, for Settings; asked only once the question was put.
    func denied() async -> Bool {
        await center.notificationSettings().authorizationStatus == .denied
    }

    /// Asked after the first download starts, where the question makes sense, and only once.
    func askOnce() {
        guard !UserDefaults.standard.bool(forKey: Self.askedKey) else { return }
        UserDefaults.standard.set(true, forKey: Self.askedKey)
        Task {
            // A refusal is the owner's answer, and Settings then says how to change it.
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
            await readAuthorization()
        }
    }

    /// An engine wrote what happened to a download: posted by the owner's rules. Told by the
    /// engine, not read from the store, which iOS holds suspended while Ferry is in the background.
    func notice(_ record: DownloadRecord, _ kind: NotificationRule.Kind) {
        let inFront = UIApplication.shared.applicationState == .active
        guard NotificationRule.posts(kind, ferryInFront: inFront, authorized: authorized,
                                     finishedOn: Self.finishedOn, attentionOn: Self.attentionOn) else { return }
        post(kind, record)
    }

    private func post(_ kind: NotificationRule.Kind, _ record: DownloadRecord) {
        guard let id = record.id else { return }
        let content = UNMutableNotificationContent()
        content.title = record.fileName ?? URL(string: record.url)?.lastPathComponent ?? "Download"
        switch kind {
        case .finished:
            content.body = record.totalBytes.map { "Downloaded · \(Format.bytes($0))" } ?? "Downloaded"
            content.threadIdentifier = "finished"
            content.interruptionLevel = .passive
        case .startedWithRoom:
            content.body = "Started: there is room for it now"
            content.threadIdentifier = "finished"
            content.interruptionLevel = .passive
        case .needsAttention:
            content.body = Fault(record.lastError).short
            content.threadIdentifier = "attention"
            content.categoryIdentifier = Self.attentionCategory
            content.interruptionLevel = .active
            content.sound = .default
        }
        content.userInfo = ["id": id]
        let request = UNNotificationRequest(identifier: NotificationRule.identifier(id), content: content, trigger: nil)
        center.add(request) { error in
            EventLog.shared.append(error.map { "notify-failed id=\(id) \($0)" } ?? "notified id=\(id) \(kind)")
        }
    }

    /// The file was opened or removed: its notification has said all it had to.
    func clear(_ ids: [Int64]) {
        center.removeDeliveredNotifications(withIdentifiers: ids.map(NotificationRule.identifier))
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let id = response.notification.request.content.userInfo["id"] as? Int64 else { return }
        let action = response.actionIdentifier
        await MainActor.run {
            switch action {
            case "retry": retry(id)
            case "paste": pasteNewLink(id)
            case "remove": remove(id)
            default: break
            }
        }
    }

    /// Ferry in front shows it in the row; a notification would only repeat it.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        []
    }
}
