"""
Module AI theo từng phương tiện (1 Xe = 1 Hội thoại AGY CLI) & OCR tự động
ảnh Đề xuất đổ dầu / Nghiệm thu đổ dầu.
"""

import base64
import json
import os
import re
import threading
import time
from pathlib import Path
from typing import Any, Callable, Dict, List, Optional

import requests
from fastapi import Depends, HTTPException
from pydantic import BaseModel

BASE_DIR = Path(__file__).resolve().parent
TOKEN_FILE = BASE_DIR / ".agy_bridge_token"
DEFAULT_AI_MODEL = os.getenv("AGY_DEFAULT_MODEL", "").strip()
MAX_TURNS_BEFORE_ROTATE = int(os.getenv("AGY_MAX_TURNS_BEFORE_ROTATE", "40"))

_bridge_cache_lock = threading.Lock()
_cached_bridge_url: Optional[str] = None
_cached_bridge_at: float = 0.0

VEHICLE_AI_DDL = [
    """
    CREATE TABLE IF NOT EXISTS vehicle_ai_conversations (
        id SERIAL PRIMARY KEY,
        plate_number VARCHAR(50) NOT NULL UNIQUE,
        agy_conversation_id VARCHAR(120),
        model_name VARCHAR(80) DEFAULT 'agy-default',
        turn_count INT DEFAULT 0,
        max_turns_before_rotate INT DEFAULT 40,
        last_summary TEXT,
        created_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP,
        updated_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS vehicle_ai_messages (
        id SERIAL PRIMARY KEY,
        plate_number VARCHAR(50) NOT NULL,
        agy_conversation_id VARCHAR(120),
        role VARCHAR(20) NOT NULL,
        message_type VARCHAR(30) DEFAULT 'chat',
        fuel_request_id INT REFERENCES fuel_requests(id) ON DELETE SET NULL,
        sender_name VARCHAR(150),
        content TEXT NOT NULL,
        image_urls JSONB DEFAULT '[]'::jsonb,
        extracted_json JSONB,
        created_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
    )
    """,
    "CREATE INDEX IF NOT EXISTS ix_vehicle_ai_messages_plate_time ON vehicle_ai_messages(plate_number, created_at DESC)",
    "ALTER TABLE fuel_requests ADD COLUMN IF NOT EXISTS ai_ocr_status VARCHAR(30)",
    "ALTER TABLE fuel_requests ADD COLUMN IF NOT EXISTS ai_before_odo_km DOUBLE PRECISION",
    "ALTER TABLE fuel_requests ADD COLUMN IF NOT EXISTS ai_after_odo_km DOUBLE PRECISION",
    "ALTER TABLE fuel_requests ADD COLUMN IF NOT EXISTS ai_liters_filled DOUBLE PRECISION",
    "ALTER TABLE fuel_requests ADD COLUMN IF NOT EXISTS ai_confidence DOUBLE PRECISION",
    "ALTER TABLE fuel_requests ADD COLUMN IF NOT EXISTS ai_summary TEXT",
    "ALTER TABLE fuel_requests ADD COLUMN IF NOT EXISTS ai_anomaly_flag BOOLEAN DEFAULT FALSE",
    "ALTER TABLE fuel_requests ADD COLUMN IF NOT EXISTS ai_anomaly_note TEXT",
    "ALTER TABLE fuel_requests ADD COLUMN IF NOT EXISTS ai_raw_json JSONB",
    "ALTER TABLE fuel_requests ADD COLUMN IF NOT EXISTS ai_conversation_id VARCHAR(120)",
    "ALTER TABLE fuel_requests ADD COLUMN IF NOT EXISTS ai_processed_at TIMESTAMP WITH TIME ZONE",
]

FUEL_BEFORE_SCHEMA: Dict[str, Any] = {
    "type": "object",
    "properties": {
        "before_odo_km": {"type": ["number", "null"]},
        "confidence": {"type": "number"},
        "anomaly": {"type": "boolean"},
        "anomaly_note": {"type": "string"},
        "summary": {"type": "string"},
    },
    "required": ["before_odo_km", "confidence", "anomaly", "anomaly_note", "summary"],
}

FUEL_AFTER_SCHEMA: Dict[str, Any] = {
    "type": "object",
    "properties": {
        "after_odo_km": {"type": ["number", "null"]},
        "liters_filled": {"type": ["number", "null"]},
        "total_amount_vnd": {"type": ["number", "null"]},
        "station_name": {"type": ["string", "null"]},
        "confidence": {"type": "number"},
        "anomaly": {"type": "boolean"},
        "anomaly_note": {"type": "string"},
        "summary": {"type": "string"},
    },
    "required": [
        "after_odo_km",
        "liters_filled",
        "confidence",
        "anomaly",
        "anomaly_note",
        "summary",
    ],
}

FUEL_ALL_SCHEMA: Dict[str, Any] = {
    "type": "object",
    "properties": {
        "before_odo_km": {"type": ["number", "null"]},
        "after_odo_km": {"type": ["number", "null"]},
        "liters_filled": {"type": ["number", "null"]},
        "total_amount_vnd": {"type": ["number", "null"]},
        "station_name": {"type": ["string", "null"]},
        "confidence": {"type": "number"},
        "anomaly": {"type": "boolean"},
        "anomaly_note": {"type": "string"},
        "summary": {"type": "string"},
    },
    "required": [
        "before_odo_km",
        "after_odo_km",
        "liters_filled",
        "confidence",
        "anomaly",
        "anomaly_note",
        "summary",
    ],
}

TAPLO_OCR_SCHEMA: Dict[str, Any] = {
    "type": "object",
    "properties": {
        "odo_km": {"type": ["number", "null"]},
        "raw_text": {"type": "string"},
        "confidence": {"type": "number"},
        "readable": {"type": "boolean"},
        "anomaly": {"type": "boolean"},
        "anomaly_note": {"type": "string"},
        "summary": {"type": "string"},
    },
    "required": [
        "odo_km",
        "raw_text",
        "confidence",
        "readable",
        "anomaly",
        "anomaly_note",
        "summary",
    ],
}


def _normalize_plate(plate: str) -> str:
    return re.sub(r"[^A-Za-z0-9]", "", (plate or "").upper())


def _get_bridge_token() -> str:
    env_tok = os.getenv("AGY_BRIDGE_TOKEN", "").strip()
    if env_tok:
        return env_tok
    if TOKEN_FILE.exists():
        return TOKEN_FILE.read_text(encoding="utf-8").strip()
    return ""


