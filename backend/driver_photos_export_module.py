"""Module xuất & tải hình ảnh tài xế đã chụp về máy cục bộ (dạng file ZIP).

Chỉ cho phép Quản trị viên (admin) và Quản lý (manager) truy cập.
- Tóm tắt số lượng ảnh & dung lượng dự kiến: GET /api/v1/driver-photos/export/summary
- Tải file ZIP (ZIP_STORED, ghi tạm ra đĩa rồi stream + tự xóa sau khi trả):
  GET /api/v1/driver-photos/export/download

Nguồn ảnh tài xế chụp gồm:
- kiem_tra_dau_ngay (gầm trước, gầm sau, hông trái, hông phải, taplo/ODO)
- orders (B1 vào nhà máy, B2 phiếu cân, B3 đến công trình, B4 giao hàng, phiếu bơm, báo hỏng, sửa chữa)
- fuel_requests (taplo trước, taplo sau, phiếu dầu, bình dầu; bỏ qua qr_image_url vì là QR cây dầu)
- bao_hong (ảnh hiện trường sự cố)
- cap_dau (ảnh đồng hồ, hóa đơn)
- chung_tu_chuyen (ảnh chứng từ chuyến)
- vehicle_odo_history (chỉ lấy thêm manual_odo nếu chưa trùng đường dẫn)

Tự động loại bỏ ảnh QR cây dầu, bản sao watermark Zalo (*_zalo_wm.*), khử trùng
đường dẫn tệp trên ổ đĩa và chặn mọi đường dẫn vượt ra ngoài UPLOAD_DIR.
"""

from __future__ import annotations

import csv
import io
import os
import re
import tempfile
import zipfile
from datetime import date, datetime, timedelta, timezone
from typing import Any, Callable, Dict, List, Optional, Set, Tuple

from fastapi import Depends, FastAPI, HTTPException, Query, status
from fastapi.responses import FileResponse
from starlette.background import BackgroundTask

VN_TZ = timezone(timedelta(hours=7))

VALID_CATEGORIES = ("all", "inspection", "order", "fuel", "breakdown", "other")
VALID_ORDER_STEPS = ("b1", "b2", "b3", "b4")
ORDER_STEP_LABELS: Dict[str, str] = {
    "b1": "B1 - Vào nhà máy",
    "b2": "B2 - Phiếu cân",
    "b3": "B3 - Đến công trình",
    "b4": "B4 - Giao hàng",
}

CATEGORY_LABELS: Dict[str, str] = {
    "inspection": "Kiểm tra xe",
    "order": "Đơn hàng (B1-B4 & sự cố)",
    "fuel": "Đổ dầu",
    "breakdown": "Báo hỏng xe",
    "other": "Cấp dầu / Chứng từ / ODO thủ công",
}

CATEGORY_FOLDERS: Dict[str, str] = {
    "inspection": "kiem_tra_xe",
    "order": "don_hang",
    "fuel": "do_dau",
    "breakdown": "bao_hong",
    "other": "khac",
}

_SAFE_SEGMENT_RE = re.compile(r"[^A-Za-z0-9._-]+")
_ALLOWED_IMAGE_EXTS = {".jpg", ".jpeg", ".png", ".webp", ".heic", ".heif", ".bmp", ".gif"}


def _sanitize_segment(value: Any, fallback: str = "khong_ro") -> str:
    txt = str(value or "").strip()
    if not txt:
        return fallback
    txt = _SAFE_SEGMENT_RE.sub("_", txt).strip("._-")
    return txt[:64] if txt else fallback


def _parse_iso_date(raw: Optional[str], field_label: str) -> Optional[date]:
    txt = (raw or "").strip()
    if not txt:
        return None
    try:
        return date.fromisoformat(txt)
    except ValueError:
        raise HTTPException(
            status_code=400,
            detail=f"{field_label} không hợp lệ (cần định dạng YYYY-MM-DD).",
        )


