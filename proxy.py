#!/usr/bin/env python3
"""
9claude proxy — translates Anthropic /v1/messages to OpenAI /v1/chat/completions,
and auto-discovers the model list from a 9router OpenAI-compatible upstream.

Listens on 127.0.0.1 (default port 0 = OS-assigned). Reads env vars below.

Env vars:
  M9CLAUDE_UPSTREAM            default: http://localhost:20128
                               (note: NO trailing /v1 — proxy concatenates "/v1/<path>")
  M9CLAUDE_HOST                default: 127.0.0.1
  M9CLAUDE_PORT                default: 0 (OS-assigned)
  M9CLAUDE_PORT_FILE           if set, the chosen port is written to this file
  M9CLAUDE_LOG_LEVEL           default: 1 (0=errors, 1=info, 2=debug)
  M9CLAUDE_DISCOVERY_INTERVAL  default: 300 (seconds; 0 disables background polling)
  NINEROUTER_API_KEY           optional. If empty, no Authorization header is sent.
  NINEROUTER_DEFAULT_MODEL     optional. If set, pins the model used when the
                               request body omits "model". Otherwise the first
                               model from /v1/models is used.

Supported endpoints:
  POST /v1/messages       translated Anthropic -> OpenAI chat completions
  GET  /v1/models         served from in-memory cache (auto-refreshed in background);
                          add ?refresh=1 to force an immediate re-fetch from upstream
  GET  /healthz           liveness probe + model registry stats
  other /v1/*             passthrough to upstream
"""
import json
import os
import sys
import time
import signal
import threading
import urllib.request
import urllib.error
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

UPSTREAM = os.environ.get("M9CLAUDE_UPSTREAM", "http://localhost:20128").rstrip("/")
HOST = os.environ.get("M9CLAUDE_HOST", "127.0.0.1")
PORT = int(os.environ.get("M9CLAUDE_PORT", "0"))
API_KEY = os.environ.get("NINEROUTER_API_KEY", "").strip()
PINNED_MODEL = os.environ.get("NINEROUTER_DEFAULT_MODEL", "").strip()
PORT_FILE = os.environ.get("M9CLAUDE_PORT_FILE", "")
LOG_LEVEL = int(os.environ.get("M9CLAUDE_LOG_LEVEL", "1"))
DISCOVERY_INTERVAL = int(os.environ.get("M9CLAUDE_DISCOVERY_INTERVAL", "300"))

_models_lock = threading.Lock()
_models: list[dict] = []  # raw entries: {"id", "owned_by", "object"}
_model_ids: set[str] = set()
_last_refresh: float = 0.0
_last_refresh_error: str = ""
_discovery_stop = threading.Event()
_discovery_thread: threading.Thread | None = None


def log(level, msg):
    if LOG_LEVEL >= level:
        sys.stderr.write(f"[proxy] {msg}\n")
        sys.stderr.flush()


# ---------- Anthropic request -> OpenAI request ----------

def anthropic_to_openai(body):
    messages = []
    system = body.get("system")
    if system:
        if isinstance(system, str):
            messages.append({"role": "system", "content": system})
        elif isinstance(system, list):
            text = "".join(b.get("text", "") for b in system if b.get("type") == "text")
            if text:
                messages.append({"role": "system", "content": text})
    for m in body.get("messages", []):
        role = m.get("role")
        content = m.get("content")
        if isinstance(content, str):
            messages.append({"role": role, "content": content})
        elif isinstance(content, list):
            text = "".join(b.get("text", "") for b in content if b.get("type") == "text")
            messages.append({"role": role, "content": text})
    out = {
        "model": body.get("model") or get_default_model(),
        "messages": messages,
        "stream": bool(body.get("stream", False)),
    }
    for k_in, k_out in (
        ("max_tokens", "max_tokens"),
        ("temperature", "temperature"),
        ("top_p", "top_p"),
        ("stop_sequences", "stop"),
        ("tools", "tools"),
        ("tool_choice", "tool_choice"),
    ):
        if k_in in body:
            out[k_out] = body[k_in]
    return out


# ---------- OpenAI response -> Anthropic response ----------