def _candidate_bridge_urls() -> List[str]:
    explicit = os.getenv("AGY_BRIDGE_URL", "").strip().rstrip("/")
    if explicit:
        return [explicit]
    urls: List[str] = []
    in_docker = os.path.exists("/.dockerenv")
    if not in_docker:
        urls.append("http://127.0.0.1:8787")
    else:
        # Đọc default gateway của container từ /proc/net/route (thường 172.22.0.1)
        try:
            with open("/proc/net/route", "r", encoding="utf-8") as f:
                for line in f.readlines()[1:]:
                    parts = line.strip().split()
                    if len(parts) >= 3 and parts[1] == "00000000":
                        gw_hex = parts[2]
                        ip_parts = [str(int(gw_hex[i : i + 2], 16)) for i in (6, 4, 2, 0)]
                        gw_ip = ".".join(ip_parts)
                        urls.append(f"http://{gw_ip}:8787")
                        break
        except Exception:
            pass
    for fallback in (
        "http://127.0.0.1:8787",
        "http://172.22.0.1:8787",
        "http://172.17.0.1:8787",
        "http://host.docker.internal:8787",
    ):
        if fallback not in urls:
            urls.append(fallback)
    return urls


def resolve_bridge_status(force_refresh: bool = False) -> Dict[str, Any]:
    global _cached_bridge_url, _cached_bridge_at
    now = time.time()
    with _bridge_cache_lock:
        if not force_refresh and _cached_bridge_url and (now - _cached_bridge_at) < 45:
            url = _cached_bridge_url
            try:
                r = requests.get(f"{url}/health", timeout=2)
                if r.status_code == 200:
                    data = r.json()
                    data["bridge_url"] = url
                    return data
            except Exception:
                _cached_bridge_url = None

    for url in _candidate_bridge_urls():
        try:
            r = requests.get(f"{url}/health", timeout=2)
            if r.status_code == 200:
                data = r.json()
                with _bridge_cache_lock:
                    _cached_bridge_url = url
                    _cached_bridge_at = time.time()
                data["bridge_url"] = url
                return data
        except Exception:
            continue
    return {
        "ok": False,
        "bridge_url": None,
        "detail": "Chưa kết nối được dịch vụ agy_bridge trên máy chủ Host (cổng 8787).",
    }


def _call_bridge(
    *,
    plate_number: str,
    prompt: str,
    conversation_id: Optional[str] = None,
    model: Optional[str] = None,
    json_schema: Optional[Dict[str, Any]] = None,
    images: Optional[List[Dict[str, Any]]] = None,
    timeout_seconds: int = 90,
) -> Dict[str, Any]:
    status_info = resolve_bridge_status()
    bridge_url = status_info.get("bridge_url")
    if not status_info.get("ok") or not bridge_url:
        raise RuntimeError(
            status_info.get("detail")
            or "Dịch vụ agy_bridge chưa chạy trên máy Host (cổng 8787)."
        )
    token = _get_bridge_token()
    if not token:
        raise RuntimeError("Thiếu token xác thực agy_bridge (.agy_bridge_token)")
    resp = requests.post(
        f"{bridge_url}/chat",
        headers={"X-Bridge-Token": token, "Content-Type": "application/json"},
        json={
            "plate_number": plate_number,
            "conversation_id": conversation_id,
            "prompt": prompt,
            "model": (model or DEFAULT_AI_MODEL or "").strip() or None,
            "json_schema": json_schema,
            "images": images or [],
            "timeout_seconds": timeout_seconds,
        },
        timeout=timeout_seconds + 20,
    )
    if resp.status_code != 200:
        try:
            detail = resp.json().get("detail") or resp.text
        except Exception:
            detail = resp.text
        raise RuntimeError(f"agy_bridge lỗi ({resp.status_code}): {detail}")
    return resp.json()


def _normalize_upload_ref(photo_url: Optional[str]) -> str:
    raw = (photo_url or "").strip()
    if not raw:
        return ""
    if "/uploads/" in raw:
        rel = raw.split("/uploads/", 1)[1].split("?", 1)[0].lstrip("/")
        if rel and ".." not in rel:
            return f"/uploads/{rel}"
    elif raw.startswith("uploads/"):
        rel = raw[len("uploads/") :].split("?", 1)[0].lstrip("/")
        if rel and ".." not in rel:
            return f"/uploads/{rel}"
    return raw


def _read_upload_image_b64(
    photo_url: Optional[str], upload_dir: str, label: str, fallback_name: str
) -> Optional[Dict[str, str]]:
    raw = (photo_url or "").strip()
    if not raw:
        return None
    rel = raw
    if "/uploads/" in rel:
        rel = rel.split("/uploads/", 1)[1]
    elif rel.startswith("uploads/"):
        rel = rel[len("uploads/") :]
    rel = rel.lstrip("/")
    if ".." in rel:
        return None
    local_path = os.path.join(upload_dir, rel)
    if os.path.isfile(local_path):
        with open(local_path, "rb") as f:
            raw_bytes = f.read()
        try:
            from io import BytesIO
            from PIL import Image, ImageOps

            with Image.open(BytesIO(raw_bytes)) as img:
                exif = img.getexif()
                orientation = exif.get(274) if exif else None
                if orientation and orientation != 1:
                    fixed = ImageOps.exif_transpose(img)
                    buf = BytesIO()
                    fmt = (img.format or "JPEG").upper()
                    if fmt not in ("JPEG", "PNG", "WEBP"):
                        fmt = "JPEG"
                    if fmt == "JPEG" and fixed.mode not in ("RGB", "L"):
                        fixed = fixed.convert("RGB")
                    fixed.save(buf, format=fmt, quality=92)
                    raw_bytes = buf.getvalue()
        except Exception:
            pass
        b64 = base64.b64encode(raw_bytes).decode("ascii")
        return {
            "filename": os.path.basename(local_path) or fallback_name,
            "label": label,
            "base64": b64,
        }
    # Fallback tải qua HTTP nếu URL đầy đủ
    if raw.startswith("http://") or raw.startswith("https://"):
        try:
            r = requests.get(raw, timeout=10)
            if r.status_code == 200 and r.content:
                return {
                    "filename": os.path.basename(raw.split("?", 1)[0]) or fallback_name,
                    "label": label,
                    "base64": base64.b64encode(r.content).decode("ascii"),
                }
        except Exception:
            pass
    return None