def _parse_order_steps(raw: Optional[str]) -> Optional[Tuple[str, ...]]:
    """Chuẩn hóa danh sách bước B1-B4 (phân tách dấu phẩy). Trả None nếu không lọc."""
    txt = (raw or "").strip().lower()
    if not txt:
        return None
    requested: Set[str] = set()
    invalid: List[str] = []
    for token in re.split(r"[,\s;]+", txt):
        if not token:
            continue
        if token in VALID_ORDER_STEPS:
            requested.add(token)
        else:
            invalid.append(token)
    if invalid:
        raise HTTPException(
            status_code=400,
            detail=(
                f"Bước đơn hàng không hợp lệ: {', '.join(invalid)}. "
                f"Chỉ chấp nhận {', '.join(s.upper() for s in VALID_ORDER_STEPS)}."
            ),
        )
    if not requested:
        return None
    return tuple(step for step in VALID_ORDER_STEPS if step in requested)


def _date_bounds_utc7(
    date_from: Optional[date],
    date_to: Optional[date],
) -> Tuple[Optional[datetime], Optional[datetime]]:
    start_dt = (
        datetime(date_from.year, date_from.month, date_from.day, 0, 0, 0, tzinfo=VN_TZ)
        if date_from is not None
        else None
    )
    end_excl_dt = (
        datetime(date_to.year, date_to.month, date_to.day, 0, 0, 0, tzinfo=VN_TZ)
        + timedelta(days=1)
        if date_to is not None
        else None
    )
    return start_dt, end_excl_dt


def _coerce_vn_date_str(val: Any) -> str:
    if val is None:
        return "khong_ro_ngay"
    if isinstance(val, datetime):
        dt = val if val.tzinfo is not None else val.replace(tzinfo=VN_TZ)
        return dt.astimezone(VN_TZ).date().isoformat()
    if isinstance(val, date):
        return val.isoformat()
    txt = str(val).strip()
    if len(txt) >= 10:
        return txt[:10]
    return "khong_ro_ngay"


def _normalize_plate_key(raw: Any) -> str:
    txt = str(raw or "").upper().strip()
    return re.sub(r"[^A-Z0-9]", "", txt)


def _resolve_safe_upload_path(upload_dir: str, raw_url: Optional[str]) -> Optional[str]:
    """Đổi đường dẫn DB (vd /uploads/orders/abc.jpg) sang đường dẫn tuyệt đối an toàn trên đĩa."""
    raw = (raw_url or "").strip()
    if not raw:
        return None
    if raw.startswith(("http://", "https://")):
        # Chỉ chấp nhận nếu chứa phân đoạn /uploads/
        marker = "/uploads/"
        idx = raw.find(marker)
        if idx < 0:
            return None
        raw = raw[idx:]
    raw_no_query = raw.split("?", 1)[0].split("#", 1)[0].strip()
    if not raw_no_query:
        return None
    if raw_no_query.startswith("/uploads/"):
        rel = raw_no_query[len("/uploads/"):]
    elif raw_no_query.startswith("uploads/"):
        rel = raw_no_query[len("uploads/"):]
    else:
        rel = raw_no_query.lstrip("/")

    if not rel or "\x00" in rel:
        return None

    rel_norm = os.path.normpath(rel).replace("\\", "/")
    if rel_norm.startswith("..") or rel_norm.startswith("/"):
        return None

    # Loại trừ kho ảnh QR cây dầu do admin upload và bản sao watermark Zalo OA
    if rel_norm.startswith("gas_station_qr/"):
        return None
    base_name = os.path.basename(rel_norm)
    stem, ext = os.path.splitext(base_name)
    if stem.lower().endswith("_zalo_wm"):
        return None
    if ext.lower() not in _ALLOWED_IMAGE_EXTS:
        return None

    root_real = os.path.realpath(upload_dir)
    full_real = os.path.realpath(os.path.join(root_real, rel_norm))
    try:
        if os.path.commonpath([root_real, full_real]) != root_real:
            return None
    except ValueError:
        return None
    if not os.path.isfile(full_real):
        return None
    return full_real