def openai_to_anthropic(resp, model):
    choices = resp.get("choices") or [{}]
    msg = choices[0].get("message", {}) if choices else {}
    text = msg.get("content", "") or ""
    finish = (choices[0].get("finish_reason") if choices else None) or "stop"
    stop_reason = {
        "stop": "end_turn",
        "length": "max_tokens",
        "tool_calls": "tool_use",
        "function_call": "tool_use",
    }.get(finish, "end_turn")
    usage = resp.get("usage") or {}
    return {
        "id": resp.get("id", "msg_proxy"),
        "type": "message",
        "role": "assistant",
        "content": [{"type": "text", "text": text}],
        "model": model,
        "stop_reason": stop_reason,
        "stop_sequence": None,
        "usage": {
            "input_tokens": usage.get("prompt_tokens", 0),
            "output_tokens": usage.get("completion_tokens", 0),
        },
    }


# ---------- OpenAI SSE stream -> Anthropic SSE stream ----------

def sse_openai_to_anthropic(openai_sse_iter, model):
    msg_id = "msg_" + str(int(time.time() * 1000))
    yield "event: message_start\ndata: " + json.dumps({
        "type": "message_start",
        "message": {
            "id": msg_id, "type": "message", "role": "assistant",
            "content": [], "model": model,
            "stop_reason": None, "stop_sequence": None,
            "usage": {"input_tokens": 0, "output_tokens": 0},
        },
    }) + "\n\n"
    yield "event: content_block_start\ndata: " + json.dumps({
        "type": "content_block_start", "index": 0,
        "content_block": {"type": "text", "text": ""},
    }) + "\n\n"
    final_finish = "end_turn"
    for raw in openai_sse_iter:
        if not raw:
            continue
        if raw.startswith(":"):
            continue
        if not raw.startswith("data:"):
            continue
        payload = raw[5:].strip()
        if not payload or payload == "[DONE]":
            continue
        try:
            evt = json.loads(payload)
        except json.JSONDecodeError:
            continue
        for ch in (evt.get("choices") or []):
            delta = ch.get("delta") or {}
            piece = delta.get("content")
            if piece:
                yield "event: content_block_delta\ndata: " + json.dumps({
                    "type": "content_block_delta", "index": 0,
                    "delta": {"type": "text_delta", "text": piece},
                }) + "\n\n"
            fr = ch.get("finish_reason")
            if fr:
                final_finish = {
                    "stop": "end_turn",
                    "length": "max_tokens",
                    "tool_calls": "tool_use",
                }.get(fr, "end_turn")
    yield "event: content_block_stop\ndata: " + json.dumps({
        "type": "content_block_stop", "index": 0,
    }) + "\n\n"
    yield "event: message_delta\ndata: " + json.dumps({
        "type": "message_delta",
        "delta": {"stop_reason": final_finish, "stop_sequence": None},
    }) + "\n\n"
    yield "event: message_stop\ndata: " + json.dumps({"type": "message_stop"}) + "\n\n"


# ---------- Model registry (auto-discovery) ----------

def fetch_models():
    """Synchronously GET <UPSTREAM>/v1/models. Returns (list_of_entries, error_str)."""
    url = UPSTREAM + "/v1/models"
    headers = {"Accept": "application/json"}
    if API_KEY:
        headers["Authorization"] = f"Bearer {API_KEY}"
    req = urllib.request.Request(url, headers=headers, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=5) as resp:
            payload = json.loads(resp.read())
        data = payload.get("data") or []
        out = []
        for m in data:
            mid = m.get("id")
            if not mid:
                continue
            out.append({
                "id": mid,
                "owned_by": m.get("owned_by", mid.split("/", 1)[0] if "/" in mid else "unknown"),
                "object": m.get("object", "model"),
            })
        return out, ""
    except Exception as e:
        return [], f"{type(e).__name__}: {e}"