def _to_float_or_none(val: Any) -> Optional[float]:
    if val is None or isinstance(val, bool):
        return None
    try:
        f = float(val)
        return f if f >= 0 else None
    except Exception:
        return None


def ensure_vehicle_ai_tables(get_db: Callable) -> None:
    try:
        conn = get_db()
        cur = conn.cursor()
        for ddl in VEHICLE_AI_DDL:
            cur.execute(ddl)
        conn.commit()
        cur.close()
        conn.close()
    except Exception as e:
        print(f"[vehicle_ai] Không tạo được bảng/cột AI theo xe: {e}")


def _get_or_create_vehicle_conv(cur, plate_number: str) -> Dict[str, Any]:
    cur.execute(
        "SELECT * FROM vehicle_ai_conversations WHERE plate_number = %s LIMIT 1",
        (plate_number,),
    )
    row = cur.fetchone()
    if row:
        return dict(row)
    cur.execute(
        """INSERT INTO vehicle_ai_conversations (plate_number, model_name, max_turns_before_rotate)
           VALUES (%s, %s, %s)
           ON CONFLICT (plate_number) DO UPDATE SET updated_at = CURRENT_TIMESTAMP
           RETURNING *""",
        (plate_number, DEFAULT_AI_MODEL or "agy-default", MAX_TURNS_BEFORE_ROTATE),
    )
    return dict(cur.fetchone())


def _build_vehicle_fuel_context(cur, plate_number: str) -> str:
    norm = _normalize_plate(plate_number)
    cur.execute(
        """SELECT v.plate_number, v.vehicle_type, v.ownership_type, v.status,
                  COALESCE(u.full_name, u.username) AS driver_name, u.phone AS driver_phone
           FROM vehicles v
           LEFT JOIN users u ON u.id = v.default_driver_id
           WHERE REPLACE(REPLACE(REPLACE(UPPER(v.plate_number), '-', ''), '.', ''), ' ', '') = %s
           LIMIT 1""",
        (norm,),
    )
    veh = cur.fetchone()
    cur.execute(
        """SELECT id, status, gas_station_name, before_odo_km, after_odo_km, liters_filled,
                  ai_before_odo_km, ai_after_odo_km, ai_liters_filled,
                  request_note, approved_by_name, requested_at, completed_at
           FROM fuel_requests
           WHERE REPLACE(REPLACE(REPLACE(UPPER(plate_number), '-', ''), '.', ''), ' ', '') = %s
           ORDER BY requested_at DESC, id DESC LIMIT 10""",
        (norm,),
    )
    reqs = cur.fetchall()
    lines = [f"Hồ sơ phương tiện: Biển số {plate_number}"]
    if veh:
        lines.append(
            f"- Loại xe: {veh.get('vehicle_type') or '--'} | Hình thức: {veh.get('ownership_type') or '--'} | "
            f"Trạng thái: {veh.get('status') or '--'} | Tài xế phụ trách: {veh.get('driver_name') or '--'} ({veh.get('driver_phone') or '--'})"
        )
    if reqs:
        lines.append(f"- Lịch sử {len(reqs)} lượt đề xuất đổ dầu gần nhất:")
        for r in reqs:
            lines.append(
                f"  + Lượt #{r['id']} [{r.get('status')}] ({r.get('requested_at')}): "
                f"Trạm={r.get('gas_station_name') or '--'}, ODO={r.get('before_odo_km') or '--'} -> {r.get('after_odo_km') or '--'} km, "
                f"Số lít={r.get('liters_filled') or '--'}, Duyệt bởi={r.get('approved_by_name') or '--'}, "
                f"Ghi chú={r.get('request_note') or '--'}"
            )
    else:
        lines.append("- Xe chưa có lịch sử đổ dầu nào trước đó.")
    return "\n".join(lines)