def _make_unique_arcname(base_arcname: str, used_arcnames: Set[str]) -> str:
    if base_arcname not in used_arcnames:
        used_arcnames.add(base_arcname)
        return base_arcname
    stem, ext = os.path.splitext(base_arcname)
    idx = 2
    while True:
        candidate = f"{stem}_{idx}{ext}"
        if candidate not in used_arcnames:
            used_arcnames.add(candidate)
            return candidate
        idx += 1


def _collect_driver_photo_entries(
    cur,
    *,
    upload_dir: str,
    category: str = "all",
    date_from: Optional[date] = None,
    date_to: Optional[date] = None,
    plate_number: Optional[str] = None,
    order_steps: Optional[Tuple[str, ...]] = None,
) -> Tuple[List[Dict[str, Any]], int]:
    """Quét các bảng nghiệp vụ và trả (danh sách ảnh duy nhất tồn tại trên đĩa, số tham chiếu thiếu file)."""
    start_dt, end_excl_dt = _date_bounds_utc7(date_from, date_to)
    plate_filter_key = _normalize_plate_key(plate_number)

    seen_real_paths: Set[str] = set()
    used_arcnames: Set[str] = set()
    entries: List[Dict[str, Any]] = []
    missing_file_count = 0

    def _add_entry(
        *,
        cat: str,
        raw_url: Any,
        dt_val: Any,
        plate_val: Any,
        ref_code: Any,
        slot_label: str,
        actor_name: Any = "",
        subfolder: Optional[str] = None,
    ) -> None:
        nonlocal missing_file_count
        if not raw_url or not str(raw_url).strip():
            return
        if plate_filter_key:
            row_key = _normalize_plate_key(plate_val)
            if plate_filter_key not in row_key:
                return
        real_path = _resolve_safe_upload_path(upload_dir, str(raw_url))
        if real_path is None:
            # Nếu là QR hoặc bản watermark thì lặng lẽ bỏ qua, chỉ đếm thiếu khi trông giống ảnh tài xế
            s_raw = str(raw_url).strip()
            if "gas_station_qr/" not in s_raw and "_zalo_wm." not in s_raw:
                missing_file_count += 1
            return
        if real_path in seen_real_paths:
            return
        seen_real_paths.add(real_path)

        try:
            size_bytes = os.path.getsize(real_path)
        except OSError:
            missing_file_count += 1
            return

        day_str = _coerce_vn_date_str(dt_val)
        plate_seg = _sanitize_segment(plate_val, fallback="khong_bien_so")
        ref_seg = _sanitize_segment(ref_code, fallback="item")
        slot_seg = _sanitize_segment(slot_label, fallback="photo")
        ext = os.path.splitext(real_path)[1].lower() or ".jpg"
        root_folder = subfolder or CATEGORY_FOLDERS.get(cat, "khac")
        base_arc = f"{root_folder}/{day_str}/{plate_seg}_{ref_seg}_{slot_seg}{ext}"
        arcname = _make_unique_arcname(base_arc, used_arcnames)

        entries.append(
            {
                "category": cat,
                "category_label": CATEGORY_LABELS.get(cat, cat),
                "real_path": real_path,
                "arcname": arcname,
                "date": day_str,
                "plate_number": str(plate_val or "").strip(),
                "ref_code": str(ref_code or "").strip(),
                "slot": slot_label,
                "actor": str(actor_name or "").strip(),
                "size_bytes": int(size_bytes),
            }
        )

    def _date_clause(expr: str) -> Tuple[str, List[Any]]:
        clauses: List[str] = []
        params: List[Any] = []
        if start_dt is not None:
            clauses.append(f"{expr} >= %s")
            params.append(start_dt)
        if end_excl_dt is not None:
            clauses.append(f"{expr} < %s")
            params.append(end_excl_dt)
        return (" AND ".join(clauses) if clauses else "TRUE"), params

    # 1. Kiểm tra xe (5 ảnh / chu kỳ tuần)
    if category in ("all", "inspection"):
        where_sql, params = _date_clause("COALESCE(k.completed_at, k.created_at)")
        cur.execute(
            f"""SELECT k.id, k.plate_number, k.check_date,
                       COALESCE(k.completed_at, k.created_at) AS event_at,
                       k.img_front_underbody, k.img_rear_underbody,
                       k.img_left_side, k.img_right_side, k.img_dashboard,
                       COALESCE(u.full_name, u.username, '') AS actor_name
                FROM kiem_tra_dau_ngay k
                LEFT JOIN users u ON u.id = k.driver_id
                WHERE {where_sql}
                ORDER BY COALESCE(k.completed_at, k.created_at) DESC, k.id DESC""",
            tuple(params),
        )
        insp_slots = (
            ("img_front_underbody", "gam_truoc"),
            ("img_rear_underbody", "gam_sau"),
            ("img_left_side", "hong_trai"),
            ("img_right_side", "hong_phai"),
            ("img_dashboard", "taplo_odo"),
        )
        for row in cur.fetchall() or []:
            ev_at = row.get("event_at") or row.get("check_date")
            for col, label in insp_slots:
                _add_entry(
                    cat="inspection",
                    raw_url=row.get(col),
                    dt_val=ev_at,
                    plate_val=row.get("plate_number"),
                    ref_code=f"kt{row.get('id')}",
                    slot_label=label,
                    actor_name=row.get("actor_name"),
                )

    # 2. Đơn hàng (B1-B4, phiếu bơm cũ, báo hỏng/sửa chữa trên đơn)
    if category in ("all", "order"):
        all_order_slots = (
            ("b1", "pump_slip_before_photo_url", "pump_slip_before_time", "b1_vao_nha_may"),
            ("b2", "weigh_slip_photo_url", "weigh_slip_time", "b2_phieu_can"),
            ("b3", "arrival_photo_url", "arrival_photo_time", "b3_den_cong_trinh"),
            ("b4", "delivery_slip_photo_url", "delivery_slip_time", "b4_giao_hang"),
            ("other", "pump_slip_photo_url", "pump_slip_time", "phieu_bom"),
            ("other", "breakdown_photo_url", "created_at", "bao_hong_don"),
            ("other", "repair_photo_url", "created_at", "sua_chua_don"),
        )
        selected_step_set = set(order_steps) if order_steps else None
        order_slots = tuple(
            (col, time_col, label)
            for step_key, col, time_col, label in all_order_slots
            if selected_step_set is None or step_key in selected_step_set
        )
        # Lọc sơ bộ ở SQL theo các cột ảnh khác NULL để giảm dữ liệu đọc
        not_null_cond = " OR ".join(
            f"NULLIF(TRIM(COALESCE(o.{col}, '')), '') IS NOT NULL"
            for col, _, _ in order_slots
        )
        cur.execute(
            f"""SELECT o.id, o.order_code, o.assigned_vehicle_plate, o.created_at,
                       o.pump_slip_before_photo_url, o.pump_slip_before_time,
                       o.weigh_slip_photo_url, o.weigh_slip_time,
                       o.arrival_photo_url, o.arrival_photo_time,
                       o.delivery_slip_photo_url, o.delivery_slip_time,
                       o.pump_slip_photo_url, o.pump_slip_time,
                       o.breakdown_photo_url, o.repair_photo_url,
                       COALESCE(u.full_name, u.username, '') AS actor_name
                FROM orders o
                LEFT JOIN users u ON u.id = o.assigned_driver_id
                WHERE ({not_null_cond})
                ORDER BY o.id DESC"""
        )
        for row in cur.fetchall() or []:
            ord_ref = row.get("order_code") or f"ord{row.get('id')}"
            for col, time_col, label in order_slots:
                raw_url = row.get(col)
                if not raw_url or not str(raw_url).strip():
                    continue
                ev_at = row.get(time_col) or row.get("created_at")
                if start_dt is not None or end_excl_dt is not None:
                    if isinstance(ev_at, datetime):
                        ev_cmp = ev_at if ev_at.tzinfo is not None else ev_at.replace(tzinfo=VN_TZ)
                        if start_dt is not None and ev_cmp < start_dt:
                            continue
                        if end_excl_dt is not None and ev_cmp >= end_excl_dt:
                            continue
                    elif isinstance(ev_at, date):
                        if date_from is not None and ev_at < date_from:
                            continue
                        if date_to is not None and ev_at > date_to:
                            continue
                _add_entry(
                    cat="order",
                    raw_url=raw_url,
                    dt_val=ev_at,
                    plate_val=row.get("assigned_vehicle_plate"),
                    ref_code=ord_ref,
                    slot_label=label,
                    actor_name=row.get("actor_name"),
                )

    # 3. Đề xuất & nghiệm thu đổ dầu (bỏ qua qr_image_url vì là QR cây dầu)
    if category in ("all", "fuel"):
        where_sql, params = _date_clause("COALESCE(f.completed_at, f.requested_at)")
        cur.execute(
            f"""SELECT f.id, f.plate_number, f.driver_name,
                       f.requested_at, f.completed_at,
                       f.before_taplo_photo_url, f.after_taplo_photo_url,
                       f.fuel_receipt_photo_url, f.fuel_tank_photo_url
                FROM fuel_requests f
                WHERE {where_sql}
                  AND (
                      NULLIF(TRIM(COALESCE(f.before_taplo_photo_url, '')), '') IS NOT NULL
                      OR NULLIF(TRIM(COALESCE(f.after_taplo_photo_url, '')), '') IS NOT NULL
                      OR NULLIF(TRIM(COALESCE(f.fuel_receipt_photo_url, '')), '') IS NOT NULL
                      OR NULLIF(TRIM(COALESCE(f.fuel_tank_photo_url, '')), '') IS NOT NULL
                  )
                ORDER BY f.id DESC""",
            tuple(params),
        )
        fuel_slots = (
            ("before_taplo_photo_url", "requested_at", "taplo_truoc"),
            ("after_taplo_photo_url", "completed_at", "taplo_sau"),
            ("fuel_receipt_photo_url", "completed_at", "phieu_dau"),
            ("fuel_tank_photo_url", "completed_at", "binh_dau"),
        )
        for row in cur.fetchall() or []:
            for col, time_col, label in fuel_slots:
                ev_at = row.get(time_col) or row.get("completed_at") or row.get("requested_at")
                _add_entry(
                    cat="fuel",
                    raw_url=row.get(col),
                    dt_val=ev_at,
                    plate_val=row.get("plate_number"),
                    ref_code=f"dau{row.get('id')}",
                    slot_label=label,
                    actor_name=row.get("driver_name"),
                )

    # 4. Báo hỏng đột xuất
    if category in ("all", "breakdown"):
        where_sql, params = _date_clause("b.created_at")
        cur.execute(
            f"""SELECT b.id, b.plate_number, b.img_url, b.created_at,
                       COALESCE(u.full_name, u.username, '') AS actor_name
                FROM bao_hong b
                LEFT JOIN users u ON u.id = b.driver_id
                WHERE {where_sql}
                  AND NULLIF(TRIM(COALESCE(b.img_url, '')), '') IS NOT NULL
                ORDER BY b.id DESC""",
            tuple(params),
        )
        for row in cur.fetchall() or []:
            _add_entry(
                cat="breakdown",
                raw_url=row.get("img_url"),
                dt_val=row.get("created_at"),
                plate_val=row.get("plate_number"),
                ref_code=f"bh{row.get('id')}",
                slot_label="hien_truong",
                actor_name=row.get("actor_name"),
            )

    # 5. Cấp dầu cũ, chứng từ chuyến cũ & ảnh ODO thủ công
    if category in ("all", "other"):
        where_cd, params_cd = _date_clause("c.created_at")
        cur.execute(
            f"""SELECT c.id, c.plate_number, c.img_meter, c.img_receipt, c.created_at,
                       COALESCE(u.full_name, u.username, '') AS actor_name
                FROM cap_dau c
                LEFT JOIN users u ON u.id = c.driver_id
                WHERE {where_cd}
                  AND (
                      NULLIF(TRIM(COALESCE(c.img_meter, '')), '') IS NOT NULL
                      OR NULLIF(TRIM(COALESCE(c.img_receipt, '')), '') IS NOT NULL
                  )
                ORDER BY c.id DESC""",
            tuple(params_cd),
        )
        for row in cur.fetchall() or []:
            _add_entry(
                cat="other",
                raw_url=row.get("img_meter"),
                dt_val=row.get("created_at"),
                plate_val=row.get("plate_number"),
                ref_code=f"cd{row.get('id')}",
                slot_label="dong_ho",
                actor_name=row.get("actor_name"),
                subfolder="cap_dau",
            )
            _add_entry(
                cat="other",
                raw_url=row.get("img_receipt"),
                dt_val=row.get("created_at"),
                plate_val=row.get("plate_number"),
                ref_code=f"cd{row.get('id')}",
                slot_label="hoa_don",
                actor_name=row.get("actor_name"),
                subfolder="cap_dau",
            )

        where_ct, params_ct = _date_clause("ct.created_at")
        cur.execute(
            f"""SELECT ct.id, ct.order_id, ct.doc_type, ct.img_url, ct.created_at
                FROM chung_tu_chuyen ct
                WHERE {where_ct}
                  AND NULLIF(TRIM(COALESCE(ct.img_url, '')), '') IS NOT NULL
                ORDER BY ct.id DESC""",
            tuple(params_ct),
        )
        for row in cur.fetchall() or []:
            _add_entry(
                cat="other",
                raw_url=row.get("img_url"),
                dt_val=row.get("created_at"),
                plate_val=f"ord{row.get('order_id') or 0}",
                ref_code=f"ct{row.get('id')}",
                slot_label=str(row.get("doc_type") or "chung_tu"),
                subfolder="chung_tu_chuyen",
            )

        where_odo, params_odo = _date_clause("h.recorded_at")
        cur.execute(
            f"""SELECT h.id, h.plate_number, h.photo_url, h.extra_photo_url,
                       h.recorded_by, h.recorded_at
                FROM vehicle_odo_history h
                WHERE {where_odo}
                  AND h.source_type = 'manual_odo'
                  AND (
                      NULLIF(TRIM(COALESCE(h.photo_url, '')), '') IS NOT NULL
                      OR NULLIF(TRIM(COALESCE(h.extra_photo_url, '')), '') IS NOT NULL
                  )
                ORDER BY h.id DESC""",
            tuple(params_odo),
        )
        for row in cur.fetchall() or []:
            _add_entry(
                cat="other",
                raw_url=row.get("photo_url"),
                dt_val=row.get("recorded_at"),
                plate_val=row.get("plate_number"),
                ref_code=f"odo{row.get('id')}",
                slot_label="taplo",
                actor_name=row.get("recorded_by"),
                subfolder="odo_thu_cong",
            )
            _add_entry(
                cat="other",
                raw_url=row.get("extra_photo_url"),
                dt_val=row.get("recorded_at"),
                plate_val=row.get("plate_number"),
                ref_code=f"odo{row.get('id')}",
                slot_label="phu",
                actor_name=row.get("recorded_by"),
                subfolder="odo_thu_cong",
            )

    return entries, missing_file_count


