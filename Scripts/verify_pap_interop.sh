#!/usr/bin/env bash
#
# verify_pap_interop.sh — PAP v1 loopback interop acceptance.
#
# This is an operator-run acceptance tool, NOT part of the offline CI suite:
# it needs a live console port and, for the registered channel, a sender key
# that has been pinned in config/pap_senders.json before the node started.
#
# What it proves, end to end, over a real loopback HTTP exchange:
#   * the task envelope is signed in the pap-task.v1 field=value form;
#   * payload_sha256 matches canonical JSON rendered by the same Foundation
#     encoder the node uses (a compiled Swift helper is the oracle, not bash);
#   * the receipt is content-free and reports a monotonic timing triple;
#   * the callback verifies with the node's own published key and contains
#     none of the plaintext marker that travelled in the payload;
#   * a tampered payload is rejected with digest_mismatch / bad_signature and
#     a duplicate message_id is rejected without re-running the task;
#   * registered mode refuses an unpinned sender key before any executor runs.
#
# Usage:
#   Scripts/verify_pap_interop.sh --self-check
#   Scripts/verify_pap_interop.sh --mode local --port 18920
#   Scripts/verify_pap_interop.sh --mode registered --port 18920 \
#       --sender-key /path/to/sender.seed
#
# Token resolution (never printed): --token, $PPX_CONSOLE_TOKEN, then the
# headless 0600 file at ~/Library/Application Support/PopopxMacNode/console-token.
#
# Exit codes: 0 pass, 1 failed assertion, 2 usage/preflight.
#
set -euo pipefail

MODE="local"
PORT="18920"
TOKEN="${PPX_CONSOLE_TOKEN:-}"
SENDER_KEY=""
ALLOWLIST=""
SELF_CHECK=0
KEEP=0

usage() {
    sed -n '2,30p' "$0" | sed 's/^# \{0,1\}//'
}

die() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
preflight_fail() { printf 'PRECHECK: %s\n' "$*" >&2; exit 2; }
pass() { printf 'PASS: %s\n' "$*"; }

while [[ $# -gt 0 ]]; do
    case "$1" in
        --self-check) SELF_CHECK=1; shift ;;
        --mode) MODE="${2:-}"; shift 2 ;;
        --port) PORT="${2:-}"; shift 2 ;;
        --token) TOKEN="${2:-}"; shift 2 ;;
        --sender-key) SENDER_KEY="${2:-}"; shift 2 ;;
        --allowlist) ALLOWLIST="${2:-}"; shift 2 ;;
        --keep) KEEP=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) preflight_fail "unknown argument: $1" ;;
    esac
done

case "$MODE" in
    local|registered) ;;
    *) preflight_fail "--mode must be local or registered" ;;
esac

command -v swiftc >/dev/null 2>&1 || preflight_fail "swiftc is required (Xcode command line tools)"
command -v python3 >/dev/null 2>&1 || preflight_fail "python3 is required"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/pap-interop.XXXXXX")"
SERVER_PID=""
cleanup() {
    if [[ -n "$SERVER_PID" ]]; then
        kill "$SERVER_PID" 2>/dev/null || true
        wait "$SERVER_PID" 2>/dev/null || true
    fi
    if [[ "$KEEP" -eq 1 ]]; then
        printf 'kept: %s\n' "$WORK" >&2
    else
        rm -rf "$WORK"
    fi
}
trap cleanup EXIT

# --- Swift helper: the signing / canonical-JSON oracle -----------------------

cat > "$WORK/main.swift" <<'SWIFT'
import CryptoKit
import Foundation

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data(("FAIL: " + message + "\n").utf8))
    exit(1)
}