def run_fuel_request_ai_ocr(
    *,
    get_db: Callable,
    upload_dir: str,
    fetch_fuel_requests_fn: Callable,
    emit_event_fn: Callable,
    request_id: int,
    stage: str = "all",
    force_overwrite: bool = False,
    triggered_by: str = "Hệ thống tự động",
) -> Dict[str, Any]:
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT * FROM fuel_requests WHERE id = %s", (request_id,))
        fr = cur.fetchone()
        if not fr:
            raise ValueError(f"Không tìm thấy đề xuất đổ dầu #{request_id}")
        fr = dict(fr)
        plate = (fr.get("plate_number") or "").strip()

        cur.execute(
            "UPDATE fuel_requests SET ai_ocr_status = 'processing', updated_at = CURRENT_TIMESTAMP WHERE id = %s",
            (request_id,),
        )
        conn.commit()

        images: List[Dict[str, str]] = []
        if stage == "before":
            img = _read_upload_image_b64(
                fr.get("before_taplo_photo_url"),
                upload_dir,
                "Đồng hồ Taplo trước khi đổ dầu",
                f"req_{request_id}_before_taplo.jpg",
            )
            if img:
                images.append(img)
            schema = FUEL_BEFORE_SCHEMA
            task_desc = (
                f"Đọc chính xác chỉ số km (ODO) trên ảnh Đồng hồ Taplo TRƯỚC KHI ĐỔ DẦU của xe {plate} "
                f"(Đề xuất đổ dầu #{request_id}). Nếu trên ảnh là số hiển thị có dấu phẩy/chấm phân cách hàng nghìn "
                "(ví dụ 123,456 hoặc 123.456) thì hiểu là số nguyên 123456. "
                "Trả về JSON theo đúng schema: before_odo_km (số km hoặc null nếu không đọc được), "
                "confidence (0..1), anomaly (true nếu ảnh mờ/bất thường/lệch mạnh so với lịch sử xe), "
                "anomaly_note (mô tả ngắn nếu có bất thường, ngược lại chuỗi rỗng), summary (tóm tắt tiếng Việt ngắn gọn)."
            )
            msg_type = "fuel_ocr_before"
        elif stage == "after":
            img_after = _read_upload_image_b64(
                fr.get("after_taplo_photo_url"),
                upload_dir,
                "Đồng hồ Taplo sau khi đổ dầu",
                f"req_{request_id}_after_taplo.jpg",
            )
            img_rcpt = _read_upload_image_b64(
                fr.get("fuel_receipt_photo_url"),
                upload_dir,
                "Phiếu nhận dầu / Hóa đơn cây dầu",
                f"req_{request_id}_receipt.jpg",
            )
            if img_after:
                images.append(img_after)
            if img_rcpt:
                images.append(img_rcpt)
            schema = FUEL_AFTER_SCHEMA
            task_desc = (
                f"Đọc chính xác số liệu nghiệm thu đổ dầu cho xe {plate} (Đề xuất #{request_id}, "
                f"ODO trước đổ đã ghi: {fr.get('before_odo_km') or fr.get('ai_before_odo_km') or 'chưa rõ'} km):\n"
                "1) Từ ảnh Đồng hồ Taplo sau khi đổ: trích xuất after_odo_km (lưu ý dấu phẩy/chấm hàng nghìn như 123,789 -> 123789).\n"
                "2) Từ ảnh Phiếu nhận dầu: trích xuất liters_filled (số lít dầu thực đổ, nếu ảnh không thể hiện số lít rõ ràng thì trả null), "
                "total_amount_vnd (thành tiền VNĐ nếu có, else null), station_name (tên cây dầu nếu thấy, else null).\n"
                "3) Kiểm tra đối chiếu với ODO trước đổ: nếu after_odo_km < before_odo_km hoặc có bất thường thì đặt anomaly=true và nêu rõ trong anomaly_note."
            )
            msg_type = "fuel_ocr_after"
        else:
            for url_key, label, fname in (
                ("before_taplo_photo_url", "1. Đồng hồ Taplo trước khi đổ dầu", f"req_{request_id}_before.jpg"),
                ("after_taplo_photo_url", "2. Đồng hồ Taplo sau khi đổ dầu", f"req_{request_id}_after.jpg"),
                ("fuel_receipt_photo_url", "3. Phiếu nhận dầu / Hóa đơn cây dầu", f"req_{request_id}_receipt.jpg"),
            ):
                img = _read_upload_image_b64(fr.get(url_key), upload_dir, label, fname)
                if img:
                    images.append(img)
            schema = FUEL_ALL_SCHEMA
            task_desc = (
                f"Đọc toàn bộ ảnh chứng từ của Đề xuất đổ dầu #{request_id} - Xe {plate} và trích xuất JSON:\n"
                "- before_odo_km: chỉ số km từ ảnh 1 (Taplo trước đổ), bỏ dấu phẩy/chấm hàng nghìn (vd 123,456 -> 123456).\n"
                "- after_odo_km: chỉ số km từ ảnh 2 (Taplo sau đổ), bỏ dấu phẩy/chấm hàng nghìn (vd 123,789 -> 123789).\n"
                "- liters_filled: số lít dầu từ ảnh 3 (Phiếu nhận dầu; nếu ảnh không ghi số lít thì trả null).\n"
                "- total_amount_vnd, station_name: nếu đọc được trên phiếu dầu, ngược lại null.\n"
                "- confidence (0..1), anomaly (true/false), anomaly_note, summary (tiếng Việt ngắn gọn)."
            )
            msg_type = "fuel_ocr_all"

        if not images:
            cur.execute(
                """UPDATE fuel_requests
                   SET ai_ocr_status = 'error',
                       ai_summary = 'Không tìm thấy tệp ảnh trên máy chủ để AI đọc.',
                       updated_at = CURRENT_TIMESTAMP
                   WHERE id = %s""",
                (request_id,),
            )
            conn.commit()
            rows = fetch_fuel_requests_fn(cur, request_id=request_id, include_qr_for_manager=True)
            return {"success": False, "message": "Không tìm thấy ảnh để đọc", "data": rows[0] if rows else fr}

        conv = _get_or_create_vehicle_conv(cur, plate)
        conv_id = conv.get("agy_conversation_id")
        turn_count = int(conv.get("turn_count") or 0)
        max_turns = int(conv.get("max_turns_before_rotate") or MAX_TURNS_BEFORE_ROTATE)
        if conv_id and turn_count >= max_turns:
            conv_id = None
            turn_count = 0

        prompt_parts = []
        if not conv_id:
            prompt_parts.append(
                f"Bạn là trợ lý AI chuyên trách riêng cho xe {plate} của Công ty CP TM Xi Măng Sao Mai. "
                "Hội thoại này lưu dài hạn lịch sử vận hành và đổ dầu của riêng xe này.\n"
                + _build_vehicle_fuel_context(cur, plate)
            )
        prompt_parts.append(task_desc)
        full_prompt = "\n\n".join(prompt_parts)

        bridge_res = _call_bridge(
            plate_number=plate,
            prompt=full_prompt,
            conversation_id=conv_id,
            model=DEFAULT_AI_MODEL or None,
            json_schema=schema,
            images=images,
            timeout_seconds=90,
        )

        new_conv_id = bridge_res.get("conversation_id") or conv_id
        parsed = bridge_res.get("structured_output")
        if not isinstance(parsed, dict):
            try:
                parsed = json.loads(bridge_res.get("response") or "{}")
            except Exception:
                parsed = {}

        ai_before = _to_float_or_none(parsed.get("before_odo_km"))
        ai_after = _to_float_or_none(parsed.get("after_odo_km"))
        ai_liters = _to_float_or_none(parsed.get("liters_filled"))
        ai_conf = _to_float_or_none(parsed.get("confidence"))
        ai_summary = str(parsed.get("summary") or bridge_res.get("response") or "").strip()
        anomaly_flag = bool(parsed.get("anomaly"))
        anomaly_notes: List[str] = []
        if str(parsed.get("anomaly_note") or "").strip():
            anomaly_notes.append(str(parsed.get("anomaly_note")).strip())

        # Kiểm tra chênh lệch giữa ODO đã ghi nhận và lượt AI quét đối chiếu
        existing_before = _to_float_or_none(fr.get("before_odo_km"))
        existing_after = _to_float_or_none(fr.get("after_odo_km"))
        if ai_before is not None and existing_before is not None and abs(ai_before - existing_before) > 20:
            anomaly_flag = True
            anomaly_notes.append(
                f"ODO trước đổ ({existing_before:g} km) lệch so với lượt quét AI đối chiếu ({ai_before:g} km)."
            )
        if ai_after is not None and existing_after is not None and abs(ai_after - existing_after) > 20:
            anomaly_flag = True
            anomaly_notes.append(
                f"ODO sau đổ ({existing_after:g} km) lệch so với lượt quét AI đối chiếu ({ai_after:g} km)."
            )
        eff_before = ai_before if (force_overwrite and ai_before is not None) else (existing_before if existing_before is not None else ai_before)
        eff_after = ai_after if (force_overwrite and ai_after is not None) else (existing_after if existing_after is not None else ai_after)
        if eff_before is not None and eff_after is not None and eff_after < eff_before:
            anomaly_flag = True
            anomaly_notes.append(
                f"ODO sau đổ ({eff_after:g} km) nhỏ hơn ODO trước đổ ({eff_before:g} km)."
            )

        final_anomaly_note = " | ".join(dict.fromkeys(anomaly_notes))

        if force_overwrite:
            cur.execute(
                """UPDATE fuel_requests
                   SET before_odo_km = COALESCE(%s, before_odo_km),
                       after_odo_km = COALESCE(%s, after_odo_km),
                       liters_filled = COALESCE(%s, liters_filled),
                       ai_before_odo_km = COALESCE(%s, ai_before_odo_km),
                       ai_after_odo_km = COALESCE(%s, ai_after_odo_km),
                       ai_liters_filled = COALESCE(%s, ai_liters_filled),
                       ai_confidence = %s,
                       ai_summary = %s,
                       ai_anomaly_flag = %s,
                       ai_anomaly_note = %s,
                       ai_raw_json = %s::jsonb,
                       ai_conversation_id = %s,
                       ai_ocr_status = 'done',
                       ai_processed_at = CURRENT_TIMESTAMP,
                       updated_at = CURRENT_TIMESTAMP
                   WHERE id = %s""",
                (
                    ai_before,
                    ai_after,
                    ai_liters,
                    ai_before,
                    ai_after,
                    ai_liters,
                    ai_conf,
                    ai_summary,
                    anomaly_flag,
                    final_anomaly_note or None,
                    json.dumps(parsed, ensure_ascii=False),
                    new_conv_id,
                    request_id,
                ),
            )
        else:
            cur.execute(
                """UPDATE fuel_requests
                   SET before_odo_km = COALESCE(before_odo_km, %s),
                       after_odo_km = COALESCE(after_odo_km, %s),
                       liters_filled = COALESCE(liters_filled, %s),
                       ai_before_odo_km = COALESCE(%s, ai_before_odo_km),
                       ai_after_odo_km = COALESCE(%s, ai_after_odo_km),
                       ai_liters_filled = COALESCE(%s, ai_liters_filled),
                       ai_confidence = %s,
                       ai_summary = %s,
                       ai_anomaly_flag = %s,
                       ai_anomaly_note = %s,
                       ai_raw_json = %s::jsonb,
                       ai_conversation_id = %s,
                       ai_ocr_status = 'done',
                       ai_processed_at = CURRENT_TIMESTAMP,
                       updated_at = CURRENT_TIMESTAMP
                   WHERE id = %s""",
                (
                    ai_before,
                    ai_after,
                    ai_liters,
                    ai_before,
                    ai_after,
                    ai_liters,
                    ai_conf,
                    ai_summary,
                    anomaly_flag,
                    final_anomaly_note or None,
                    json.dumps(parsed, ensure_ascii=False),
                    new_conv_id,
                    request_id,
                ),
            )

        cur.execute(
            """UPDATE vehicle_ai_conversations
               SET agy_conversation_id = %s,
                   turn_count = %s,
                   last_summary = %s,
                   updated_at = CURRENT_TIMESTAMP
               WHERE plate_number = %s""",
            (new_conv_id, turn_count + 1, ai_summary[:500], plate),
        )

        photo_urls = [
            u
            for u in (
                fr.get("before_taplo_photo_url") if stage in ("before", "all") else None,
                fr.get("after_taplo_photo_url") if stage in ("after", "all") else None,
                fr.get("fuel_receipt_photo_url") if stage in ("after", "all") else None,
            )
            if u
        ]
        summary_lines = [f"[AI OCR tự động - Đề xuất đổ dầu #{request_id}]"]
        if ai_before is not None:
            summary_lines.append(f"- ODO trước đổ: {ai_before:g} km")
        if ai_after is not None:
            summary_lines.append(f"- ODO sau đổ: {ai_after:g} km")
        if ai_liters is not None:
            summary_lines.append(f"- Số lít dầu: {ai_liters:g} lít")
        if ai_summary:
            summary_lines.append(f"- Nhận xét: {ai_summary}")
        if final_anomaly_note:
            summary_lines.append(f"- Cảnh báo: {final_anomaly_note}")

        cur.execute(
            """INSERT INTO vehicle_ai_messages
                   (plate_number, agy_conversation_id, role, message_type, fuel_request_id,
                    sender_name, content, image_urls, extracted_json)
               VALUES (%s, %s, 'assistant', %s, %s, %s, %s, %s::jsonb, %s::jsonb)""",
            (
                plate,
                new_conv_id,
                msg_type,
                request_id,
                f"AGY CLI ({triggered_by})",
                "\n".join(summary_lines),
                json.dumps(photo_urls, ensure_ascii=False),
                json.dumps(parsed, ensure_ascii=False),
            ),
        )

        conn.commit()
        rows = fetch_fuel_requests_fn(cur, request_id=request_id, include_qr_for_manager=True)
        updated_item = rows[0] if rows else {"id": request_id}
        emit_event_fn("fuel_request_ai_updated", updated_item)
        return {
            "success": True,
            "conversation_id": new_conv_id,
            "extracted": parsed,
            "data": updated_item,
        }
    except Exception as e:
        try:
            conn.rollback()
            cur.execute(
                """UPDATE fuel_requests
                   SET ai_ocr_status = 'error',
                       ai_summary = %s,
                       updated_at = CURRENT_TIMESTAMP
                   WHERE id = %s""",
                (f"Lỗi AI OCR: {str(e)[:300]}", request_id),
            )
            conn.commit()
        except Exception:
            pass
        return {"success": False, "message": str(e)}
    finally:
        cur.close()
        conn.close()


