#!/usr/bin/env python3
"""
AGY CLI Host Bridge Service cho Hệ thống Quản lý Vận tải Sao Mai.

Chạy trên máy Host (nơi cài /home/yenai/.local/bin/agy và đã đăng nhập tài khoản agy).
Container Docker taxi-backend-api gọi sang dịch vụ này qua mạng nội bộ để:
  1. Gắn mỗi biển số xe với 1 hội thoại agy riêng (--conversation <id>).
  2. Đọc ảnh chụp Đồng hồ Taplo & Phiếu nhận dầu bằng Vision AI (--json-schema).
  3. Chat trực tiếp với trợ lý AI của từng xe từ App Quản trị / Điều phối.
"""

import base64
import json
import os
import re
import secrets
import shutil
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer
from socketserver import ThreadingMixIn

try:
    from http.server import ThreadingHTTPServer
except ImportError:
    class ThreadingHTTPServer(ThreadingMixIn, HTTPServer):
        daemon_threads = True
from pathlib import Path
from typing import Any, Dict, List, Optional

BASE_DIR = Path(__file__).resolve().parent
TOKEN_FILE = BASE_DIR / ".agy_bridge_token"


def _detect_agy_bin() -> str:
    env_bin = os.getenv("AGY_BIN", "").strip()
    if env_bin:
        return env_bin
    for candidate in (
        shutil.which("agy"),
        "/usr/local/bin/agy",
        "/root/.local/bin/agy",
        "/home/yenai/.local/bin/agy",
    ):
        if candidate and os.path.isfile(candidate):
            return candidate
    return "/usr/local/bin/agy"


AGY_BIN = _detect_agy_bin()
BRIDGE_HOST = os.getenv("AGY_BRIDGE_HOST", "0.0.0.0").strip()
BRIDGE_PORT = int(os.getenv("AGY_BRIDGE_PORT", "8787"))
DEFAULT_MODEL = os.getenv("AGY_DEFAULT_MODEL", "").strip()
MEDIA_DIR = Path(os.getenv("AGY_MEDIA_DIR", str(BASE_DIR / "ai_media"))).resolve()
MEDIA_DIR.mkdir(parents=True, exist_ok=True)


def _load_or_create_token() -> str:
    env_token = os.getenv("AGY_BRIDGE_TOKEN", "").strip()
    if env_token:
        return env_token
    if TOKEN_FILE.exists():
        tok = TOKEN_FILE.read_text(encoding="utf-8").strip()
        if tok:
            return tok
    tok = secrets.token_hex(24)
    TOKEN_FILE.write_text(tok + "\n", encoding="utf-8")
    try:
        os.chmod(TOKEN_FILE, 0o640)
    except OSError:
        pass
    return tok


BRIDGE_TOKEN = _load_or_create_token()

_locks_guard = threading.Lock()
_vehicle_locks: Dict[str, threading.Lock] = {}


def _norm_plate(plate: str) -> str:
    cleaned = re.sub(r"[^A-Za-z0-9]", "", (plate or "").upper())
    return cleaned or "UNKNOWN"


def _get_vehicle_lock(plate: str) -> threading.Lock:
    key = _norm_plate(plate)
    with _locks_guard:
        if key not in _vehicle_locks:
            _vehicle_locks[key] = threading.Lock()
        return _vehicle_locks[key]


def _safe_filename(name: str, idx: int) -> str:
    base = os.path.basename((name or f"photo_{idx}.jpg").strip())
    base = re.sub(r"[^A-Za-z0-9._-]", "_", base)
    if not base or base.startswith("."):
        base = f"photo_{idx}.jpg"
    return base[:80]