def _build_summary_payload(
    entries: List[Dict[str, Any]],
    missing_file_count: int,
    *,
    category: str,
    date_from: Optional[date],
    date_to: Optional[date],
    plate_number: Optional[str],
    order_steps: Optional[Tuple[str, ...]] = None,
) -> Dict[str, Any]:
    by_cat: Dict[str, Dict[str, Any]] = {}
    total_bytes = 0
    for item in entries:
        cat = item["category"]
        sz = int(item["size_bytes"])
        total_bytes += sz
        bucket = by_cat.setdefault(
            cat,
            {
                "category": cat,
                "label": CATEGORY_LABELS.get(cat, cat),
                "count": 0,
                "size_bytes": 0,
            },
        )
        bucket["count"] += 1
        bucket["size_bytes"] += sz

    ordered_cats = [
        by_cat[c] for c in ("inspection", "order", "fuel", "breakdown", "other") if c in by_cat
    ]
    return {
        "total_files": len(entries),
        "total_bytes": total_bytes,
        "missing_file_count": missing_file_count,
        "category": category,
        "date_from": date_from.isoformat() if date_from else None,
        "date_to": date_to.isoformat() if date_to else None,
        "plate_number": (plate_number or "").strip() or None,
        "order_steps": list(order_steps) if order_steps else None,
        "categories": ordered_cats,
    }


