import Foundation
import UserNotifications

/// macOS notifications for long jobs that finish while you're doing something else.
enum Notifier {
    static var enabled: Bool {
        get { SyncEngine.defaults.object(forKey: "notifications") as? Bool ?? true }
        set { SyncEngine.defaults.set(newValue, forKey: "notifications") }
    }

    static func requestPermission() {
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    static func post(_ title: String, _ body: String) {
        guard enabled, Bundle.main.bundleIdentifier != nil else { return }
        let c = UNMutableNotificationContent()
        c.title = title; c.body = body; c.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    static func syncFinished(_ r: SyncResult) {
        if let e = r.error { post("Import stopped", e); return }
        if r.cancelled { return }
        var parts = ["\(r.copied) photo\(r.copied == 1 ? "" : "s") imported"]
        if r.failed > 0 { parts.append("\(r.failed) failed") }
        if let n = r.nas { parts.append(n.error == nil && n.failed == 0 ? "NAS backed up" : "NAS backup had problems") }
        if !r.extras.isEmpty { parts.append(r.extras.values.allSatisfy { $0.error == nil && $0.failed == 0 } ? "backups done" : "a backup had problems") }
        guard r.copied > 0 || r.failed > 0 || r.nas != nil else { return }
        post(r.failed > 0 ? "Import finished with problems" : "Import finished", parts.joined(separator: " · "))
    }

    static func backupFinished(_ r: SyncResult) {
        let all = [r.nas].compactMap { $0 } + Array(r.extras.values)
        let copied = all.reduce(0) { $0 + $1.copied }, failed = all.reduce(0) { $0 + $1.failed }
        post(failed > 0 ? "Backup finished with problems" : "Backup finished", "\(copied) file(s) copied\(failed > 0 ? ", \(failed) failed" : "")")
    }

    static func jobFinished(_ title: String) { post("R5 Sync", title) }
}