def trigger_fuel_ocr_background(
    *,
    get_db: Callable,
    upload_dir: str,
    fetch_fuel_requests_fn: Callable,
    emit_event_fn: Callable,
    request_id: int,
    stage: str,
) -> None:
    def _worker():
        res = run_fuel_request_ai_ocr(
            get_db=get_db,
            upload_dir=upload_dir,
            fetch_fuel_requests_fn=fetch_fuel_requests_fn,
            emit_event_fn=emit_event_fn,
            request_id=request_id,
            stage=stage,
            force_overwrite=False,
            triggered_by="Tự động khi tài xế gửi ảnh",
        )
        if not res.get("success"):
            print(f"[vehicle_ai] OCR nền thất bại cho fuel_request #{request_id}: {res.get('message')}")

    threading.Thread(target=_worker, daemon=True).start()


class FuelOcrTriggerRequest(BaseModel):
    stage: str = "all"
    force_overwrite: bool = False


class TaploOcrRequest(BaseModel):
    plate_number: str
    photo_base64: Optional[str] = None
    photo_url: Optional[str] = None
    filename: Optional[str] = None
    context_label: Optional[str] = None


def _get_previous_vehicle_odo(cur, plate_number: str) -> Optional[float]:
    norm = _normalize_plate(plate_number)
    if not norm:
        return None
    candidates: List[tuple] = []
    try:
        cur.execute(
            """SELECT COALESCE(km_confirmed, km_ocr) AS odo_val,
                      COALESCE(completed_at, created_at) AS ts
               FROM kiem_tra_dau_ngay
               WHERE REPLACE(REPLACE(REPLACE(UPPER(plate_number), '-', ''), '.', ''), ' ', '') = %s
                 AND COALESCE(km_confirmed, km_ocr, 0) > 0
               ORDER BY COALESCE(completed_at, created_at) DESC, id DESC
               LIMIT 1""",
            (norm,),
        )
        r1 = cur.fetchone()
        if r1 and r1.get("odo_val") is not None:
            ts1 = r1.get("ts")
            candidates.append((ts1.timestamp() if hasattr(ts1, "timestamp") else 0.0, float(r1["odo_val"])))
    except Exception:
        pass
    try:
        cur.execute(
            """SELECT COALESCE(after_odo_km, before_odo_km, ai_after_odo_km, ai_before_odo_km) AS odo_val,
                      COALESCE(completed_at, requested_at) AS ts
               FROM fuel_requests
               WHERE REPLACE(REPLACE(REPLACE(UPPER(plate_number), '-', ''), '.', ''), ' ', '') = %s
                 AND COALESCE(after_odo_km, before_odo_km, ai_after_odo_km, ai_before_odo_km, 0) > 0
               ORDER BY COALESCE(completed_at, requested_at) DESC, id DESC
               LIMIT 1""",
            (norm,),
        )
        r2 = cur.fetchone()
        if r2 and r2.get("odo_val") is not None:
            ts2 = r2.get("ts")
            candidates.append((ts2.timestamp() if hasattr(ts2, "timestamp") else 0.0, float(r2["odo_val"])))
    except Exception:
        pass
    try:
        cur.execute(
            """SELECT odo_val, ts FROM (
                   SELECT pump_slip_before_odo_km AS odo_val,
                          COALESCE(pump_slip_before_time, updated_at, created_at) AS ts
                   FROM orders
                   WHERE REPLACE(REPLACE(REPLACE(UPPER(COALESCE(assigned_vehicle_plate, '')), '-', ''), '.', ''), ' ', '') = %s
                     AND COALESCE(pump_slip_before_odo_km, 0) > 0
                   UNION ALL
                   SELECT arrival_photo_odo_km AS odo_val,
                          COALESCE(arrival_photo_time, updated_at, created_at) AS ts
                   FROM orders
                   WHERE REPLACE(REPLACE(REPLACE(UPPER(COALESCE(assigned_vehicle_plate, '')), '-', ''), '.', ''), ' ', '') = %s
                     AND COALESCE(arrival_photo_odo_km, 0) > 0
               ) t
               ORDER BY ts DESC
               LIMIT 1""",
            (norm, norm),
        )
        r3 = cur.fetchone()
        if r3 and r3.get("odo_val") is not None:
            ts3 = r3.get("ts")
            candidates.append((ts3.timestamp() if hasattr(ts3, "timestamp") else 0.0, float(r3["odo_val"])))
    except Exception:
        pass
    if not candidates:
        return None
    candidates.sort(key=lambda item: item[0], reverse=True)
    return candidates[0][1]