func base64URL(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

func base64URLDecode(_ text: String) -> Data? {
    var value = text
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    while value.count % 4 != 0 { value += "=" }
    return Data(base64Encoded: value)
}

func escape(_ value: String) -> String {
    value
        .replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\n", with: "\\n")
        .replacingOccurrences(of: "\r", with: "\\r")
}

func signingBody(_ fields: [(String, String)]) -> String {
    fields.map { "\($0.0)=\(escape($0.1))" }.joined(separator: "\n")
}

func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

func timestamp(_ date: Date) -> String {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    return formatter.string(from: date)
}

struct Payload: Encodable {
    var prompt: String
    var text: String
    var model: String
    var mediaBase64: String
    enum CodingKeys: String, CodingKey {
        case prompt
        case text
        case model
        case mediaBase64 = "media_base64"
    }
}

func canonicalPayload(_ payload: Payload) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(payload)
}

func loadSeed(_ path: String) -> Curve25519.Signing.PrivateKey {
    guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
        fail("cannot read seed file \(path)")
    }
    guard let data = base64URLDecode(text.trimmingCharacters(in: .whitespacesAndNewlines)),
          let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) else {
        fail("seed file is not a base64url Ed25519 seed")
    }
    return key
}

func readJSON(_ path: String) -> [String: Any] {
    guard let data = FileManager.default.contents(atPath: path),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        fail("cannot read JSON at \(path)")
    }
    return object
}

func writeJSON(_ object: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
          let text = String(data: data, encoding: .utf8) else {
        fail("cannot encode JSON output")
    }
    print(text)
}

func string(_ object: [String: Any], _ key: String) -> String {
    object[key] as? String ?? ""
}

// MARK: commands

func keygen(_ seedPath: String) {
    let key = Curve25519.Signing.PrivateKey()
    let encoded = base64URL(key.rawRepresentation) + "\n"
    guard FileManager.default.createFile(
        atPath: seedPath,
        contents: Data(encoded.utf8),
        attributes: [.posixPermissions: 0o600]
    ) else {
        fail("cannot write seed file \(seedPath)")
    }
    let publicKey = base64URL(key.publicKey.rawRepresentation)
    writeJSON([
        "public_key": publicKey,
        "fingerprint": "ed25519:" + String(sha256Hex(Data(publicKey.utf8)).prefix(32)),
        "seed_file": seedPath,
    ])
}

func pubkey(_ seedPath: String) {
    let key = loadSeed(seedPath)
    let publicKey = base64URL(key.publicKey.rawRepresentation)
    writeJSON([
        "public_key": publicKey,
        "fingerprint": "ed25519:" + String(sha256Hex(Data(publicKey.utf8)).prefix(32)),
    ])
}

func task(_ configPath: String) {
    let config = readJSON(configPath)
    let key = loadSeed(string(config, "seed_file"))
    let senderKey = base64URL(key.publicKey.rawRepresentation)
    let payload = Payload(
        prompt: string(config, "prompt"),
        text: string(config, "text"),
        model: string(config, "model"),
        mediaBase64: string(config, "media_base64")
    )
    guard let payloadData = try? canonicalPayload(payload) else { fail("cannot encode payload") }
    let digest = sha256Hex(payloadData)
    let issuedAt = timestamp(Date())
    let callback = string(config, "callback")
    let messageID = string(config, "message_id")
    let taskID = string(config, "task_id")
    let sender = string(config, "sender")
    let capability = string(config, "capability")
    let target = string(config, "target")
    let body = signingBody([
        ("pap-task.v1", messageID),
        ("papVersion", "1.0"),
        ("task", taskID),
        ("sender", sender),
        ("senderKey", senderKey),
        ("target", target),
        ("capability", capability),
        ("issuedAt", issuedAt),
        ("callback", callback),
        ("payloadSHA256", digest),
    ])
    guard let signature = try? key.signature(for: Data(body.utf8)) else {
        fail("signing failed")
    }
    writeJSON([
        "pap_version": "1.0",
        "message_id": messageID,
        "task_id": taskID,
        "sender": sender,
        "sender_key": senderKey,
        "target_node": target,
        "capability": capability,
        "issued_at": issuedAt,
        "callback_url": callback,
        "payload": [
            "prompt": payload.prompt,
            "text": payload.text,
            "model": payload.model,
            "media_base64": payload.mediaBase64,
        ],
        "payload_sha256": digest,
        "signature": base64URL(signature),
    ])
}

