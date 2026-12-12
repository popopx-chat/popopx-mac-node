//
//  DaemonInstallGuide.swift
//  PopopxMacNode — P0 release hardening: the one pinned daemon install path.
//
//  The chat daemon (`popopx-chat`) lives upstream. Until this round the README,
//  the console and the wizard pointed at a mutable `master` branch, which means
//  the bytes a user was told to trust could change after the documentation was
//  reviewed. This type pins the source to an immutable release tag and the
//  digest this repository measured for that tag; the README block, the console
//  catalog and the wizard's one-click copy all render from these constants, and
//  a contract test fails if they drift apart.
//

import Foundation

/// The pinned install recipe for the chat daemon. Nothing here is computed
/// from the network: the tag, digest and URLs are literals reviewed with the
/// release, and `remedy(daemon:binaryPath:)` is the only branch logic.
public enum DaemonInstallGuide {
    /// Immutable upstream release tag. Never a branch: `install.sh` at a tag
    /// is the same file forever, at a branch it is whatever was pushed today.
    public static let releaseTag = "v1.2.0"

    /// Raw `install.sh` at that tag. `raw.githubusercontent.com` serves the
    /// tagged blob verbatim, so the digest below is meaningful.
    public static let installScriptURLString =
        "https://raw.githubusercontent.com/popopx-chat/popopx-chat/v1.2.0/install.sh"

    /// SHA-256 of the tagged `install.sh`, measured by this repository on
    /// `measuredOn`. The upstream release page publishes binaries only, so the
    /// checksum file users verify against is generated from this measurement.
    public static let installScriptSHA256 =
        "5a8d7c4572efed20fc545ea4ce256fd61cd5becee7cb82d0e86be9973d7d07f1"

    public static let measuredOn = "2026-12-12"

    /// Where the upstream installer puts the executable. The wizard and the
    /// console both name this path so a user can confirm the install landed.
    public static let installsTo = "~/.local/bin/popopx-chat"

    /// Human install guide: this repository's README daemon section. Mutable
    /// `main` is fine here — it is prose, not executable bytes.
    public static let guideURLString =
        "https://github.com/popopx-chat/popopx-mac-node/blob/main/README.md#the-chat-daemon-popopx-chat"

    public static var guideURL: URL? { URL(string: guideURLString) }

    /// What the wizard should offer for the daemon state it observed.
    public enum Remedy: String, Sendable, Equatable {
        /// No executable on PATH: offer the pinned install command.
        case install
        /// The executable exists but the daemon is not running: offer a
        /// restart, not a reinstall.
        case restart
    }

    public static func remedy(daemon: DaemonState?, binaryPath: String?) -> Remedy? {
        switch daemon {
        case .missingBinary:
            return .install
        case .stopped:
            return (binaryPath?.isEmpty ?? true) ? .install : .restart
        default:
            return nil
        }
    }

    /// Paste-ready POSIX sh. The subshell keeps the caller's working directory
    /// untouched and cannot overwrite the DMG's own `SHA256SUMS.txt`; `&&`
    /// makes the run step impossible before the checksum passes. The installer
    /// receives the tag explicitly so it downloads that tag's binary rather
    /// than whatever `latest` points at.
    public static var installCommand: String {
        """
        (cd "$(mktemp -d)" && \\
        curl -fLo popopx-install.sh \(installScriptURLString) && \\
        echo '\(installScriptSHA256)  popopx-install.sh' > SHA256SUMS.txt && \\
        shasum -a 256 -c SHA256SUMS.txt && \\
        bash popopx-install.sh \(releaseTag))
        """
    }

    /// Console-ready one-liner used by the `daemonInstall` copy: same pinned
    /// URL, same generated checksum file, same explicit tag.
    public static var consoleInstallSentence: String {
        "curl -fLo popopx-install.sh \(installScriptURLString); "
            + "echo '\(installScriptSHA256)  popopx-install.sh' > SHA256SUMS.txt; "
            + "shasum -a 256 -c SHA256SUMS.txt; "
            + "bash popopx-install.sh \(releaseTag)"
    }
}