def _save_images(plate: str, images: List[Dict[str, Any]]) -> List[str]:
    saved_paths: List[str] = []
    if not images:
        return saved_paths
    plate_dir = MEDIA_DIR / _norm_plate(plate)
    plate_dir.mkdir(parents=True, exist_ok=True)
    ts = int(time.time() * 1000)
    for idx, img in enumerate(images[:6]):
        b64 = (img.get("base64") or "").strip()
        if not b64:
            continue
        if "," in b64 and b64.startswith("data:"):
            b64 = b64.split(",", 1)[1]
        raw = base64.b64decode(b64)
        if len(raw) > 15 * 1024 * 1024:
            raise ValueError("Ảnh vượt quá giới hạn 15MB")
        fname = f"{ts}_{idx}_{_safe_filename(img.get('filename', ''), idx)}"
        dest = plate_dir / fname
        dest.write_bytes(raw)
        saved_paths.append(str(dest))
    return saved_paths


def _parse_agy_json(stdout_text: str) -> Dict[str, Any]:
    raw = (stdout_text or "").strip()
    if not raw:
        raise ValueError("agy CLI không trả dữ liệu đầu ra")
    try:
        return json.loads(raw)
    except json.JSONDecodeError:
        # Phòng trường hợp có dòng log phía trước JSON kết quả
        for line in reversed(raw.splitlines()):
            line = line.strip()
            if line.startswith("{") and line.endswith("}"):
                try:
                    return json.loads(line)
                except json.JSONDecodeError:
                    continue
        raise ValueError(f"Không phân tích được JSON từ agy CLI: {raw[:400]}")


VALID_EFFORTS = {"low", "medium", "high", "xhigh", "max"}


def _invoke_agy(
    *,
    prompt: str,
    conversation_id: Optional[str],
    model: Optional[str],
    effort: Optional[str],
    json_schema: Optional[Dict[str, Any]],
    timeout_seconds: int,
) -> Dict[str, Any]:
    if not os.path.isfile(AGY_BIN):
        raise FileNotFoundError(f"Không tìm thấy agy CLI tại {AGY_BIN}")

    effective_model = (model or DEFAULT_MODEL or "").strip()
    effective_effort = (effort or "").strip().lower()
    if effective_effort not in VALID_EFFORTS:
        effective_effort = ""
    cmd = [
        AGY_BIN,
        "--output-format",
        "json",
        "--disable-slash-commands",
        "--dangerously-skip-permissions",
        "--add-dir",
        str(MEDIA_DIR),
        "--print-timeout",
        f"{max(15, min(timeout_seconds, 180))}s",
    ]
    if effective_model:
        cmd.extend(["--model", effective_model])
    if effective_effort:
        cmd.extend(["--effort", effective_effort])
    if conversation_id:
        cmd.extend(["--conversation", conversation_id])
    if json_schema:
        cmd.extend(["--json-schema", json.dumps(json_schema, ensure_ascii=False)])
    cmd.append(f"--print={prompt}")

    proc = subprocess.run(
        cmd,
        cwd=str(MEDIA_DIR),
        capture_output=True,
        text=True,
        timeout=max(20, min(timeout_seconds + 15, 200)),
        check=False,
    )
    if proc.returncode != 0:
        err = (proc.stderr or proc.stdout or f"exit={proc.returncode}").strip()
        raise RuntimeError(err[:600])

    data = _parse_agy_json(proc.stdout)
    structured = data.get("structured_output")
    resp_text = (data.get("response") or "").strip()
    if structured is None and json_schema and resp_text:
        try:
            structured = json.loads(resp_text)
        except Exception:
            pass
    return {
        "success": True,
        "conversation_id": data.get("conversation_id") or conversation_id,
        "status": data.get("status") or "SUCCESS",
        "response": resp_text,
        "structured_output": structured,
        "duration_seconds": data.get("duration_seconds"),
        "model": effective_model or "agy-default",
        "usage": data.get("usage"),
    }