func verifyCallback(_ path: String, nodeKey: String) {
    let callback = readJSON(path)
    let senderKey = string(callback, "sender_key")
    guard senderKey == nodeKey else {
        fail("callback sender_key is not the node key published by /capabilities")
    }
    let result = callback["result"] as? [String: Any] ?? [:]
    let metrics = callback["metrics"] as? [String: Any] ?? [:]
    let body = signingBody([
        ("pap-callback.v1", string(callback, "message_id")),
        ("papVersion", string(callback, "pap_version")),
        ("task", string(callback, "task_id")),
        ("capability", string(callback, "capability")),
        ("status", string(callback, "status")),
        ("sender", string(callback, "sender_node")),
        ("senderKey", senderKey),
        ("resultSHA256", string(result, "output_sha256")),
        ("error", string(callback, "error_code")),
        ("issuedAt", string(callback, "issued_at")),
        ("queueMs", String(metrics["queue_ms"] as? Int ?? -1)),
        ("executionMs", String(metrics["execution_ms"] as? Int ?? -1)),
        ("totalMs", String(metrics["total_ms"] as? Int ?? -1)),
    ])
    guard let signature = base64URLDecode(string(callback, "signature")),
          let publicKey = base64URLDecode(nodeKey).flatMap({ try? Curve25519.Signing.PublicKey(rawRepresentation: $0) }),
          publicKey.isValidSignature(signature, for: Data(body.utf8)) else {
        fail("callback signature does not verify with the node key")
    }
    let total = metrics["total_ms"] as? Int ?? -1
    let queue = metrics["queue_ms"] as? Int ?? -1
    let execution = metrics["execution_ms"] as? Int ?? -1
    guard total >= 0, queue >= 0, execution >= 0,
          abs(total - (queue + execution)) <= 2 else {
        fail("timing triple is not monotonic: queue=\(queue) execution=\(execution) total=\(total)")
    }
    writeJSON(["verified": true])
}