def refresh_models(force=False):
    """Fetch /v1/models and update the in-memory cache if the set of IDs changed.

    Returns (added_ids, removed_ids). On error, leaves the cache untouched and
    records the error message for /healthz to surface.
    """
    global _last_refresh, _last_refresh_error
    new_entries, err = fetch_models()
    if err:
        _last_refresh_error = err
        log(0, f"model discovery failed: {err}")
        return set(), set()
    new_ids = {m["id"] for m in new_entries}
    with _models_lock:
        added = new_ids - _model_ids
        removed = _model_ids - new_ids
        if force or added or removed:
            _models[:] = new_entries
            _model_ids.clear()
            _model_ids.update(new_ids)
            if added or removed:
                log(1, f"models updated: +{sorted(added)} -{sorted(removed)} (total={len(_model_ids)})")
        _last_refresh = time.time()
        _last_refresh_error = ""
    return added, removed


def get_default_model():
    """Pick the model name to use when the request body omits it.

    Precedence: NINEROUTER_DEFAULT_MODEL pin > first entry in the discovered
    cache > "default".
    """
    if PINNED_MODEL:
        return PINNED_MODEL
    with _models_lock:
        if _models:
            return _models[0]["id"]
    return "default"


def _discovery_loop():
    log(1, f"discovery loop started, interval={DISCOVERY_INTERVAL}s upstream={UPSTREAM}")
    # Initial fetch already happened in main(); just loop here.
    while not _discovery_stop.is_set():
        if _discovery_stop.wait(DISCOVERY_INTERVAL):
            break
        try:
            refresh_models()
        except Exception as e:
            log(0, f"discovery loop error: {e}")
    log(1, "discovery loop stopped")


def start_discovery_thread():
    global _discovery_thread
    if DISCOVERY_INTERVAL <= 0:
        log(1, "discovery loop disabled (M9CLAUDE_DISCOVERY_INTERVAL=0)")
        return
    if _discovery_thread and _discovery_thread.is_alive():
        return
    _discovery_thread = threading.Thread(target=_discovery_loop, name="model-discovery", daemon=True)
    _discovery_thread.start()


def stop_discovery_thread():
    _discovery_stop.set()


# ---------- HTTP handler ----------

def auth_headers(extra=None):
    """Build upstream headers. Adds Authorization only if a key is configured."""
    h = {}
    if extra:
        h.update(extra)
    if API_KEY and "Authorization" not in h:
        h["Authorization"] = f"Bearer {API_KEY}"
    return h