def run_taplo_photo_ocr(
    *,
    get_db: Callable,
    upload_dir: str,
    plate_number: str,
    photo_base64: Optional[str] = None,
    photo_url: Optional[str] = None,
    filename: Optional[str] = None,
    context_label: Optional[str] = None,
    triggered_by: str = "Tài xế",
) -> Dict[str, Any]:
    plate = (plate_number or "").strip() or "UNKNOWN"
    ctx_label = (context_label or "").strip() or "kiểm tra xe 5 ảnh đầu ngày"
    norm_photo_url = _normalize_upload_ref(photo_url)
    image_entry: Optional[Dict[str, str]] = None
    raw_b64 = (photo_base64 or "").strip()
    if raw_b64:
        if "," in raw_b64 and raw_b64.startswith("data:"):
            raw_b64 = raw_b64.split(",", 1)[1]
        image_entry = {
            "filename": (filename or "taplo_inspection.jpg").strip() or "taplo_inspection.jpg",
            "label": f"Ảnh Đồng hồ Taplo (ODO) - {ctx_label}",
            "base64": raw_b64,
        }
    elif photo_url:
        image_entry = _read_upload_image_b64(
            photo_url,
            upload_dir,
            f"Ảnh Đồng hồ Taplo (ODO) - {ctx_label}",
            (filename or "taplo_inspection.jpg").strip() or "taplo_inspection.jpg",
        )

    if not image_entry:
        return {"success": False, "message": "Thiếu dữ liệu ảnh Đồng hồ Taplo."}

    conn = get_db()
    cur = conn.cursor()
    try:
        previous_km = _get_previous_vehicle_odo(cur, plate)
        conv = _get_or_create_vehicle_conv(cur, plate)
        conv_id = conv.get("agy_conversation_id")
        turn_count = int(conv.get("turn_count") or 0)
        max_turns = int(conv.get("max_turns_before_rotate") or MAX_TURNS_BEFORE_ROTATE)
        if conv_id and turn_count >= max_turns:
            conv_id = None
            turn_count = 0

        prev_hint = (
            f"Mốc ODO gần nhất trước đó của xe {plate} trong CSDL là {previous_km:g} km (chỉ dùng để đối chiếu bất thường, TUYỆT ĐỐI chỉ trả về đúng con số nhìn thấy thực tế trên ảnh). "
            if previous_km is not None
            else ""
        )
        prompt = (
            f"Hãy đọc CHÍNH XÁC tuyệt đối chỉ số TỔNG KM HÀNH TRÌNH (ODO / Odometer) hiển thị trên ảnh Đồng hồ Taplo của xe tải/đầu kéo {plate} ({ctx_label}).\n"
            "Quy tắc bắt buộc:\n"
            "1) Phân biệt rõ tổng ODO với đồng hồ quãng đường phụ Trip A / Trip B, tốc độ (km/h), vòng tua máy (RPM), giờ hoặc nhiệt độ.\n"
            "2) Nếu con số có dấu phẩy/chấm phân cách hàng nghìn (ví dụ 124,580 hoặc 124.580) thì quy đổi thành số nguyên 124580. Nếu là công-tơ-mét cơ có chữ số hàng phần mười (màu khác ở cuối), bỏ chữ số phần mười và chỉ lấy phần km nguyên.\n"
            "3) Nếu ảnh bị xoay ngang/dọc 90 độ hoặc 180 độ, hãy tự điều chỉnh góc nhìn để đọc chính xác toàn bộ dãy chữ số ODO từ trái sang phải (chú ý chữ ODO hoặc đơn vị km ngay cạnh dãy số).\n"
            "4) Nếu ảnh quá mờ, lóa sáng, bị che khuất, không phải đồng hồ taplo thực tế của xe hoặc không thấy rõ chỉ số ODO thì trả odo_km = null, readable = false, anomaly = true và nêu rõ lý do trong anomaly_note.\n"
            + prev_hint
            + "Trả về JSON theo đúng schema: odo_km, raw_text (chuỗi số gốc nhìn thấy trên mặt đồng hồ), confidence (0..1), readable (true/false), anomaly (true/false), anomaly_note, summary (tóm tắt tiếng Việt ngắn gọn)."
        )

        bridge_res = _call_bridge(
            plate_number=plate,
            prompt=prompt,
            conversation_id=conv_id,
            model=DEFAULT_AI_MODEL or None,
            json_schema=TAPLO_OCR_SCHEMA,
            images=[image_entry],
            timeout_seconds=90,
        )

        new_conv_id = bridge_res.get("conversation_id") or conv_id
        parsed = bridge_res.get("structured_output")
        if not isinstance(parsed, dict):
            try:
                parsed = json.loads(bridge_res.get("response") or "{}")
            except Exception:
                parsed = {}

        odo_km = _to_float_or_none(parsed.get("odo_km"))
        if odo_km is not None and odo_km <= 0:
            odo_km = None
        raw_text = str(parsed.get("raw_text") or "").strip()
        confidence = _to_float_or_none(parsed.get("confidence"))
        readable = bool(parsed.get("readable")) if "readable" in parsed else (odo_km is not None)
        if odo_km is None:
            readable = False
        anomaly = bool(parsed.get("anomaly"))
        anomaly_notes: List[str] = []
        if str(parsed.get("anomaly_note") or "").strip():
            anomaly_notes.append(str(parsed.get("anomaly_note")).strip())

        diff_km: Optional[float] = None
        if odo_km is not None and previous_km is not None:
            diff_km = round(odo_km - previous_km, 1)
            if odo_km < previous_km:
                anomaly = True
                anomaly_notes.append(
                    f"Chỉ số ODO ({odo_km:g} km) nhỏ hơn mốc gần nhất trước đó ({previous_km:g} km)."
                )

        summary = str(parsed.get("summary") or "").strip()
        final_anomaly_note = " | ".join(dict.fromkeys(anomaly_notes))

        extracted_payload = {
            **parsed,
            "odo_km": odo_km,
            "raw_text": raw_text,
            "confidence": confidence,
            "readable": readable,
            "previous_km": previous_km,
            "diff_km": diff_km,
            "anomaly": anomaly,
            "anomaly_note": final_anomaly_note,
            "summary": summary,
            "photo_url": norm_photo_url or None,
            "context_label": ctx_label,
        }

        cur.execute(
            """UPDATE vehicle_ai_conversations
               SET agy_conversation_id = %s,
                   turn_count = %s,
                   last_summary = %s,
                   updated_at = CURRENT_TIMESTAMP
               WHERE plate_number = %s""",
            (new_conv_id, turn_count + 1, (summary or f"ODO Taplo: {odo_km}")[:500], plate),
        )
        msg_lines = [f"[AI OCR Taplo ({ctx_label}) - Xe {plate}]"]
        msg_lines.append(
            f"- ODO đọc được: {odo_km:g} km (gốc: {raw_text or '--'})"
            if odo_km is not None
            else "- Không đọc được chỉ số ODO rõ ràng trên ảnh."
        )
        if previous_km is not None:
            msg_lines.append(f"- Mốc ODO gần nhất trước đó: {previous_km:g} km")
        if summary:
            msg_lines.append(f"- Nhận xét: {summary}")
        if final_anomaly_note:
            msg_lines.append(f"- Cảnh báo: {final_anomaly_note}")

        saved_images = [norm_photo_url] if norm_photo_url else []
        cur.execute(
            """INSERT INTO vehicle_ai_messages
                   (plate_number, agy_conversation_id, role, message_type, sender_name, content, image_urls, extracted_json)
               VALUES (%s, %s, 'assistant', 'taplo_ocr', %s, %s, %s::jsonb, %s::jsonb)""",
            (
                plate,
                new_conv_id,
                f"AGY CLI ({triggered_by})",
                "\n".join(msg_lines),
                json.dumps(saved_images, ensure_ascii=False),
                json.dumps(extracted_payload, ensure_ascii=False),
            ),
        )
        conn.commit()
        return {
            "success": True,
            "plate_number": plate,
            "odo_km": odo_km,
            "raw_text": raw_text,
            "confidence": confidence,
            "readable": readable,
            "previous_km": previous_km,
            "diff_km": diff_km,
            "anomaly": anomaly,
            "anomaly_note": final_anomaly_note,
            "summary": summary,
            "conversation_id": new_conv_id,
            "extracted": extracted_payload,
            "duration_seconds": bridge_res.get("duration_seconds"),
        }
    except Exception as e:
        try:
            conn.rollback()
        except Exception:
            pass
        return {"success": False, "message": str(e)}
    finally:
        cur.close()
        conn.close()