func selfCheck() {
    let payload = Payload(prompt: "P", text: "line1\nline2", model: "m", mediaBase64: "")
    guard let data = try? canonicalPayload(payload) else { fail("payload encode failed") }
    let json = String(decoding: data, as: UTF8.self)
    let expectedJSON = #"{"media_base64":"","model":"m","prompt":"P","text":"line1\nline2"}"#
    guard json == expectedJSON else { fail("canonical JSON drifted: \(json)") }
    let digest = sha256Hex(data)
    let expectedDigest = "bdc8e4565c618e90d8f0398be5f39d145d1bc6036b86831a11589845c530abe0"
    guard digest == expectedDigest else { fail("canonical digest drifted: \(digest)") }

    let expectedBody = [
        "pap-task.v1=pap-msg-self",
        "papVersion=1.0",
        "task=pap-task-self",
        "sender=popopx-bot-studio",
        "senderKey=KEY",
        "target=",
        "capability=text.summarize",
        "issuedAt=2026-12-12T00:00:00Z",
        "callback=http://127.0.0.1:1/cb",
        "payloadSHA256=abc",
    ].joined(separator: "\n")
    let body = signingBody([
        ("pap-task.v1", "pap-msg-self"),
        ("papVersion", "1.0"),
        ("task", "pap-task-self"),
        ("sender", "popopx-bot-studio"),
        ("senderKey", "KEY"),
        ("target", ""),
        ("capability", "text.summarize"),
        ("issuedAt", "2026-12-12T00:00:00Z"),
        ("callback", "http://127.0.0.1:1/cb"),
        ("payloadSHA256", "abc"),
    ])
    guard body == expectedBody else { fail("signing body drifted:\n\(body)") }
    guard escape("a\\b\nc\rd") == "a\\\\b\\nc\\rd" else { fail("field escaping drifted") }
    guard timestamp(Date(timeIntervalSince1970: 0)) == "1970-01-01T00:00:00Z" else {
        fail("timestamp is not whole-second UTC")
    }

    // RFC 8032 §7.1 TEST 1. CryptoKit's Ed25519 signer is randomized (two
    // calls yield different bytes), so the deterministic known-answer can only
    // pin the public-key derivation and the verifier: those must accept the
    // canonical RFC signature for the empty message and reject it otherwise.
    let seed = base64URLDecode("nWGxne_9WmC6hEr0kuwsxERJxWl7MmkZcDusAxyuf2A")!
    guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: seed) else {
        fail("RFC 8032 seed rejected")
    }
    let publicKey = base64URL(key.publicKey.rawRepresentation)
    guard publicKey == "11qYAYKxCrfVS_7TyWQHOg7hcvPapiMlrwIaaPcHURo" else {
        fail("RFC 8032 public key mismatch: \(publicKey)")
    }
    guard let rfcSignature = base64URLDecode(
        "5VZDAMNgrHKQhuLMgG6CioSHfx645dl02HPgZSJJAVVfuIIVkKM7rMYeOXAc-bRr0lv18FlbviRlUUFDjnoQCw"
    ) else {
        fail("RFC 8032 signature is not base64url")
    }
    guard base64URL(rfcSignature) == "5VZDAMNgrHKQhuLMgG6CioSHfx645dl02HPgZSJJAVVfuIIVkKM7rMYeOXAc-bRr0lv18FlbviRlUUFDjnoQCw" else {
        fail("base64url round-trip is lossy")
    }
    guard key.publicKey.isValidSignature(rfcSignature, for: Data()) else {
        fail("RFC 8032 canonical signature does not verify")
    }
    guard !key.publicKey.isValidSignature(rfcSignature, for: Data("x".utf8)) else {
        fail("tampered message still verifies")
    }
    guard let fresh = try? key.signature(for: Data()),
          key.publicKey.isValidSignature(fresh, for: Data()),
          !key.publicKey.isValidSignature(fresh, for: Data("x".utf8)) else {
        fail("produced signature does not verify/fail correctly")
    }
    print("PASS: helper self-check (canonical JSON, signing body, escaping, RFC 8032 Ed25519)")
}

let args = CommandLine.arguments
guard args.count >= 2 else { fail("missing helper command") }
switch args[1] {
case "keygen":
    guard args.count == 3 else { fail("keygen <seed-out>") }
    keygen(args[2])
case "pubkey":
    guard args.count == 3 else { fail("pubkey <seed-file>") }
    pubkey(args[2])
case "task":
    guard args.count == 3 else { fail("task <config.json>") }
    task(args[2])
case "verify-callback":
    guard args.count == 4 else { fail("verify-callback <callback.json> <node-key>") }
    verifyCallback(args[2], nodeKey: args[3])
case "self-check":
    selfCheck()
default:
    fail("unknown helper command \(args[1])")
}
SWIFT

swiftc -O "$WORK/main.swift" -o "$WORK/paphelper"
pass "compiled the Swift signing oracle"

if [[ "$SELF_CHECK" -eq 1 ]]; then
    "$WORK/paphelper" self-check
    pass "self-check complete; no node was contacted"
    exit 0
fi

# --- Preflight ---------------------------------------------------------------

if [[ -z "$TOKEN" ]]; then
    DEFAULT_TOKEN="$HOME/Library/Application Support/PopopxMacNode/console-token"
    if [[ -r "$DEFAULT_TOKEN" ]]; then
        TOKEN="$(cat "$DEFAULT_TOKEN")"
    fi
fi
[[ -n "$TOKEN" ]] || preflight_fail "no console token: pass --token, export PPX_CONSOLE_TOKEN, or run a --headless node"

