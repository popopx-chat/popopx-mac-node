//
//  SystemNotificationDeliverer.swift
//  POPOPX Mac Node — P4-07: the real `UserNotifications` deliverer.
//
//  Lives in the host target for the same reason `PrivacyCenterNotifier` does:
//  `UNUserNotificationCenter.current()` traps in a test host with no bundle
//  identifier. The library ships `SilentNotificationDeliverer` (honestly
//  `.unavailable`), and this is the one the composition root injects.
//
//  A denied authorization is answered as `.permissionDenied` — never as a
//  delivered banner. The inbox row keeps that state, and the console shows it,
//  so "no banner appeared" has a visible reason instead of silence.
//

import Foundation
import PopopxMacNode
import UserNotifications

actor SystemNotificationDeliverer: NotificationDeliverer {
    private var authorizationRequested = false
    private var authorizationDenied = false

    func deliver(_ record: NodeNotificationRecord) async -> NotificationDeliveryOutcome {
        // Measured in P3: launched as the bare `.build/release` executable,
        // `UNUserNotificationCenter.current()` raises an Objective-C exception
        // (`bundleProxyForCurrentProcess is nil`) that `try?` cannot see. The
        // packed app always has a bundle; an unpackaged run declines this
        // channel instead of taking the process down.
        guard Bundle.main.bundleIdentifier != nil else { return .unavailable }
        let center = UNUserNotificationCenter.current()
        if !authorizationRequested {
            authorizationRequested = true
            do {
                let granted = try await center.requestAuthorization(options: [.alert, .sound])
                authorizationDenied = !granted
            } catch {
                authorizationDenied = true
            }
        }
        if authorizationDenied {
            // The owner may have enabled it in System Settings since the last
            // attempt; ask the current status before refusing.
            let settings = await center.notificationSettings()
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                authorizationDenied = false
            default:
                return .permissionDenied
            }
        }
        let content = UNMutableNotificationContent()
        content.title = record.title
        content.body = record.message
        content.sound = .default
        // Category and level only. The event payload never enters userInfo —
        // the whole point of the record model is that it has none.
        content.userInfo = [
            "category": record.category.rawValue,
            "level": record.level.rawValue,
        ]
        let request = UNNotificationRequest(
            identifier: record.id,
            content: content,
            trigger: UNTimeIntervalNotificationTrigger(timeInterval: 1, repeats: false)
        )
        do {
            try await center.add(request)
            return .delivered
        } catch {
            return .failed(String(describing: error))
        }
    }
}
