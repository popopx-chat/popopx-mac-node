//
//  ConsoleCredentialFile.swift
//  PopopxMacNode — the headless operator's side channel for the console bearer.
//
//  A `--headless` node has no menu bar, so the clipboard handoff the GUI offers
//  does not exist. The token still must never reach stdout, stderr or a log, so
//  it goes to a dedicated 0600 file the operator (same user) can read:
//
//      export PPX_CONSOLE_TOKEN="$(cat ~/Library/Application\ Support/PopopxMacNode/console-token)"
//
//  The file is rewritten every launch with the new random token and removed on
//  a clean exit; a crash leaves behind only a credential whose process is gone.
//

import Foundation

public enum ConsoleCredentialFile {
    /// Writes `token` to `url` with 0600 permissions. Atomic, so a reader never
    /// sees a half-written secret. Returns `false` on any filesystem failure; the
    /// caller must not fall back to printing the token.
    @discardableResult
    public static func write(_ token: String, to url: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try Data((token + "\n").utf8).write(to: url, options: [.atomic])
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: url.path
            )
            return true
        } catch {
            return false
        }
    }

    /// Best-effort removal for clean exits. Absent or already-gone is success.
    public static func remove(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }
}