def _build_manifest_csv_bytes(entries: List[Dict[str, Any]]) -> bytes:
    buf = io.StringIO()
    writer = csv.writer(buf)
    writer.writerow(
        [
            "Đường dẫn trong ZIP",
            "Phân loại",
            "Ngày (UTC+7)",
            "Biển số",
            "Mã tham chiếu",
            "Vị trí / Bước",
            "Tài xế / Người ghi nhận",
            "Dung lượng (bytes)",
        ]
    )
    for item in entries:
        writer.writerow(
            [
                item["arcname"],
                item["category_label"],
                item["date"],
                item["plate_number"],
                item["ref_code"],
                item["slot"],
                item["actor"],
                item["size_bytes"],
            ]
        )
    return ("\ufeff" + buf.getvalue()).encode("utf-8")


def _cleanup_temp_file(path: str) -> None:
    try:
        if path and os.path.exists(path):
            os.unlink(path)
    except OSError:
        pass


def _build_zip_filename(
    *,
    category: str,
    date_from: Optional[date],
    date_to: Optional[date],
    plate_number: Optional[str],
    order_steps: Optional[Tuple[str, ...]] = None,
) -> str:
    parts = ["Hinh_Anh_Tai_Xe"]
    if category and category != "all":
        parts.append(_sanitize_segment(category))
    if order_steps:
        parts.append(_sanitize_segment("_".join(order_steps)))
    if plate_number and plate_number.strip():
        parts.append(_sanitize_segment(plate_number.strip().upper()))
    if date_from and date_to:
        parts.append(f"{date_from.isoformat()}_den_{date_to.isoformat()}")
    elif date_from:
        parts.append(f"tu_{date_from.isoformat()}")
    elif date_to:
        parts.append(f"den_{date_to.isoformat()}")
    else:
        parts.append(datetime.now(VN_TZ).strftime("%Y%m%d_%H%M"))
    return "_".join(parts) + ".zip"