def resolve_or_run_verified_taplo_odo(
    *,
    get_db: Callable,
    upload_dir: str,
    plate_number: str,
    photo_url: str,
    context_label: str,
    triggered_by: str = "Tài xế",
    cache_only: bool = False,
) -> Dict[str, Any]:
    """
    Tra cứu hoặc chạy AI OCR đọc chỉ số ODO trên ảnh Đồng hồ Taplo của tài xế.
    - Nếu ảnh vừa được AI OCR thành công qua /api/v1/ai/ocr-taplo -> tái sử dụng kết quả đã lưu (<5ms).
    - Nếu cache_only=True -> chỉ tra cache, KHÔNG gọi AI OCR đồng bộ để tránh treo request nộp phiếu của tài xế.
    - Nếu cache_only=False và chưa có bản ghi -> chạy AI OCR trên máy chủ.
    """
    plate = (plate_number or "").strip() or "UNKNOWN"
    norm_plate = _normalize_plate(plate)
    norm_url = _normalize_upload_ref(photo_url)
    if not norm_url:
        return {
            "success": False,
            "readable": False,
            "message": "Thiếu ảnh Đồng hồ Taplo.",
        }

    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute(
            """SELECT agy_conversation_id, extracted_json
               FROM vehicle_ai_messages
               WHERE REPLACE(REPLACE(REPLACE(UPPER(plate_number), '-', ''), '.', ''), ' ', '') = %s
                 AND message_type IN ('taplo_ocr', 'inspection_taplo_ocr')
                 AND image_urls @> %s::jsonb
               ORDER BY id DESC
               LIMIT 1""",
            (norm_plate, json.dumps([norm_url], ensure_ascii=False)),
        )
        row = cur.fetchone()
        if row and isinstance(row.get("extracted_json"), dict):
            ext = row["extracted_json"]
            odo_val = _to_float_or_none(ext.get("odo_km"))
            readable_val = bool(ext.get("readable")) if "readable" in ext else (odo_val is not None)
            if readable_val and odo_val is not None and odo_val > 0:
                return {
                    "success": True,
                    "cached": True,
                    "plate_number": plate,
                    "odo_km": odo_val,
                    "raw_text": str(ext.get("raw_text") or "").strip(),
                    "confidence": _to_float_or_none(ext.get("confidence")),
                    "readable": True,
                    "previous_km": _to_float_or_none(ext.get("previous_km")),
                    "diff_km": _to_float_or_none(ext.get("diff_km")),
                    "anomaly": bool(ext.get("anomaly")),
                    "anomaly_note": str(ext.get("anomaly_note") or "").strip(),
                    "summary": str(ext.get("summary") or "").strip(),
                    "conversation_id": row.get("agy_conversation_id"),
                    "extracted": ext,
                }
    except Exception:
        pass
    finally:
        cur.close()
        conn.close()

    if cache_only:
        return {
            "success": False,
            "cached": False,
            "readable": False,
            "message": "Chưa có kết quả AI OCR trong bộ nhớ đệm.",
        }

    res = run_taplo_photo_ocr(
        get_db=get_db,
        upload_dir=upload_dir,
        plate_number=plate,
        photo_url=photo_url,
        context_label=context_label,
        triggered_by=triggered_by,
    )
    if res.get("success") and res.get("readable") and (res.get("odo_km") or 0) > 0:
        return res
    err_reason = (
        str(res.get("anomaly_note") or "").strip()
        or str(res.get("message") or "").strip()
        or "Ảnh Đồng hồ Taplo chưa rõ chỉ số km."
    )
    return {
        "success": False,
        "readable": False,
        "message": f"{err_reason} Vui lòng chụp lại ảnh Đồng hồ Taplo rõ nét hơn.",
    }