class Handler(BaseHTTPRequestHandler):
    def log_message(self, fmt, *args):
        pass  # suppress default access log

    def _send_json(self, code, obj):
        body = json.dumps(obj).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def _send_anthropic_error(self, code, message, err_type="api_error"):
        self._send_json(code, {"type": "error", "error": {"type": err_type, "message": message}})

    def do_GET(self):
        if self.path == "/healthz" or self.path.startswith("/healthz?"):
            with _models_lock:
                models_snapshot = list(_models)
            payload = {
                "status": "ok",
                "upstream": UPSTREAM,
                "models_count": len(models_snapshot),
                "default_model": get_default_model(),
                "last_refresh": _last_refresh,
                "last_refresh_error": _last_refresh_error,
                "discovery_interval": DISCOVERY_INTERVAL,
                "pinned_model": PINNED_MODEL or None,
            }
            self._send_json(200, payload)
            return
        if self.path == "/v1/models" or self.path.startswith("/v1/models?"):
            # ?refresh=1 forces an immediate re-fetch from upstream.
            if "refresh=1" in self.path:
                refresh_models(force=True)
            with _models_lock:
                data = list(_models)
            self._send_json(200, {"object": "list", "data": data})
            return
        self._passthrough("GET", b"")

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length) if length else b""
        try:
            body = json.loads(raw) if raw else {}
        except json.JSONDecodeError as e:
            return self._send_anthropic_error(400, f"Invalid JSON: {e}")
        if self.path == "/v1/messages":
            return self._handle_messages(body)
        return self._passthrough("POST", raw)

    def _handle_messages(self, body):
        model = body.get("model") or get_default_model()
        stream = bool(body.get("stream", False))
        log(1, f"POST /v1/messages stream={stream} model={model}")
        openai_body = anthropic_to_openai(body)
        if stream:
            return self._stream_proxy("/v1/chat/completions", openai_body, model)
        return self._sync_proxy("/v1/chat/completions", openai_body, model)

    def _sync_proxy(self, path, body, model):
        req = urllib.request.Request(
            UPSTREAM + path,
            data=json.dumps(body).encode(),
            headers=auth_headers({"Content-Type": "application/json"}),
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=300) as resp:
                data = resp.read()
                upstream = json.loads(data)
                anth = openai_to_anthropic(upstream, model)
                self._send_json(200, anth)
        except urllib.error.HTTPError as e:
            err_body = e.read()
            try:
                err = json.loads(err_body)
            except Exception:
                err = {}
            msg = (err.get("error", {}) or {}).get("message") if isinstance(err.get("error"), dict) else err.get("message")
            if not msg:
                msg = err_body.decode("utf-8", "replace") or f"Upstream {e.code}"
            self._send_anthropic_error(e.code, msg)
        except Exception as e:
            log(0, f"upstream error: {e}")
            self._send_anthropic_error(502, f"Upstream error: {e}")

    def _stream_proxy(self, path, body, model):
        req = urllib.request.Request(
            UPSTREAM + path,
            data=json.dumps(body).encode(),
            headers=auth_headers({
                "Content-Type": "application/json",
                "Accept": "text/event-stream",
            }),
            method="POST",
        )
        try:
            resp = urllib.request.urlopen(req, timeout=300)
        except urllib.error.HTTPError as e:
            err_body = e.read()
            try:
                err = json.loads(err_body)
            except Exception:
                err = {}
            msg = (err.get("error", {}) or {}).get("message") if isinstance(err.get("error"), dict) else err.get("message")
            if not msg:
                msg = err_body.decode("utf-8", "replace") or f"Upstream {e.code}"
            self._send_anthropic_error(e.code, msg)
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("Connection", "close")
        self.end_headers()
        try:
            def line_iter():
                for raw in resp:
                    line = raw.decode("utf-8", "replace").rstrip("\r\n")
                    if line:
                        yield line
            for chunk in sse_openai_to_anthropic(line_iter(), model):
                self.wfile.write(chunk.encode("utf-8"))
                self.wfile.flush()
        except BrokenPipeError:
            pass
        except Exception as e:
            log(0, f"stream error: {e}")
        finally:
            try:
                resp.close()
            except Exception:
                pass

    def _passthrough(self, method, raw):
        url = UPSTREAM + self.path
        headers = auth_headers()
        if method == "POST":
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(
            url,
            data=raw if method == "POST" else None,
            headers=headers,
            method=method,
        )
        try:
            with urllib.request.urlopen(req, timeout=60) as resp:
                data = resp.read()
                self.send_response(resp.status)
                ct = resp.headers.get("Content-Type", "application/octet-stream")
                self.send_header("Content-Type", ct)
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)
        except urllib.error.HTTPError as e:
            err_body = e.read()
            self.send_response(e.code)
            ct = e.headers.get("Content-Type", "application/json")
            self.send_header("Content-Type", ct)
            self.send_header("Content-Length", str(len(err_body)))
            self.end_headers()
            self.wfile.write(err_body)
        except Exception as e:
            self._send_anthropic_error(502, f"Passthrough error: {e}")


# ---------- main ----------

def main():
    # Initial model fetch — populates the cache before any request lands.
    try:
        added, removed = refresh_models(force=True)
        with _models_lock:
            log(1, f"initial model fetch: {len(_model_ids)} model(s) from {UPSTREAM}")
    except Exception as e:
        log(0, f"initial model fetch raised: {e}")

    server = ThreadingHTTPServer((HOST, PORT), Handler)
    actual_port = server.server_address[1]
    log(0, f"listening on {HOST}:{actual_port}, upstream={UPSTREAM}")
    if PORT_FILE:
        try:
            with open(PORT_FILE, "w") as f:
                f.write(str(actual_port))
        except OSError as e:
            log(0, f"could not write port file {PORT_FILE}: {e}")

    start_discovery_thread()

    stopped = threading.Event()

    def shutdown(*_):
        if stopped.is_set():
            return
        stopped.set()
        stop_discovery_thread()
        log(0, "shutting down")
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, shutdown)
    signal.signal(signal.SIGINT, shutdown)
    try:
        server.serve_forever()
    finally:
        server.server_close()
        if PORT_FILE:
            try:
                os.unlink(PORT_FILE)
            except OSError:
                pass


if __name__ == "__main__":
    main()