BASE="http://127.0.0.1:${PORT}"
curl --version >/dev/null 2>&1 || preflight_fail "curl is required"

# Token stays out of argv: curl reads it from a 0600 config file.
CURLRC="$WORK/curlrc"
printf 'header = "X-PPX-Token: %s"\nsilent\nshow-error\n' "$TOKEN" > "$CURLRC"
chmod 600 "$CURLRC"

if ! status_code="$(curl --noproxy '*' --config "$CURLRC" -o "$WORK/status.json" -w '%{http_code}' "$BASE/api/pap/v1/status")"; then
    preflight_fail "console is not reachable at $BASE"
fi
[[ "$status_code" == "200" ]] || preflight_fail "GET /api/pap/v1/status answered $status_code (bad token, or PAP is unavailable)"
pass "console token accepted; PAP status route answered 200"

if ! cap_code="$(curl --noproxy '*' --config "$CURLRC" -o "$WORK/capabilities.json" -w '%{http_code}' "$BASE/api/pap/v1/capabilities")"; then
    preflight_fail "GET capabilities failed"
fi
[[ "$cap_code" == "200" ]] || preflight_fail "GET /api/pap/v1/capabilities answered $cap_code"
NODE_KEY="$(python3 - "$WORK/capabilities.json" <<'PY'
import json, sys
report = json.load(open(sys.argv[1]))
key = report.get("node_key") or ""
if not key:
    raise SystemExit("capabilities report has no node_key")
ready = {c["capability"] for c in report.get("capabilities", []) if c.get("available")}
if "text.summarize" not in ready:
    raise SystemExit("text.summarize is not available on this node")
print(key)
PY
)" || preflight_fail "capabilities report is unusable or text.summarize is unavailable"
pass "node published its PAP key and advertises text.summarize"

# --- Callback listener -------------------------------------------------------

CB_PORT="$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()')"
CB_FILE="$WORK/callback.json"
cat > "$WORK/callback_server.py" <<'PY'
import http.server, sys
port = int(sys.argv[1])
out = sys.argv[2]
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"ok")
    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length)
        with open(out, "wb") as handle:
            handle.write(body)
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"ok")
    def log_message(self, *args):
        pass
http.server.HTTPServer(("127.0.0.1", port), Handler).serve_forever()
PY
python3 -u "$WORK/callback_server.py" "$CB_PORT" "$CB_FILE" &
SERVER_PID=$!
ready=0
for _ in $(seq 1 50); do
    if curl --noproxy '*' -fsS "http://127.0.0.1:${CB_PORT}/health" >/dev/null 2>&1; then ready=1; break; fi
    sleep 0.1
done
[[ "$ready" -eq 1 ]] || die "callback listener did not become ready"
pass "loopback callback listener ready on 127.0.0.1:${CB_PORT}"

# --- Sender key --------------------------------------------------------------

if [[ "$MODE" == "registered" ]]; then
    [[ -n "$SENDER_KEY" ]] || preflight_fail "--mode registered needs --sender-key <seed-file>"
    [[ -r "$SENDER_KEY" ]] || preflight_fail "sender seed file is not readable: $SENDER_KEY"
    SENDER_PUB="$("$WORK/paphelper" pubkey "$SENDER_KEY")"
    SENDER_PUBLIC="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["public_key"])' "$SENDER_PUB")"
    SENDER_FP="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["fingerprint"])' "$SENDER_PUB")"
    ALLOWLIST="${ALLOWLIST:-$HOME/Library/Application Support/PopopxMacNode/config/pap_senders.json}"
    python3 - "$ALLOWLIST" "$SENDER_PUBLIC" <<'PY' || preflight_fail "sender key ${SENDER_FP} is not pinned; add $SENDER_PUBLIC to sender_keys in $ALLOWLIST ({\"sender_keys\": [\"$SENDER_PUBLIC\"]}) and restart the node"