def register_vehicle_ai_routes(
    app,
    *,
    get_db: Callable,
    get_current_user: Callable,
    upload_dir: str,
    fetch_fuel_requests_fn: Callable,
    emit_event_fn: Callable,
) -> None:
    def _require_staff(current_user: dict) -> None:
        roles = [str(r).strip().lower() for r in current_user.get("roles", [])]
        username = (current_user.get("username") or "").strip().lower()
        if username == "admin" or any(r in ("admin", "manager", "dispatcher") for r in roles):
            return
        raise HTTPException(
            status_code=403,
            detail="Chỉ Quản trị viên, Quản lý và Điều phối viên mới được sử dụng tính năng AI theo xe.",
        )

    @app.get("/api/v1/ai-bridge/status")
    def get_ai_bridge_status(current_user: dict = Depends(get_current_user)):
        _require_staff(current_user)
        return resolve_bridge_status(force_refresh=True)

    @app.post("/api/v1/ai/ocr-taplo")
    def ocr_taplo_photo_endpoint(
        body: TaploOcrRequest,
        current_user: dict = Depends(get_current_user),
    ):
        actor = current_user.get("full_name") or current_user.get("username") or "Tài xế"
        res = run_taplo_photo_ocr(
            get_db=get_db,
            upload_dir=upload_dir,
            plate_number=body.plate_number,
            photo_base64=body.photo_base64,
            photo_url=body.photo_url,
            filename=body.filename,
            context_label=body.context_label,
            triggered_by=actor,
        )
        if not res.get("success"):
            raise HTTPException(
                status_code=503,
                detail=res.get("message") or "Không thể xử lý ảnh Đồng hồ Taplo lúc này. Vui lòng thử lại.",
            )
        return res

    @app.post("/api/v1/fuel-requests/{request_id}/ai-ocr")
    def trigger_manual_fuel_ai_ocr(
        request_id: int,
        body: FuelOcrTriggerRequest = FuelOcrTriggerRequest(),
        current_user: dict = Depends(get_current_user),
    ):
        _require_staff(current_user)
        actor = current_user.get("full_name") or current_user.get("username") or "Quản lý"
        res = run_fuel_request_ai_ocr(
            get_db=get_db,
            upload_dir=upload_dir,
            fetch_fuel_requests_fn=fetch_fuel_requests_fn,
            emit_event_fn=emit_event_fn,
            request_id=request_id,
            stage=body.stage or "all",
            force_overwrite=bool(body.force_overwrite),
            triggered_by=actor,
        )
        if not res.get("success"):
            raise HTTPException(
                status_code=503,
                detail=res.get("message") or "Không thể chạy AI OCR lúc này.",
            )
        return res
