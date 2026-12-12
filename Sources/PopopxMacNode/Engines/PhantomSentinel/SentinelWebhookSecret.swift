//
//  SentinelWebhookSecret.swift
//  PopopxMacNode — where the sentinel's webhook signing secret lives.
//
//  The settings document used to carry `sentinel.webhookSecret` in plaintext.
//  This moves it into the same Keychain-backed discipline every other
//  credential uses, with a rollback that needs no backup: the document value
//  is only blanked *after* the store write has been read back, so every
//  failure mode leaves the original bytes exactly where they were.
//

import Foundation

public enum SentinelWebhookSecret {
    public static let service = "im.popopx.macnode.sentinel"
    public static let reference = "sentinel/webhook"

    public enum MigrationOutcome: Sendable, Equatable {
        case nothingToDo
        case migrated
        case kept(reason: String)
    }

    public static func makeStore(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier
    ) -> HubSecretStoring {
        guard bundleIdentifier != nil else { return VolatileSecretStore() }
        return HubKeychainStore(service: service)
    }

    /// Moves a plaintext document secret into `store`.
    ///
    /// Order is write → read-back → blank, so a failed write or a store that
    /// cannot survive the process leaves the document untouched (rollback is
    /// "nothing moved"). A non-persistent store is also treated as a reason to
    /// keep the document value: a bare `swift run` cannot carry the secret
    /// across a restart, and silently dropping it would leave the sentinel
    /// signing with `unsigned`.
    public static func migrate(
        document: inout NodeSettings,
        store: HubSecretStoring
    ) -> MigrationOutcome {
        let plaintext = document.sentinel.webhookSecret
        guard !plaintext.isEmpty else { return .nothingToDo }
        guard store.store(plaintext, for: reference),
              store.secret(for: reference) == plaintext else {
            return .kept(reason: "钥匙串写入失败，保留 settings.json 中的值 / keychain write failed, settings value kept")
        }
        guard store.isPersistent else {
            store.delete(reference: reference)
            return .kept(reason: "本次运行无持久钥匙串，保留 settings.json 中的值 / no persistent keychain in this run, settings value kept")
        }
        document.sentinel.webhookSecret = ""
        return .migrated
    }

    /// The effective signing secret: a value still present in the document
    /// (rollback, un-migrated install, or a bare run) wins; otherwise the
    /// store fills in what migration moved there.
    public static func resolve(document: NodeSettings, store: HubSecretStoring) -> String {
        let inline = document.sentinel.webhookSecret
        if !inline.isEmpty { return inline }
        return store.secret(for: reference) ?? ""
    }
}
