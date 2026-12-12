import Foundation
import XCTest
@testable import PopopxMacNode

/// The literals below are typed by hand on purpose: `DaemonInstallGuide` is the
/// single source the README, the console and the wizard render from, so if this
/// test were derived from the same constants it would prove nothing. Changing
/// the pin is a reviewed act — update the literals here, the README block and
/// the release record together.
final class DaemonInstallGuideTests: XCTestCase {
    func testThePinnedRecipeIsAnImmutableTagWithAMeasuredDigest() {
        XCTAssertEqual(DaemonInstallGuide.releaseTag, "v1.2.0")
        XCTAssertEqual(
            DaemonInstallGuide.installScriptURLString,
            "https://raw.githubusercontent.com/popopx-chat/popopx-chat/v1.2.0/install.sh"
        )
        XCTAssertEqual(
            DaemonInstallGuide.installScriptSHA256,
            "5a8d7c4572efed20fc545ea4ce256fd61cd5becee7cb82d0e86be9973d7d07f1"
        )
        XCTAssertEqual(DaemonInstallGuide.measuredOn, "2026-12-12")
        XCTAssertEqual(DaemonInstallGuide.installsTo, "~/.local/bin/popopx-chat")

        let url = DaemonInstallGuide.installScriptURLString
        XCTAssertTrue(url.hasPrefix("https://raw.githubusercontent.com/"), url)
        XCTAssertTrue(url.hasSuffix("/popopx-chat/\(DaemonInstallGuide.releaseTag)/install.sh"), url)
        XCTAssertFalse(url.contains("/master/"), "a branch can move after review; a tag cannot")
        let digest = DaemonInstallGuide.installScriptSHA256
        XCTAssertEqual(digest.count, 64)
        XCTAssertTrue(digest.allSatisfy { "0123456789abcdef".contains($0) }, digest)
    }

    func testTheGuideURLIsAnAbsoluteHTTPSPage() {
        guard let url = DaemonInstallGuide.guideURL else {
            return XCTFail("the guide URL does not parse: \(DaemonInstallGuide.guideURLString)")
        }
        XCTAssertEqual(url.scheme, "https")
        XCTAssertEqual(url.host, "github.com")
        XCTAssertTrue(url.absoluteString.contains("popopx-mac-node"), url.absoluteString)
        XCTAssertEqual(url.fragment, "the-chat-daemon-popopx-chat",
                       "the fragment must be the GitHub anchor of README.md → `### The chat daemon (`popopx-chat`)`")
        XCTAssertEqual(url.lastPathComponent, "README.md")
    }

    func testRemedyMatrix() {
        XCTAssertEqual(DaemonInstallGuide.remedy(daemon: .missingBinary, binaryPath: nil), .install)
        XCTAssertEqual(
            DaemonInstallGuide.remedy(daemon: .missingBinary, binaryPath: "/usr/local/bin/popopx-chat"),
            .install,
            "a path recorded for a binary that vanished is still a missing binary"
        )
        XCTAssertEqual(DaemonInstallGuide.remedy(daemon: .stopped, binaryPath: nil), .install)
        XCTAssertEqual(DaemonInstallGuide.remedy(daemon: .stopped, binaryPath: ""), .install)
        XCTAssertEqual(
            DaemonInstallGuide.remedy(daemon: .stopped, binaryPath: "/Users/x/.local/bin/popopx-chat"),
            .restart,
            "an installed binary that is merely stopped must not be reinstalled"
        )
        for live: DaemonState in [.running, .starting, .degraded] {
            XCTAssertNil(DaemonInstallGuide.remedy(daemon: live, binaryPath: "/Users/x/.local/bin/popopx-chat"),
                         "\(live) needs no install remedy")
        }
        XCTAssertNil(DaemonInstallGuide.remedy(daemon: nil, binaryPath: nil),
                     "an unknown daemon state must not paint an install prompt")
    }

    func testInstallCommandIsChecksumFirstAndTagged() {
        let command = DaemonInstallGuide.installCommand
        XCTAssertTrue(command.contains(DaemonInstallGuide.installScriptURLString), command)
        XCTAssertTrue(command.contains(DaemonInstallGuide.installScriptSHA256), command)
        XCTAssertTrue(command.contains("\(DaemonInstallGuide.installScriptSHA256)  popopx-install.sh"),
                      "the generated SHA256SUMS.txt line needs shasum's two-space digest separator")
        XCTAssertTrue(command.contains("shasum -a 256 -c SHA256SUMS.txt"), command)
        XCTAssertTrue(command.contains("bash popopx-install.sh \(DaemonInstallGuide.releaseTag)"), command)
        XCTAssertTrue(command.contains("mktemp -d"), "the checksum file must not be written into the caller's directory")
        XCTAssertFalse(command.contains("/master/"), command)
        XCTAssertFalse(command.contains("| bash") || command.contains("| sh") || command.contains("|sh"),
                       "nothing may be piped into a shell")

        guard let verify = command.range(of: "shasum -a 256 -c SHA256SUMS.txt"),
              let run = command.range(of: "bash popopx-install.sh") else {
            return XCTFail("the command lost a step: \(command)")
        }
        XCTAssertLessThan(verify.lowerBound, run.lowerBound, "the command runs the script before it checks it")
        XCTAssertEqual(command.components(separatedBy: "curl -fLo").count - 1, 1,
                       "exactly one download command")
        XCTAssertTrue(command.hasSuffix(")"), "the subshell must be closed")
    }

    func testConsoleSentenceCarriesTheSameFacts() {
        let sentence = DaemonInstallGuide.consoleInstallSentence
        for needle in [
            DaemonInstallGuide.installScriptURLString,
            DaemonInstallGuide.installScriptSHA256,
            "shasum -a 256 -c SHA256SUMS.txt",
            "bash popopx-install.sh \(DaemonInstallGuide.releaseTag)",
            "SHA256SUMS.txt",
        ] {
            XCTAssertTrue(sentence.contains(needle), "the console sentence lost `\(needle)`")
        }
        XCTAssertFalse(sentence.contains("\""), "the TSV catalogs reject raw quotes; use single quotes")
        XCTAssertFalse(sentence.contains("\n"), "the console copy is one inline line")
    }
}