def register_driver_photos_export_routes(
    app: FastAPI,
    *,
    get_db: Callable[[], Any],
    get_current_user: Callable[..., dict],
    upload_dir: str,
) -> None:
    """Đăng ký API xem thống kê & tải file ZIP hình ảnh tài xế (chỉ admin + manager)."""

    def require_photos_exporter(current_user: dict = Depends(get_current_user)) -> dict:
        username = str(current_user.get("username") or "").strip().lower()
        roles = [str(r or "").strip().lower() for r in (current_user.get("roles") or [])]
        if username != "admin" and not any(r in ("admin", "manager") for r in roles):
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="Chỉ Quản trị viên (admin) và Quản lý (manager) mới có quyền tải hình ảnh tài xế.",
            )
        return current_user

    def _validate_filters(
        category: str,
        date_from: Optional[str],
        date_to: Optional[str],
        order_steps: Optional[str] = None,
    ) -> Tuple[str, Optional[date], Optional[date], Optional[Tuple[str, ...]]]:
        cat_clean = (category or "all").strip().lower()
        if cat_clean not in VALID_CATEGORIES:
            raise HTTPException(
                status_code=400,
                detail=f"Phân loại ảnh không hợp lệ: {category}. Chỉ chấp nhận {', '.join(VALID_CATEGORIES)}.",
            )
        d_from = _parse_iso_date(date_from, "Từ ngày")
        d_to = _parse_iso_date(date_to, "Đến ngày")
        if d_from and d_to and d_from > d_to:
            raise HTTPException(
                status_code=400,
                detail="Khoảng ngày không hợp lệ: Từ ngày phải nhỏ hơn hoặc bằng Đến ngày.",
            )
        parsed_steps = _parse_order_steps(order_steps)
        return cat_clean, d_from, d_to, parsed_steps

    @app.get("/api/v1/driver-photos/export/summary")
    def get_driver_photos_export_summary(
        category: str = Query("all"),
        date_from: Optional[str] = Query(None),
        date_to: Optional[str] = Query(None),
        plate_number: Optional[str] = Query(None),
        order_steps: Optional[str] = Query(None),
        current_user: dict = Depends(require_photos_exporter),
    ):
        cat_clean, d_from, d_to, parsed_steps = _validate_filters(
            category, date_from, date_to, order_steps
        )
        conn = get_db()
        cur = conn.cursor()
        try:
            entries, missing_count = _collect_driver_photo_entries(
                cur,
                upload_dir=upload_dir,
                category=cat_clean,
                date_from=d_from,
                date_to=d_to,
                plate_number=plate_number,
                order_steps=parsed_steps,
            )
            return _build_summary_payload(
                entries,
                missing_count,
                category=cat_clean,
                date_from=d_from,
                date_to=d_to,
                plate_number=plate_number,
                order_steps=parsed_steps,
            )
        finally:
            cur.close()
            conn.close()

    @app.get("/api/v1/driver-photos/export/download")
    def download_driver_photos_zip(
        category: str = Query("all"),
        date_from: Optional[str] = Query(None),
        date_to: Optional[str] = Query(None),
        plate_number: Optional[str] = Query(None),
        order_steps: Optional[str] = Query(None),
        current_user: dict = Depends(require_photos_exporter),
    ):
        cat_clean, d_from, d_to, parsed_steps = _validate_filters(
            category, date_from, date_to, order_steps
        )
        conn = get_db()
        cur = conn.cursor()
        try:
            entries, _missing_count = _collect_driver_photo_entries(
                cur,
                upload_dir=upload_dir,
                category=cat_clean,
                date_from=d_from,
                date_to=d_to,
                plate_number=plate_number,
                order_steps=parsed_steps,
            )
        finally:
            cur.close()
            conn.close()

        if not entries:
            raise HTTPException(
                status_code=404,
                detail="Không tìm thấy hình ảnh nào khớp với bộ lọc đã chọn.",
            )

        zip_filename = _build_zip_filename(
            category=cat_clean,
            date_from=d_from,
            date_to=d_to,
            plate_number=plate_number,
            order_steps=parsed_steps,
        )
        total_raw_bytes = sum(int(e["size_bytes"]) for e in entries)

        tmp_fd, tmp_path = tempfile.mkstemp(prefix="driver_photos_", suffix=".zip")
        os.close(tmp_fd)
        try:
            # Dùng ZIP_STORED vì ảnh JPEG/PNG/WebP đã nén sẵn, giúp đóng gói cực nhanh và nhẹ CPU
            with zipfile.ZipFile(tmp_path, mode="w", compression=zipfile.ZIP_STORED, allowZip64=True) as zf:
                zf.writestr("manifest.csv", _build_manifest_csv_bytes(entries))
                for item in entries:
                    zf.write(item["real_path"], arcname=item["arcname"])
        except Exception as e:
            _cleanup_temp_file(tmp_path)
            raise HTTPException(
                status_code=500,
                detail=f"Không tạo được gói nén hình ảnh: {e}",
            )

        return FileResponse(
            path=tmp_path,
            media_type="application/zip",
            filename=zip_filename,
            headers={
                "X-Photo-Count": str(len(entries)),
                "X-Total-Bytes": str(total_raw_bytes),
                "Cache-Control": "no-store",
            },
            background=BackgroundTask(_cleanup_temp_file, tmp_path),
        )