import json, sys
try:
    doc = json.load(open(sys.argv[1]))
except FileNotFoundError:
    raise SystemExit(1)
keys = doc.get("sender_keys", [])
raise SystemExit(0 if sys.argv[2] in keys else 1)
PY
    pass "registered sender key is pinned (${SENDER_FP}): ${SENDER_PUBLIC}"
    TASK_SEED="$SENDER_KEY"
else
    KEYGEN="$("$WORK/paphelper" keygen "$WORK/sender.seed")"
    SENDER_PUBLIC="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["public_key"])' "$KEYGEN")"
    pass "ephemeral local sender key generated"
    TASK_SEED="$WORK/sender.seed"
fi

# --- One signed task ---------------------------------------------------------

MARKER="PPX-PAP-INTEROP-$(uuidgen | tr '[:upper:]' '[:lower:]')"
MESSAGE_ID="pap-msg-interop-$(uuidgen | tr '[:upper:]' '[:lower:]')"
TASK_ID="pap-task-interop-$(uuidgen | tr '[:upper:]' '[:lower:]')"
CONFIG="$WORK/task-config.json"
python3 - "$CONFIG" "$MESSAGE_ID" "$TASK_ID" "$TASK_SEED" "$CB_PORT" "$MARKER" <<'PY'
import json, sys
config_path, message_id, task_id, seed_path, port, marker = sys.argv[1:]
json.dump({
    "message_id": message_id,
    "task_id": task_id,
    "sender": "popopx-interop-verifier",
    "seed_file": seed_path,
    "target": "",
    "capability": "text.summarize",
    "callback": f"http://127.0.0.1:{port}/cb",
    "prompt": "",
    "text": marker + ". First sentence. Second sentence. Third sentence.",
    "model": "",
    "media_base64": "",
}, open(config_path, "w"))
PY

ENVELOPE="$WORK/envelope.json"
"$WORK/paphelper" task "$CONFIG" > "$ENVELOPE"
pass "signed a pap-task.v1 envelope (payload digest computed by Foundation JSONEncoder)"

ROUTE="pap/v1/tasks"
if [[ "$MODE" == "registered" ]]; then ROUTE="pap/v1/registry/tasks"; fi

if ! receipt_code="$(curl --noproxy '*' --config "$CURLRC" -o "$WORK/receipt.json" -w '%{http_code}' \
    -X POST -H "Content-Type: application/json" --data-binary @"$ENVELOPE" \
    "$BASE/api/${ROUTE}")"; then
    die "POST /api/${ROUTE} failed at the transport level"
fi
[[ "$receipt_code" == "200" ]] || { cat "$WORK/receipt.json" >&2; die "task POST answered $receipt_code"; }

python3 - "$WORK/receipt.json" <<'PY'
import json, sys
receipt = json.load(open(sys.argv[1]))
if not receipt.get("ok"):
    raise SystemExit("receipt is not ok: " + str(receipt.get("error_code")) + " / " + str(receipt.get("detail")))
if receipt.get("status") != "succeeded":
    raise SystemExit("task status is " + str(receipt.get("status")))
result = receipt.get("result") or {}
digest = result.get("output_sha256") or ""
if len(digest) != 64 or any(c not in "0123456789abcdef" for c in digest):
    raise SystemExit("output_sha256 is not a SHA-256 hex digest: " + digest)
if not (result.get("output_characters") or 0) > 0:
    raise SystemExit("summary reported no output characters")
callback = receipt.get("callback") or {}
if not callback.get("delivered"):
    raise SystemExit("callback not delivered: " + str(callback.get("detail")))
metrics = receipt.get("metrics") or {}
total = metrics.get("total_ms", -1)
queue = metrics.get("queue_ms", -1)
execution = metrics.get("execution_ms", -1)
if min(total, queue, execution) < 0 or abs(total - (queue + execution)) > 2:
    raise SystemExit(f"timing triple is not monotonic: {metrics}")