def execute_vehicle_turn(payload: Dict[str, Any]) -> Dict[str, Any]:
    plate = str(payload.get("plate_number") or "GENERAL").strip()
    prompt = str(payload.get("prompt") or "").strip()
    if not prompt:
        raise ValueError("Thiếu nội dung prompt")
    conversation_id = (payload.get("conversation_id") or "").strip() or None
    model = (payload.get("model") or DEFAULT_MODEL or "").strip() or None
    effort = (payload.get("effort") or "").strip().lower() or None
    json_schema = payload.get("json_schema")
    if json_schema is not None and not isinstance(json_schema, dict):
        raise ValueError("json_schema phải là JSON object")
    timeout_seconds = int(payload.get("timeout_seconds") or 90)
    images = payload.get("images") or []

    lock = _get_vehicle_lock(plate)
    with lock:
        saved_paths = _save_images(plate, images)
        final_prompt = prompt
        if saved_paths:
            lines = [
                "",
                "Các tệp hình ảnh đã lưu trên máy chủ (hãy dùng công cụ đọc tệp read_file để xem trực tiếp từng ảnh trước khi trả lời):",
            ]
            for idx, p in enumerate(saved_paths, start=1):
                label = ""
                if idx - 1 < len(images):
                    label = str(images[idx - 1].get("label") or "").strip()
                lines.append(f"- Ảnh {idx}{f' ({label})' if label else ''}: {p}")
            final_prompt = prompt + "\n" + "\n".join(lines)

        try:
            return _invoke_agy(
                prompt=final_prompt,
                conversation_id=conversation_id,
                model=model,
                effort=effort,
                json_schema=json_schema,
                timeout_seconds=timeout_seconds,
            )
        except Exception as first_err:
            # Nếu conversation_id cũ không còn tồn tại trên CLI, tự mở phiên mới
            if conversation_id:
                try:
                    res = _invoke_agy(
                        prompt=final_prompt,
                        conversation_id=None,
                        model=model,
                        effort=effort,
                        json_schema=json_schema,
                        timeout_seconds=timeout_seconds,
                    )
                    res["conversation_rotated"] = True
                    return res
                except Exception:
                    raise first_err
            raise first_err


class AgyBridgeHandler(BaseHTTPRequestHandler):
    def log_message(self, format: str, *args: Any) -> None:
        ts = time.strftime("%Y-%m-%d %H:%M:%S")
        print(f"[{ts}] [agy-bridge] {format % args}", flush=True)

    def _send_json(self, code: int, obj: Dict[str, Any]) -> None:
        raw = json.dumps(obj, ensure_ascii=False).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(raw)))
        self.end_headers()
        self.wfile.write(raw)

    def _is_authorized(self) -> bool:
        got = (self.headers.get("X-Bridge-Token") or "").strip()
        return bool(got) and secrets.compare_digest(got, BRIDGE_TOKEN)

    def do_GET(self) -> None:
        if self.path.rstrip("/") == "/health":
            self._send_json(
                200,
                {
                    "ok": True,
                    "agy_bin": AGY_BIN,
                    "agy_exists": os.path.isfile(AGY_BIN),
                    "default_model": DEFAULT_MODEL or "agy-default",
                    "media_dir": str(MEDIA_DIR),
                    "active_vehicle_locks": len(_vehicle_locks),
                },
            )
            return
        self._send_json(404, {"success": False, "detail": "Not found"})

    def do_POST(self) -> None:
        if not self._is_authorized():
            self._send_json(401, {"success": False, "detail": "Unauthorized bridge token"})
            return
        if self.path.rstrip("/") != "/chat":
            self._send_json(404, {"success": False, "detail": "Not found"})
            return
        try:
            length = int(self.headers.get("Content-Length") or "0")
            body = self.rfile.read(length) if length > 0 else b"{}"
            payload = json.loads(body.decode("utf-8"))
            res = execute_vehicle_turn(payload)
            self._send_json(200, res)
        except Exception as e:
            self._send_json(500, {"success": False, "detail": str(e)})


def main() -> None:
    server = ThreadingHTTPServer((BRIDGE_HOST, BRIDGE_PORT), AgyBridgeHandler)
    print(
        f"[agy-bridge] Listening on http://{BRIDGE_HOST}:{BRIDGE_PORT} "
        f"(agy={AGY_BIN}, model={DEFAULT_MODEL or 'agy-default'}, media={MEDIA_DIR})",
        flush=True,
    )
    server.serve_forever()


if __name__ == "__main__":
    main()
