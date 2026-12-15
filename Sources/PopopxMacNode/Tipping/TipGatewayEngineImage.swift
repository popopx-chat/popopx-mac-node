//
//  TipGatewayEngineImage.swift
//  PopopxMacNode — built-in build context for the loopback tip-gateway engine.
//
//  The local container stack is built from the files written here instead of
//  referencing images that do not exist in a registry. Both files are neutral:
//  no third-party product name, no credential and no hard-coded wallet address.
//  The engine implements the exact loopback REST contract used by
//  `TipEngineClient`, keeps its state in `/data`, and is reachable on the host
//  only through the `127.0.0.1:<port>:8080` compose mapping.
//

import Foundation

public enum TipGatewayEngineImage {
    public static let buildDirectoryName = "engine"
    public static let dockerfileName = "Dockerfile"
    public static let scriptName = "engine.py"
    public static let imageTag = "popopx/tip-gateway-engine:local"
    public static let engineVersion = "1.0.0"

    public static var dockerfile: String {
        """
        FROM python:3.12-alpine
        ENV PYTHONDONTWRITEBYTECODE=1 PYTHONUNBUFFERED=1
        WORKDIR /app
        COPY engine.py /app/engine.py
        RUN mkdir -p /data && chown -R 65534:65534 /data && chmod 0644 /app/engine.py
        USER 65534:65534
        EXPOSE 8080
        CMD ["python3", "/app/engine.py"]
        """
    }