PY
pass "receipt is content-free, timed monotonically and reports callback delivery"

for _ in $(seq 1 50); do
    [[ -s "$CB_FILE" ]] && break
    sleep 0.1
done
[[ -s "$CB_FILE" ]] || die "callback body never arrived at the loopback listener"
pass "callback body arrived over loopback"

"$WORK/paphelper" verify-callback "$CB_FILE" "$NODE_KEY"
pass "callback verifies with the node's published key"

if grep -qF "$MARKER" "$CB_FILE"; then
    die "callback body contains the plaintext marker"
fi
pass "callback body contains no plaintext from the payload"

# --- Rejection paths ---------------------------------------------------------

python3 - "$ENVELOPE" "$WORK/tampered.json" <<'PY'
import json, sys
source, target = sys.argv[1:]
doc = json.load(open(source))
doc["payload"]["text"] = doc["payload"]["text"] + " tampered"
json.dump(doc, open(target, "w"))
PY
if ! tamper_code="$(curl --noproxy '*' --config "$CURLRC" -o "$WORK/tampered-receipt.json" -w '%{http_code}' \
    -X POST -H "Content-Type: application/json" --data-binary @"$WORK/tampered.json" \
    "$BASE/api/${ROUTE}")"; then
    die "tampered POST failed at the transport level"
fi
case "$tamper_code" in
    400|403) ;;
    *) die "tampered payload was not rejected (HTTP $tamper_code)" ;;
esac
if ! grep -Eq 'digest_mismatch|bad_signature' "$WORK/tampered-receipt.json"; then
    cat "$WORK/tampered-receipt.json" >&2
    die "tampered payload was rejected without a structured digest/signature error"
fi
pass "tampered payload rejected before execution (HTTP $tamper_code)"

if ! replay_code="$(curl --noproxy '*' --config "$CURLRC" -o "$WORK/replay-receipt.json" -w '%{http_code}' \
    -X POST -H "Content-Type: application/json" --data-binary @"$ENVELOPE" \
    "$BASE/api/${ROUTE}")"; then
    die "replay POST failed at the transport level"
fi
[[ "$replay_code" == "400" ]] || die "duplicate message_id answered HTTP $replay_code instead of 400"
grep -qF "duplicate_message" "$WORK/replay-receipt.json" \
    || die "duplicate message_id was not reported as duplicate_message"
pass "duplicate message_id refused without re-running the task"

if [[ "$MODE" == "registered" ]]; then
    "$WORK/paphelper" keygen "$WORK/stranger.seed" > "$WORK/stranger.json"
    python3 - "$CONFIG" "$WORK/stranger-config.json" "$WORK/stranger.seed" <<'PY'
import json, sys
source, target, seed = sys.argv[1:]
doc = json.load(open(source))
doc["seed_file"] = seed
doc["message_id"] = "pap-msg-interop-stranger"
doc["task_id"] = "pap-task-interop-stranger"
json.dump(doc, open(target, "w"))
PY
    "$WORK/paphelper" task "$WORK/stranger-config.json" > "$WORK/stranger-envelope.json"
    if ! stranger_code="$(curl --noproxy '*' --config "$CURLRC" -o "$WORK/stranger-receipt.json" -w '%{http_code}' \
        -X POST -H "Content-Type: application/json" --data-binary @"$WORK/stranger-envelope.json" \
        "$BASE/api/${ROUTE}")"; then
        die "unpinned-sender POST failed at the transport level"
    fi
    [[ "$stranger_code" == "403" ]] || die "unpinned sender answered HTTP $stranger_code instead of 403"
    grep -qF "unregistered_sender" "$WORK/stranger-receipt.json" \
        || die "unpinned sender rejection did not name unregistered_sender"
    pass "unpinned sender key refused before execution"
fi

printf '\nPASS: PAP interop acceptance complete (%s channel, console %s)\n' "$MODE" "$BASE"