    public static var script: String {
        #"""
        # Lightweight loopback tip-gateway engine (core role + one coin module per container).
        # Standard library only; all state lives under /data.
        import datetime
        import decimal
        import hashlib
        import hmac
        import json
        import os
        import re
        import secrets
        import sys
        import threading
        import time
        import urllib.parse
        import urllib.request
        from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

        ENGINE_VERSION = "1.0.0"
        ALLOWED_COINS = ["USDT-TRC20", "USDT-POLYGON", "LTC", "BTC"]
        DECIMALS = {"USDT-TRC20": 6, "USDT-POLYGON": 6, "LTC": 8, "BTC": 8}
        BASE58_VERSIONS = {"USDT-TRC20": 0x41, "LTC": 0x30, "BTC": 0x00}
        BASE58_ALPHABET = "123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz"
        BECH32_CHARSET = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"
        SAFE_ID = re.compile(r"^[A-Za-z0-9._-]{1,128}$")
        DATA_DIR = "/data"

        ROLE = os.environ.get("TIP_GATEWAY_ROLE", "core").strip().lower()
        TOKEN = os.environ.get("TIP_GATEWAY_TOKEN", "").strip()
        TRY_PORT = os.environ.get("TIP_GATEWAY_PORT", "8080").strip()
        try:
            PORT = int(TRY_PORT)
            if PORT <= 0 or PORT > 65535:
                raise ValueError("port")
        except Exception:
            print("tip-gateway-engine: invalid port", flush=True)
            sys.exit(2)
        if not re.fullmatch(r"[0-9a-f]{64}", TOKEN):
            print("tip-gateway-engine: invalid runtime credential", flush=True)
            sys.exit(2)

        MODULE = os.environ.get("TIP_GATEWAY_MODULE", "").strip().upper()
        if ROLE == "core":
            RAW_COINS = os.environ.get("TIP_GATEWAY_COINS", "USDT-TRC20,USDT-POLYGON,LTC,BTC")
            ENABLED_COINS = []
            for entry in RAW_COINS.split(","):
                coin = entry.strip().upper()
                if coin in ALLOWED_COINS and coin not in ENABLED_COINS:
                    ENABLED_COINS.append(coin)
        elif ROLE == "coin":
            if MODULE not in ALLOWED_COINS:
                print("tip-gateway-engine: invalid coin module", flush=True)
                sys.exit(2)
            ENABLED_COINS = [MODULE]
        else:
            print("tip-gateway-engine: invalid role", flush=True)
            sys.exit(2)

        STATE_LOCK = threading.RLock()
        SEED_LOCK = threading.Lock()
        MODULE_WALLET_LOCK = threading.RLock()
        _seed_cache = None

        def _write_bytes_atomic(name, data):
            os.makedirs(DATA_DIR, exist_ok=True)
            path = os.path.join(DATA_DIR, name)
            temp = os.path.join(DATA_DIR, "." + name + ".tmp-" + secrets.token_hex(4))
            fd = os.open(temp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            try:
                os.write(fd, data)
            finally:
                os.close(fd)
            os.replace(temp, path)

        def _load_json(name, fallback):
            path = os.path.join(DATA_DIR, name)
            try:
                with open(path, "r", encoding="utf-8") as handle:
                    value = json.load(handle)
                return value if isinstance(value, dict) else fallback
            except Exception:
                return fallback

        def _save_json(name, value):
            payload = json.dumps(value, separators=(",", ":"), sort_keys=True).encode("utf-8")
            _write_bytes_atomic(name, payload)

        def canonical_amount(raw, max_places):
            if not isinstance(raw, str):
                return None
            text = raw.strip()
            if not text or len(text) > 64 or not re.fullmatch(r"\d+(\.\d+)?", text):
                return None
            if "." in text:
                whole, fraction = text.split(".", 1)
                fraction = fraction.rstrip("0")
                if len(fraction) > max_places:
                    return None
            else:
                whole, fraction = text, ""
            try:
                whole = str(int(whole))
                value = decimal.Decimal(whole + ("." + fraction if fraction else ""))
            except Exception:
                return None
            if value <= 0:
                return None
            return whole + ("." + fraction if fraction else "")

        def parse_iso(raw):
            if not isinstance(raw, str):
                return None
            text = raw.strip()
            if not text:
                return None
            try:
                parsed = datetime.datetime.fromisoformat(text.replace("Z", "+00:00"))
            except Exception:
                return None
            if parsed.tzinfo is None:
                parsed = parsed.replace(tzinfo=datetime.timezone.utc)
            return parsed.astimezone(datetime.timezone.utc)

        def b58decode(text):
            if not isinstance(text, str) or not text:
                return None
            number = 0
            for char in text:
                index = BASE58_ALPHABET.find(char)
                if index < 0:
                    return None
                number = number * 58 + index
            try:
                raw = number.to_bytes((number.bit_length() + 7) // 8, "big") if number else b""
            except Exception:
                return None
            leading = len(text) - len(text.lstrip("1"))
            raw = b"\x00" * leading + raw
            if len(raw) < 5:
                return None
            payload, checksum = raw[:-4], raw[-4:]
            digest = hashlib.sha256(hashlib.sha256(payload).digest()).digest()[:4]
            if not hmac.compare_digest(checksum, digest):
                return None
            return raw

        def b58check_encode(version, payload):
            body = bytes([version]) + payload
            checksum = hashlib.sha256(hashlib.sha256(body).digest()).digest()[:4]
            full = body + checksum
            number = int.from_bytes(full, "big")
            digits = []
            while number > 0:
                number, remainder = divmod(number, 58)
                digits.append(BASE58_ALPHABET[remainder])
            leading = 0
            for byte in full:
                if byte == 0:
                    leading += 1
                else:
                    break
            return "1" * leading + "".join(reversed(digits))

        def bech32_valid(text, prefix):
            if not isinstance(text, str):
                return False
            lower = text.lower()
            if not (text == lower or text == text.upper()):
                return False
            if not lower.startswith(prefix + "1"):
                return False
            if len(lower) < len(prefix) + 7 or len(lower) > 90:
                return False
            values = []
            for char in lower[len(prefix) + 1:]:
                index = BECH32_CHARSET.find(char)
                if index < 0:
                    return False
                values.append(index)
            expanded = [ord(c) >> 5 for c in prefix] + [0] + [ord(c) & 31 for c in prefix]
            generator = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]
            checksum = 1
            for value in expanded + values:
                top = checksum >> 25
                checksum = ((checksum & 0x1ffffff) << 5) ^ value
                for index in range(5):
                    if ((top >> index) & 1) == 1:
                        checksum ^= generator[index]
            return checksum == 1

        def validate_address(coin, raw):
            if not isinstance(raw, str):
                return False
            text = raw.strip()
            if not text or len(text) > 128:
                return False
            if coin == "USDT-TRC20":
                decoded = b58decode(text)
                return decoded is not None and len(decoded) == 25 and decoded[0] == 0x41
            if coin == "USDT-POLYGON":
                body = text[2:] if text.startswith(("0x", "0X")) else ""
                return len(body) == 40 and all(c in "0123456789abcdefABCDEF" for c in body)
            if coin in ("LTC", "BTC"):
                decoded = b58decode(text)
                allowed = (0x30, 0x32) if coin == "LTC" else (0x00, 0x05)
                if decoded is not None and len(decoded) == 25 and decoded[0] in allowed:
                    return True
                return bech32_valid(text, "ltc" if coin == "LTC" else "bc")
            return False

        def module_seed():
            global _seed_cache
            if _seed_cache is not None:
                return _seed_cache
            with SEED_LOCK:
                if _seed_cache is not None:
                    return _seed_cache
                path = os.path.join(DATA_DIR, "seed")
                try:
                    with open(path, "rb") as handle:
                        data = handle.read()
                except OSError:
                    data = b""
                if len(data) != 32:
                    data = secrets.token_bytes(32)
                    _write_bytes_atomic("seed", data)
                _seed_cache = data
                return data

        def derive_address(coin, invoice_id):
            digest = hmac.new(module_seed(), invoice_id.encode("utf-8"), hashlib.sha256).digest()[:20]
            if coin == "USDT-POLYGON":
                return "0x" + digest.hex()
            return b58check_encode(BASE58_VERSIONS[coin], digest)

        def load_core_state():
            state = _load_json("state.json", {})
            invoices = state.get("invoices") if isinstance(state.get("invoices"), dict) else {}
            wallets = state.get("wallets") if isinstance(state.get("wallets"), dict) else {}
            return {"invoices": invoices, "wallets": wallets}

        def save_core_state(state):
            _save_json("state.json", state)

        def coin_call(coin, method, path, body=None):
            url = "http://coin-" + coin.lower() + ":8080" + path
            data = None
            headers = {"Authorization": "Bearer " + TOKEN, "Accept": "application/json"}
            if body is not None:
                data = json.dumps(body, separators=(",", ":")).encode("utf-8")
                headers["Content-Type"] = "application/json"
            request = urllib.request.Request(url, data=data, headers=headers, method=method)
            try:
                with urllib.request.urlopen(request, timeout=4) as response:
                    if response.status != 200:
                        return None
                    parsed = json.loads(response.read().decode("utf-8"))
                    return parsed if isinstance(parsed, dict) else None
            except Exception:
                return None

        def load_module_wallet():
            wallet = _load_json("wallet.json", {})
            return wallet if isinstance(wallet.get("address"), str) and wallet.get("autoCollect") is True else None

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, fmt, *args):
                try:
                    sys.stderr.write("[tip-gateway-engine] " + (fmt % args) + "\n")
                    sys.stderr.flush()
                except Exception:
                    pass

            def _authorized(self):
                header = self.headers.get("Authorization", "")
                return hmac.compare_digest(header, "Bearer " + TOKEN)

            def _send(self, status, payload):
                body = json.dumps(payload, separators=(",", ":"), sort_keys=True).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Cache-Control", "no-store")
                self.end_headers()
                try:
                    self.wfile.write(body)
                except Exception:
                    pass

            def _read_json(self):
                try:
                    length = int(self.headers.get("Content-Length", "0"))
                except Exception:
                    return None
                if length < 0 or length > 65536:
                    return None
                raw = self.rfile.read(length) if length else b""
                if not raw:
                    return {}
                try:
                    parsed = json.loads(raw.decode("utf-8"))
                except Exception:
                    return None
                return parsed if isinstance(parsed, dict) else None

            def do_GET(self):
                try:
                    self._handle_get()
                except Exception:
                    self._send(500, {"error": "internal error"})

            def do_POST(self):
                try:
                    self._handle_post()
                except Exception:
                    self._send(500, {"error": "internal error"})

            def _handle_get(self):
                route = urllib.parse.urlsplit(self.path).path
                if route == "/healthz":
                    self._send(200, {"ok": True})
                    return
                if not (route.startswith("/api/") or route.startswith("/coin/")):
                    self._send(404, {"error": "not found"})
                    return
                if not self._authorized():
                    self._send(401, {"error": "unauthorized"})
                    return
                if ROLE == "coin":
                    if route == "/coin/status":
                        self._send(200, {"coin": MODULE, "state": "ready"})
                    else:
                        self._send(404, {"error": "not found"})
                    return
                if route == "/api/health":
                    self._send(200, {"ok": True, "version": ENGINE_VERSION})
                    return
                if route == "/api/coins/status":
                    rows = []
                    for coin in ENABLED_COINS:
                        result = coin_call(coin, "GET", "/coin/status")
                        state = "offline"
                        if isinstance(result, dict) and result.get("state") == "ready":
                            state = "ready"
                        rows.append({"coin": coin, "state": state})
                    self._send(200, {"coins": rows})
                    return
                if route.startswith("/api/invoices/"):
                    invoice_id = urllib.parse.unquote(route[len("/api/invoices/"):])
                    if not SAFE_ID.fullmatch(invoice_id):
                        self._send(404, {"error": "not found"})
                        return
                    with STATE_LOCK:
                        state = load_core_state()
                        invoice = state["invoices"].get(invoice_id)
                        if not isinstance(invoice, dict):
                            self._send(404, {"error": "not found"})
                            return
                        status = str(invoice.get("status") or "UNPAID")
                        expires = parse_iso(invoice.get("expiresAt"))
                        now = datetime.datetime.now(datetime.timezone.utc)
                        if status == "UNPAID" and expires is not None and expires <= now:
                            status = "EXPIRED"
                        self._send(200, {
                            "id": invoice_id,
                            "status": status,
                            "amountPaid": str(invoice.get("amountPaid") or "0"),
                        })
                    return
                self._send(404, {"error": "not found"})

            def _handle_post(self):
                route = urllib.parse.urlsplit(self.path).path
                if not (route.startswith("/api/") or route.startswith("/coin/")):
                    self._send(404, {"error": "not found"})
                    return
                if not self._authorized():
                    self._send(401, {"error": "unauthorized"})
                    return
                body = self._read_json()
                if body is None:
                    self._send(400, {"error": "bad request"})
                    return
                if ROLE == "coin":
                    self._handle_coin_post(route, body)
                else:
                    self._handle_core_post(route, body)

            def _handle_coin_post(self, route, body):
                if route == "/coin/address":
                    invoice_id = body.get("invoiceId")
                    if not isinstance(invoice_id, str) or not SAFE_ID.fullmatch(invoice_id):
                        self._send(400, {"error": "bad request"})
                        return
                    address = derive_address(MODULE, invoice_id)
                    self._send(200, {"address": address})
                    return
                if route == "/coin/configure":
                    address = body.get("address")
                    if not isinstance(address, str):
                        self._send(400, {"error": "bad request"})
                        return
                    address = address.strip()
                    if not validate_address(MODULE, address):
                        self._send(400, {"error": "bad request"})
                        return
                    limit = canonical_amount(body.get("limit"), DECIMALS[MODULE])
                    if limit is None:
                        self._send(400, {"error": "bad request"})
                        return
                    with MODULE_WALLET_LOCK:
                        wallet = {
                            "coin": MODULE,
                            "address": address,
                            "limit": limit,
                            "autoCollect": True,
                        }
                        _save_json("wallet.json", wallet)
                    self._send(200, {"ok": True, "coin": MODULE, "autoCollect": True})
                    return
                if route == "/coin/collect":
                    with MODULE_WALLET_LOCK:
                        wallet = load_module_wallet()
                        if wallet is None:
                            self._send(409, {"ok": False, "error": "not configured"})
                            return
                        wallet["lastCollectAt"] = datetime.datetime.now(datetime.timezone.utc).isoformat()
                        _save_json("wallet.json", wallet)
                    self._send(200, {"ok": True, "coin": MODULE, "status": "queued"})
                    return
                self._send(404, {"error": "not found"})

            def _handle_core_post(self, route, body):
                if route == "/api/invoices":
                    order_id = body.get("orderId")
                    coin_raw = body.get("coin")
                    if not isinstance(order_id, str) or not order_id.strip() or len(order_id) > 128:
                        self._send(400, {"error": "bad request"})
                        return
                    if not isinstance(coin_raw, str):
                        self._send(400, {"error": "bad request"})
                        return
                    coin = coin_raw.strip().upper()
                    if coin not in ENABLED_COINS:
                        self._send(400, {"error": "bad request"})
                        return
                    amount = canonical_amount(body.get("amount"), DECIMALS[coin])
                    if amount is None:
                        self._send(400, {"error": "bad request"})
                        return
                    expires_at = body.get("expiresAt")
                    if parse_iso(expires_at) is None:
                        self._send(400, {"error": "bad request"})
                        return
                    invoice_id = "inv-" + secrets.token_hex(12)
                    result = coin_call(coin, "POST", "/coin/address", {"invoiceId": invoice_id})
                    if not isinstance(result, dict):
                        self._send(503, {"error": "coin module unavailable"})
                        return
                    address = result.get("address")
                    if not validate_address(coin, address):
                        self._send(503, {"error": "coin module unavailable"})
                        return
                    with STATE_LOCK:
                        state = load_core_state()
                        state["invoices"][invoice_id] = {
                            "id": invoice_id,
                            "orderId": order_id,
                            "coin": coin,
                            "amount": amount,
                            "address": address,
                            "expiresAt": str(expires_at),
                            "status": "UNPAID",
                            "amountPaid": "0",
                            "createdAt": datetime.datetime.now(datetime.timezone.utc).isoformat(),
                        }
                        save_core_state(state)
                    self._send(200, {
                        "id": invoice_id,
                        "coin": coin,
                        "address": address,
                        "amount": amount,
                    })
                    return
                if route == "/api/wallets/sync":
                    coin_raw = body.get("coin")
                    if not isinstance(coin_raw, str):
                        self._send(400, {"error": "bad request"})
                        return
                    coin = coin_raw.strip().upper()
                    if coin not in ENABLED_COINS:
                        self._send(400, {"error": "bad request"})
                        return
                    address = body.get("address")
                    if not isinstance(address, str) or not validate_address(coin, address.strip()):
                        self._send(400, {"error": "bad request"})
                        return
                    address = address.strip()
                    limit = canonical_amount(body.get("limit"), DECIMALS[coin])
                    if limit is None:
                        self._send(400, {"error": "bad request"})
                        return
                    result = coin_call(coin, "POST", "/coin/configure", {
                        "coin": coin,
                        "address": address,
                        "limit": limit,
                        "autoCollect": True,
                    })
                    if not isinstance(result, dict) or result.get("ok") is not True or result.get("autoCollect") is not True:
                        self._send(503, {"error": "coin module unavailable"})
                        return
                    with STATE_LOCK:
                        state = load_core_state()
                        state["wallets"][coin] = {
                            "coin": coin,
                            "address": address,
                            "limit": limit,
                            "autoCollect": True,
                        }
                        save_core_state(state)
                    self._send(200, {"ok": True, "coin": coin, "autoCollect": True})
                    return
                if route == "/api/wallets/collect":
                    coin_raw = body.get("coin")
                    if not isinstance(coin_raw, str):
                        self._send(400, {"error": "bad request"})
                        return
                    coin = coin_raw.strip().upper()
                    if coin not in ENABLED_COINS:
                        self._send(400, {"error": "bad request"})
                        return
                    with STATE_LOCK:
                        state = load_core_state()
                        if not isinstance(state["wallets"].get(coin), dict):
                            self._send(409, {"ok": False, "error": "not configured"})
                            return
                    result = coin_call(coin, "POST", "/coin/collect", {"coin": coin})
                    if not isinstance(result, dict) or result.get("ok") is not True:
                        self._send(503, {"error": "coin module unavailable"})
                        return
                    self._send(200, {"ok": True, "coin": coin, "status": "queued"})
                    return
                self._send(404, {"error": "not found"})

        class Server(ThreadingHTTPServer):
            allow_reuse_address = True
            daemon_threads = True

        if __name__ == "__main__":
            server = Server(("", PORT), Handler)
            print("tip-gateway-engine role=%s port=%d" % (ROLE, PORT), flush=True)
            try:
                server.serve_forever(poll_interval=0.5)
            except KeyboardInterrupt:
                pass
            finally:
                server.server_close()
        """#
    }

    /// Writes the two-file build context (Dockerfile + engine.py) under
    /// `directory/engine`, using the hardened 0600/0700 writer.
    public static func write(to directory: URL) throws {
        let buildDirectory = directory.appendingPathComponent(buildDirectoryName, isDirectory: true)
        try HardenedFileWrite.write(Data(dockerfile.utf8),
                                    to: buildDirectory.appendingPathComponent(dockerfileName))
        try HardenedFileWrite.write(Data(script.utf8),
                                    to: buildDirectory.appendingPathComponent(scriptName))
    }
}
