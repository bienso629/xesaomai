"""
T7 — Quản trị Lịch sử ODO & Đối chiếu Định mức Vận hành.

Tổng hợp chuỗi lịch sử chỉ số Km (ODO History) từ toàn bộ các nghiệp vụ có chụp
đồng hồ taplo (Kiểm tra 5 ảnh đầu ngày, Giao hàng B1/B3, Đổ dầu trước/sau,
Thay nhớt/Bảo dưỡng định kỳ, Thay lốp, Ghi nhận chuẩn hóa), phát hiện bất thường
(lùi Km, lệch OCR > 20 km), đối chiếu định mức nhiên liệu (L/100km), chu kỳ
bảo dưỡng định kỳ và chu kỳ thay lốp theo từng biển số xe, đồng thời xuất báo
cáo Excel (.xlsx) 2 sheet.
"""

from datetime import datetime, timedelta, timezone
from io import BytesIO
from typing import Any, Callable, Dict, List, Optional, Tuple

from fastapi import Depends, HTTPException, Query
from fastapi.responses import Response
from pydantic import BaseModel

VN_TZ = timezone(timedelta(hours=7))

DEFAULT_FUEL_NORM_L_PER_100KM = 32.0
DEFAULT_OIL_CHANGE_CYCLE_KM = 10000.0
DEFAULT_TIRE_CHANGE_CYCLE_KM = 60000.0
DEFAULT_NORM_PLATE_KEY = "__DEFAULT__"

ODO_SOURCE_LABELS: Dict[str, str] = {
    "inspection": "Kiểm tra xe tuần (8 ảnh Thứ Bảy)",
    "order_pump_slip_before": "Giao hàng - B1. Vào nhà máy",
    "order_arrival_photo": "Giao hàng - B3. Đến công trình",
    "fuel_before": "Đổ dầu - Trước khi đổ",
    "fuel_after": "Đổ dầu - Sau khi đổ",
    "maintenance_before": "Thay nhớt / Bảo dưỡng - Đề xuất",
    "maintenance_after": "Thay nhớt / Bảo dưỡng - Nghiệm thu",
    "tire_before": "Thay lốp - Đề xuất",
    "tire_after": "Thay lốp - Nghiệm thu",
    "manual_odo": "Ghi nhận ODO chuẩn hóa",
}

ODO_SOURCE_FILTER_GROUPS: Dict[str, List[str]] = {
    "inspection": ["inspection"],
    "delivery": ["order_pump_slip_before", "order_arrival_photo"],
    "order_pump_slip_before": ["order_pump_slip_before"],
    "order_arrival_photo": ["order_arrival_photo"],
    "fuel": ["fuel_before", "fuel_after"],
    "fuel_before": ["fuel_before"],
    "fuel_after": ["fuel_after"],
    "maintenance": ["maintenance_before", "maintenance_after"],
    "tire": ["tire_before", "tire_after"],
    "manual_odo": ["manual_odo"],
}

ODO_HISTORY_EXTRA_DDL: List[str] = [
    """CREATE TABLE IF NOT EXISTS vehicle_odo_history (
        id SERIAL PRIMARY KEY,
        plate_number VARCHAR(50) NOT NULL,
        source_type VARCHAR(50) NOT NULL,
        source_id INT,
        order_code VARCHAR(100),
        odo_km DOUBLE PRECISION NOT NULL,
        photo_url TEXT,
        recorded_by VARCHAR(150),
        note TEXT,
        recorded_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
    )""",
    "CREATE INDEX IF NOT EXISTS ix_vehicle_odo_history_plate_time ON vehicle_odo_history(plate_number, recorded_at DESC)",
    "ALTER TABLE vehicle_odo_history ADD COLUMN IF NOT EXISTS km_ocr DOUBLE PRECISION",
    "ALTER TABLE vehicle_odo_history ADD COLUMN IF NOT EXISTS liters_filled DOUBLE PRECISION",
    "ALTER TABLE vehicle_odo_history ADD COLUMN IF NOT EXISTS extra_photo_url TEXT",
    "ALTER TABLE vehicle_odo_history ADD COLUMN IF NOT EXISTS anomaly_flag BOOLEAN DEFAULT FALSE",
    "ALTER TABLE vehicle_odo_history ADD COLUMN IF NOT EXISTS anomaly_note TEXT",
    """CREATE TABLE IF NOT EXISTS vehicle_operational_norms (
        plate_number VARCHAR(50) PRIMARY KEY,
        fuel_norm_l_per_100km DOUBLE PRECISION NOT NULL DEFAULT 32.0,
        oil_change_cycle_km DOUBLE PRECISION NOT NULL DEFAULT 10000.0,
        tire_change_cycle_km DOUBLE PRECISION NOT NULL DEFAULT 60000.0,
        last_oil_change_km DOUBLE PRECISION,
        last_oil_change_at TIMESTAMP WITH TIME ZONE,
        last_tire_change_km DOUBLE PRECISION,
        last_tire_change_at TIMESTAMP WITH TIME ZONE,
        note TEXT,
        updated_by VARCHAR(150),
        updated_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
    )""",
]


class VehicleOperationalNormUpdate(BaseModel):
    fuel_norm_l_per_100km: Optional[float] = None
    oil_change_cycle_km: Optional[float] = None
    tire_change_cycle_km: Optional[float] = None
    last_oil_change_km: Optional[float] = None
    last_tire_change_km: Optional[float] = None
    note: Optional[str] = None


class ManualOdoRecordCreate(BaseModel):
    plate_number: str
    source_type: str = "manual_odo"
    odo_km: float
    km_ocr: Optional[float] = None
    liters_filled: Optional[float] = None
    order_code: Optional[str] = None
    photo_url: Optional[str] = None
    note: Optional[str] = None
    recorded_at: Optional[str] = None


class OdoExportExcelRequest(BaseModel):
    plate_number: Optional[str] = None
    source_type: Optional[str] = None
    date_from: Optional[str] = None
    date_to: Optional[str] = None
    search: Optional[str] = None
    only_anomaly: bool = False


class OdoReocrRequest(BaseModel):
    history_id: Optional[int] = None
    source_type: str
    source_id: Optional[int] = None
    plate_number: str
    photo_url: Optional[str] = None
    order_code: Optional[str] = None
    recorded_at: Optional[str] = None
    recorded_by: Optional[str] = None
    note: Optional[str] = None
    extra_photo_url: Optional[str] = None
    liters_filled: Optional[float] = None
    overwrite_confirmed: bool = False
    apply_odo_km: Optional[float] = None


def ensure_odo_history_tables(get_db: Callable[[], Any]) -> None:
    try:
        conn = get_db()
    except Exception as e:
        print(f"[odo_history] Không kết nối được DB để tạo bảng ODO/Định mức: {e}")
        return
    cur = conn.cursor()
    for ddl in ODO_HISTORY_EXTRA_DDL:
        try:
            cur.execute(ddl)
            conn.commit()
        except Exception as e:
            conn.rollback()
            print(f"[odo_history] Lỗi chạy DDL ({ddl[:60]}...): {e}")
    cur.close()
    conn.close()


def _safe_float(val: Any) -> Optional[float]:
    if val is None or val == "":
        return None
    try:
        f = float(val)
        return f if f == f else None
    except Exception:
        return None


def _parse_dt(val: Any) -> Optional[datetime]:
    if val is None:
        return None
    if isinstance(val, datetime):
        return val if val.tzinfo is not None else val.replace(tzinfo=timezone.utc)
    s = str(val).strip()
    if not s:
        return None
    try:
        if s.endswith("Z"):
            s = s[:-1] + "+00:00"
        dt = datetime.fromisoformat(s)
        return dt if dt.tzinfo is not None else dt.replace(tzinfo=VN_TZ)
    except Exception:
        try:
            dt = datetime.strptime(s[:10], "%Y-%m-%d").replace(tzinfo=VN_TZ)
            return dt
        except Exception:
            return None


def _iso_dt(dt: Optional[datetime]) -> Optional[str]:
    if dt is None:
        return None
    return dt.astimezone(VN_TZ).isoformat()


def _fmt_vn_dt(val: Any) -> str:
    dt = _parse_dt(val)
    if dt is None:
        return ""
    return dt.astimezone(VN_TZ).strftime("%d/%m/%Y %H:%M")


def _source_label(source_type: str) -> str:
    st = (source_type or "").strip().lower()
    return ODO_SOURCE_LABELS.get(st, st or "Khác")


def _normalize_plate(plate: Any) -> str:
    return str(plate or "").strip().upper()


def compute_odo_chain_and_norms(
    *,
    raw_records: List[Dict[str, Any]],
    vehicles: List[Dict[str, Any]],
    norms_by_plate: Dict[str, Dict[str, Any]],
    plate_filter: Optional[str] = None,
    source_type_filter: Optional[str] = None,
    date_from: Optional[str] = None,
    date_to: Optional[str] = None,
    search: Optional[str] = None,
    only_anomaly: bool = False,
) -> Dict[str, Any]:
    """
    Hàm thuần tính toán:
    1. Chuẩn hóa & sắp xếp chuỗi ODO theo từng biển số xe (tăng dần thời gian) để
       tính `prev_odo_km`, `delta_km`, phát hiện lùi Km (`delta_km < 0`) và lệch
       Km xác nhận vs Km OCR (`abs(odo_km - km_ocr) > 20`).
    2. Lọc chuỗi hiển thị theo Biển số xe, Loại nghiệp vụ, Thời gian, Từ khóa, Cờ bất thường.
    3. Tổng hợp bảng Đối chiếu Định mức Vận hành theo từng xe:
       - Tiêu hao nhiên liệu thực tế (L/100km) vs Định mức chuẩn
       - Chu kỳ Thay nhớt / Bảo dưỡng định kỳ (mốc gần nhất -> mốc tiếp theo, còn lại Km)
       - Chu kỳ Thay lốp (mốc gần nhất -> mốc đủ định mức thay tiếp theo, còn lại Km)
    """
    vehicle_map: Dict[str, Dict[str, Any]] = {}
    for v in vehicles:
        p = _normalize_plate(v.get("plate_number"))
        if p:
            vehicle_map[p] = v

    default_norm = norms_by_plate.get(DEFAULT_NORM_PLATE_KEY) or {}
    default_fuel_norm = _safe_float(default_norm.get("fuel_norm_l_per_100km")) or DEFAULT_FUEL_NORM_L_PER_100KM
    default_oil_cycle = _safe_float(default_norm.get("oil_change_cycle_km")) or DEFAULT_OIL_CHANGE_CYCLE_KM
    default_tire_cycle = _safe_float(default_norm.get("tire_change_cycle_km")) or DEFAULT_TIRE_CHANGE_CYCLE_KM

    # Nhóm bản ghi hợp lệ theo biển số (giữ cả bản ghi có số Km > 0 HOẶC có ảnh chụp Taplo)
    by_plate: Dict[str, List[Dict[str, Any]]] = {}
    for idx, rec in enumerate(raw_records):
        plate = _normalize_plate(rec.get("plate_number"))
        odo_val = _safe_float(rec.get("odo_km"))
        photo_url = (rec.get("photo_url") or "").strip() or None
        has_valid_odo = odo_val is not None and odo_val > 0
        if not plate or (not has_valid_odo and not photo_url):
            continue
        km_ocr = _safe_float(rec.get("km_ocr"))
        liters = _safe_float(rec.get("liters_filled"))
        dt = _parse_dt(rec.get("recorded_at"))
        st = str(rec.get("source_type") or "manual_odo").strip().lower()
        vinfo = vehicle_map.get(plate) or {}

        item = {
            "uid": str(rec.get("uid") or f"{st}:{rec.get('source_id') or rec.get('id') or idx}"),
            "id": rec.get("id"),
            "plate_number": plate,
            "vehicle_type": (rec.get("vehicle_type") or vinfo.get("vehicle_type") or "").strip(),
            "driver_name": (rec.get("driver_name") or rec.get("recorded_by") or vinfo.get("driver_name") or "").strip(),
            "source_type": st,
            "source_label": _source_label(st),
            "source_id": rec.get("source_id"),
            "order_code": (rec.get("order_code") or "").strip() or None,
            "odo_km": round(odo_val, 2) if has_valid_odo else None,
            "km_ocr": round(km_ocr, 2) if (km_ocr is not None and km_ocr > 0) else None,
            "km_diff_ocr": (
                round(odo_val - km_ocr, 2)
                if (has_valid_odo and km_ocr is not None and km_ocr > 0)
                else None
            ),
            "liters_filled": round(liters, 2) if (liters is not None and liters > 0) else None,
            "photo_url": photo_url,
            "extra_photo_url": (rec.get("extra_photo_url") or "").strip() or None,
            "recorded_by": (rec.get("recorded_by") or "").strip() or None,
            "recorded_at": _iso_dt(dt),
            "_dt": dt,
            "note": (rec.get("note") or "").strip() or None,
            "anomaly_flag": bool(rec.get("anomaly_flag")),
            "anomaly_note": (rec.get("anomaly_note") or "").strip() or None,
        }
        by_plate.setdefault(plate, []).append(item)

    enriched_all: List[Dict[str, Any]] = []
    for plate, items in by_plate.items():
        items.sort(
            key=lambda x: (
                x["_dt"] or datetime(1970, 1, 1, tzinfo=timezone.utc),
                x.get("id") or 0,
                x.get("source_id") or 0,
            )
        )
        prev_odo: Optional[float] = None
        for item in items:
            odo_val = item["odo_km"]
            delta: Optional[float] = None
            reasons: List[str] = []
            if item["anomaly_note"]:
                reasons.append(item["anomaly_note"])

            if odo_val is not None and prev_odo is not None:
                delta = round(odo_val - prev_odo, 2)
                if delta < 0:
                    item["anomaly_flag"] = True
                    reasons.append(
                        f"Chỉ số ODO lùi {abs(delta):g} km so với mốc liền trước ({prev_odo:g} km)"
                    )

            km_ocr = item["km_ocr"]
            if odo_val is not None and km_ocr is not None and abs(odo_val - km_ocr) > 20:
                item["anomaly_flag"] = True
                reasons.append(
                    f"Km xác nhận ({odo_val:g} km) lệch Km AI OCR ({km_ocr:g} km) hơn 20 km"
                )

            item["prev_odo_km"] = prev_odo if odo_val is not None else None
            item["delta_km"] = delta
            item["anomaly_note"] = " | ".join(dict.fromkeys(reasons)) if reasons else None
            if odo_val is not None:
                prev_odo = odo_val
            enriched_all.append(item)

        next_odo: Optional[float] = None
        for item in reversed(items):
            odo_val = item["odo_km"]
            item["next_odo_km"] = next_odo if odo_val is not None else None
            if odo_val is not None:
                next_odo = odo_val

    # Bộ lọc thời gian
    dt_from: Optional[datetime] = None
    dt_to: Optional[datetime] = None
    if date_from and str(date_from).strip():
        parsed = _parse_dt(str(date_from).strip()[:10])
        if parsed is not None:
            dt_from = parsed.astimezone(VN_TZ).replace(hour=0, minute=0, second=0, microsecond=0)
    if date_to and str(date_to).strip():
        parsed = _parse_dt(str(date_to).strip()[:10])
        if parsed is not None:
            dt_to = parsed.astimezone(VN_TZ).replace(hour=23, minute=59, second=59, microsecond=999999)

    plate_q = _normalize_plate(plate_filter) if plate_filter and str(plate_filter).strip().upper() != "ALL" else ""
    st_q = str(source_type_filter or "").strip().lower()
    allowed_sources: Optional[set] = None
    if st_q and st_q != "all":
        allowed_sources = set(ODO_SOURCE_FILTER_GROUPS.get(st_q, [st_q]))
    search_q = str(search or "").strip().lower()

    filtered: List[Dict[str, Any]] = []
    for item in enriched_all:
        if plate_q and item["plate_number"] != plate_q:
            continue
        if allowed_sources is not None and item["source_type"] not in allowed_sources:
            continue
        item_dt = item["_dt"]
        if dt_from is not None:
            if item_dt is None or item_dt.astimezone(VN_TZ) < dt_from:
                continue
        if dt_to is not None:
            if item_dt is None or item_dt.astimezone(VN_TZ) > dt_to:
                continue
        if only_anomaly and not item["anomaly_flag"]:
            continue
        if search_q:
            hay = " ".join(
                str(x or "").lower()
                for x in [
                    item["plate_number"],
                    item["vehicle_type"],
                    item["driver_name"],
                    item["source_label"],
                    item["order_code"],
                    item["recorded_by"],
                    item["note"],
                    item["anomaly_note"],
                    item["odo_km"],
                ]
            )
            if search_q not in hay:
                continue
        filtered.append(item)

    # Sắp xếp mới nhất lên đầu cho bảng tra cứu
    filtered.sort(
        key=lambda x: (
            x["_dt"] or datetime(1970, 1, 1, tzinfo=timezone.utc),
            x.get("id") or 0,
            x.get("source_id") or 0,
        ),
        reverse=True,
    )

    # Tập biển số cần đưa vào bảng Đối chiếu định mức
    target_plates = set(by_plate.keys()) | set(vehicle_map.keys())
    if plate_q:
        target_plates = {p for p in target_plates if p == plate_q} or {plate_q}

    vehicle_norms: List[Dict[str, Any]] = []
    for plate in sorted(target_plates):
        full_chain = by_plate.get(plate, [])
        # Lọc chuỗi theo khoảng ngày để tính định mức nhiên liệu trong kỳ (nếu có chọn ngày)
        period_chain = [
            it
            for it in full_chain
            if (dt_from is None or (it["_dt"] is not None and it["_dt"].astimezone(VN_TZ) >= dt_from))
            and (dt_to is None or (it["_dt"] is not None and it["_dt"].astimezone(VN_TZ) <= dt_to))
        ]
        vinfo = vehicle_map.get(plate) or {}
        norm_cfg = norms_by_plate.get(plate) or {}

        fuel_norm = _safe_float(norm_cfg.get("fuel_norm_l_per_100km")) or default_fuel_norm
        oil_cycle = _safe_float(norm_cfg.get("oil_change_cycle_km")) or default_oil_cycle
        tire_cycle = _safe_float(norm_cfg.get("tire_change_cycle_km")) or default_tire_cycle

        full_odo_chain = [it for it in full_chain if it.get("odo_km") is not None]
        period_odo_chain = [it for it in period_chain if it.get("odo_km") is not None]
        latest_rec = full_odo_chain[-1] if full_odo_chain else None
        latest_odo = latest_rec["odo_km"] if latest_rec else None
        latest_at = latest_rec["recorded_at"] if latest_rec else None

        first_period_odo = period_odo_chain[0]["odo_km"] if period_odo_chain else None
        last_period_odo = period_odo_chain[-1]["odo_km"] if period_odo_chain else None
        total_distance_km = (
            round(max(0.0, last_period_odo - first_period_odo), 2)
            if (first_period_odo is not None and last_period_odo is not None and len(period_odo_chain) >= 2)
            else 0.0
        )

        # Tổng lít nhiên liệu trong kỳ & tính L/100km
        fuel_events = [
            it for it in period_chain if it.get("liters_filled") and float(it["liters_filled"]) > 0
        ]
        total_liters = round(sum(float(it["liters_filled"]) for it in fuel_events), 2)
        fuel_distance_km = total_distance_km
        actual_l_per_100km: Optional[float] = None
        fuel_diff_l_per_100km: Optional[float] = None
        fuel_status = "no_data"
        if total_liters > 0 and fuel_distance_km > 0:
            actual_l_per_100km = round((total_liters / fuel_distance_km) * 100.0, 2)
            fuel_diff_l_per_100km = round(actual_l_per_100km - fuel_norm, 2)
            if actual_l_per_100km > fuel_norm * 1.10:
                fuel_status = "over_norm"
            elif actual_l_per_100km > fuel_norm * 1.05:
                fuel_status = "warning"
            else:
                fuel_status = "ok"

        # Mốc thay nhớt / bảo dưỡng gần nhất (ưu tiên sự kiện mới nhất giữa lịch sử và cấu hình)
        oil_events = [
            it
            for it in full_odo_chain
            if it["source_type"] in ("maintenance_after", "maintenance_before")
        ]
        hist_oil_km = oil_events[-1]["odo_km"] if oil_events else None
        hist_oil_at = oil_events[-1]["recorded_at"] if oil_events else None
        cfg_oil_km = _safe_float(norm_cfg.get("last_oil_change_km"))
        cfg_oil_at = _iso_dt(_parse_dt(norm_cfg.get("last_oil_change_at")))
        if hist_oil_km is not None and cfg_oil_km is not None:
            if hist_oil_km >= cfg_oil_km:
                last_oil_km, last_oil_at = hist_oil_km, hist_oil_at
            else:
                last_oil_km, last_oil_at = cfg_oil_km, cfg_oil_at
        elif hist_oil_km is not None:
            last_oil_km, last_oil_at = hist_oil_km, hist_oil_at
        else:
            last_oil_km, last_oil_at = cfg_oil_km, cfg_oil_at

        km_since_oil: Optional[float] = None
        km_to_next_oil: Optional[float] = None
        next_oil_km: Optional[float] = None
        oil_progress_pct: Optional[float] = None
        oil_status = "unset"
        if last_oil_km is not None:
            next_oil_km = round(last_oil_km + oil_cycle, 2)
            if latest_odo is not None:
                km_since_oil = round(max(0.0, latest_odo - last_oil_km), 2)
                km_to_next_oil = round(next_oil_km - latest_odo, 2)
                oil_progress_pct = round(min(150.0, (km_since_oil / oil_cycle) * 100.0), 1) if oil_cycle > 0 else 0.0
                if km_to_next_oil <= 0:
                    oil_status = "overdue"
                elif km_to_next_oil <= min(1000.0, oil_cycle * 0.15):
                    oil_status = "due_soon"
                else:
                    oil_status = "ok"

        # Mốc thay lốp gần nhất (khớp ví dụ PDF: 5.112 km + chu kỳ -> mốc thay tiếp theo)
        tire_events = [
            it for it in full_odo_chain if it["source_type"] in ("tire_after", "tire_before")
        ]
        hist_tire_km = tire_events[-1]["odo_km"] if tire_events else None
        hist_tire_at = tire_events[-1]["recorded_at"] if tire_events else None
        cfg_tire_km = _safe_float(norm_cfg.get("last_tire_change_km"))
        cfg_tire_at = _iso_dt(_parse_dt(norm_cfg.get("last_tire_change_at")))
        if hist_tire_km is not None and cfg_tire_km is not None:
            if hist_tire_km >= cfg_tire_km:
                last_tire_km, last_tire_at = hist_tire_km, hist_tire_at
            else:
                last_tire_km, last_tire_at = cfg_tire_km, cfg_tire_at
        elif hist_tire_km is not None:
            last_tire_km, last_tire_at = hist_tire_km, hist_tire_at
        else:
            last_tire_km, last_tire_at = cfg_tire_km, cfg_tire_at

        km_since_tire: Optional[float] = None
        km_to_next_tire: Optional[float] = None
        next_tire_km: Optional[float] = None
        tire_progress_pct: Optional[float] = None
        tire_status = "unset"
        if last_tire_km is not None:
            next_tire_km = round(last_tire_km + tire_cycle, 2)
            if latest_odo is not None:
                km_since_tire = round(max(0.0, latest_odo - last_tire_km), 2)
                km_to_next_tire = round(next_tire_km - latest_odo, 2)
                tire_progress_pct = round(min(150.0, (km_since_tire / tire_cycle) * 100.0), 1) if tire_cycle > 0 else 0.0
                if km_to_next_tire <= 0:
                    tire_status = "overdue"
                elif km_to_next_tire <= min(2000.0, tire_cycle * 0.15):
                    tire_status = "due_soon"
                else:
                    tire_status = "ok"

        anomaly_cnt = sum(1 for it in period_chain if it["anomaly_flag"])
        if search_q:
            hay = " ".join(
                str(x or "").lower()
                for x in [
                    plate,
                    vinfo.get("vehicle_type"),
                    vinfo.get("driver_name"),
                    norm_cfg.get("note"),
                ]
            )
            if search_q not in hay and not any(it["plate_number"] == plate for it in filtered):
                continue

        vehicle_norms.append(
            {
                "plate_number": plate,
                "vehicle_type": (vinfo.get("vehicle_type") or "").strip(),
                "driver_name": (vinfo.get("driver_name") or "").strip(),
                "record_count": len(period_chain),
                "total_record_count": len(full_chain),
                "anomaly_count": anomaly_cnt,
                "latest_odo_km": latest_odo,
                "latest_recorded_at": latest_at,
                "first_odo_km": first_period_odo,
                "total_distance_km": total_distance_km,
                "total_liters_filled": total_liters,
                "fuel_norm_l_per_100km": fuel_norm,
                "actual_l_per_100km": actual_l_per_100km,
                "fuel_diff_l_per_100km": fuel_diff_l_per_100km,
                "fuel_status": fuel_status,
                "oil_change_cycle_km": oil_cycle,
                "last_oil_change_km": last_oil_km,
                "last_oil_change_at": last_oil_at,
                "next_oil_change_km": next_oil_km,
                "km_since_oil_change": km_since_oil,
                "km_to_next_oil_change": km_to_next_oil,
                "oil_progress_pct": oil_progress_pct,
                "oil_status": oil_status,
                "tire_change_cycle_km": tire_cycle,
                "last_tire_change_km": last_tire_km,
                "last_tire_change_at": last_tire_at,
                "next_tire_change_km": next_tire_km,
                "km_since_tire_change": km_since_tire,
                "km_to_next_tire_change": km_to_next_tire,
                "tire_progress_pct": tire_progress_pct,
                "tire_status": tire_status,
                "norm_note": (norm_cfg.get("note") or "").strip() or None,
                "norm_updated_by": (norm_cfg.get("updated_by") or "").strip() or None,
                "norm_updated_at": _iso_dt(_parse_dt(norm_cfg.get("updated_at"))),
            }
        )

    # Sắp xếp bảng định mức: xe có cảnh báo / có dữ liệu ODO lên trước
    def _norm_sort_key(row: Dict[str, Any]) -> Tuple[int, int, str]:
        has_alert = (
            row["fuel_status"] in ("over_norm", "warning")
            or row["oil_status"] in ("overdue", "due_soon")
            or row["tire_status"] in ("overdue", "due_soon")
            or row["anomaly_count"] > 0
        )
        has_odo = row["latest_odo_km"] is not None
        return (0 if has_alert else 1, 0 if has_odo else 1, row["plate_number"])

    vehicle_norms.sort(key=_norm_sort_key)

    # Dọn field nội bộ `_dt` trước khi trả JSON
    clean_items = []
    for it in filtered:
        c = dict(it)
        c.pop("_dt", None)
        clean_items.append(c)

    summary = {
        "total_records": len(clean_items),
        "vehicle_count": len({it["plate_number"] for it in clean_items}),
        "total_fleet_vehicles": len(vehicle_norms),
        "anomaly_count": sum(1 for it in clean_items if it["anomaly_flag"]),
        "total_distance_km": round(sum(v["total_distance_km"] for v in vehicle_norms), 2),
        "total_liters_filled": round(sum(v["total_liters_filled"] for v in vehicle_norms), 2),
        "over_fuel_norm_count": sum(1 for v in vehicle_norms if v["fuel_status"] in ("over_norm", "warning")),
        "overdue_oil_count": sum(1 for v in vehicle_norms if v["oil_status"] in ("overdue", "due_soon")),
        "overdue_tire_count": sum(1 for v in vehicle_norms if v["tire_status"] in ("overdue", "due_soon")),
    }

    plates = sorted(set(vehicle_map.keys()) | set(by_plate.keys()))
    source_types = [
        {"code": "ALL", "label": "Tất cả nghiệp vụ"},
        {"code": "inspection", "label": ODO_SOURCE_LABELS["inspection"]},
        {"code": "order_pump_slip_before", "label": ODO_SOURCE_LABELS["order_pump_slip_before"]},
        {"code": "order_arrival_photo", "label": ODO_SOURCE_LABELS["order_arrival_photo"]},
        {"code": "fuel_before", "label": ODO_SOURCE_LABELS["fuel_before"]},
        {"code": "fuel_after", "label": ODO_SOURCE_LABELS["fuel_after"]},
        {"code": "maintenance", "label": "Thay nhớt / Bảo dưỡng định kỳ"},
        {"code": "tire", "label": "Thay lốp"},
        {"code": "manual_odo", "label": ODO_SOURCE_LABELS["manual_odo"]},
    ]

    return {
        "items": clean_items,
        "summary": summary,
        "vehicle_norms": vehicle_norms,
        "plates": plates,
        "source_types": source_types,
    }


def _fetch_unified_odo_raw_records(cur) -> Tuple[List[Dict[str, Any]], List[Dict[str, Any]], Dict[str, Dict[str, Any]]]:
    """
    Gom dữ liệu ODO đồng nhất từ:
    1) vehicle_odo_history (nguồn chuẩn hóa chính)
    2) kiem_tra_dau_ngay (bổ sung lịch sử 5 ảnh cũ chưa ghi sang vehicle_odo_history)
    3) fuel_requests (bổ sung lịch sử trước/sau đổ dầu cũ + gắn số lít & phiếu dầu)
    4) orders (bổ sung lịch sử B1/B3 cũ chưa ghi sang vehicle_odo_history)
    """
    cur.execute(
        """
        SELECT v.plate_number,
               v.vehicle_type,
               COALESCE(u.full_name, u.username, v.gps_driver_name) AS driver_name
        FROM vehicles v
        LEFT JOIN users u ON v.default_driver_id = u.id
        ORDER BY v.plate_number ASC
        """
    )
    vehicles = [dict(r) for r in cur.fetchall()]

    norms_by_plate: Dict[str, Dict[str, Any]] = {}
    try:
        cur.execute("SELECT * FROM vehicle_operational_norms")
        for r in cur.fetchall():
            d = dict(r)
            key = _normalize_plate(d.get("plate_number"))
            if key:
                norms_by_plate[key] = d
    except Exception:
        pass

    records: List[Dict[str, Any]] = []
    seen_keys = set()

    # 1. Bảng chuẩn hóa vehicle_odo_history
    try:
        cur.execute(
            """
            SELECT id, plate_number, source_type, source_id, order_code,
                   odo_km, km_ocr, liters_filled, photo_url, extra_photo_url,
                   recorded_by, note, anomaly_flag, anomaly_note, recorded_at
            FROM vehicle_odo_history
            ORDER BY recorded_at ASC, id ASC
            """
        )
        for r in cur.fetchall():
            d = dict(r)
            st = str(d.get("source_type") or "manual_odo").strip().lower()
            sid = d.get("source_id")
            if sid is not None:
                seen_keys.add((st, int(sid)))
            d["uid"] = f"hist:{d['id']}"
            records.append(d)
    except Exception as e:
        print(f"[odo_history] Lỗi đọc vehicle_odo_history: {e}")

    # 2. Kiểm tra xe tuần (8 ảnh Thứ Bảy) — backfill bản ghi lịch sử chưa có trong vehicle_odo_history
    try:
        cur.execute(
            """
            SELECT k.id, k.plate_number, k.km_confirmed, k.km_ocr,
                   k.img_dashboard, k.flag_deviation_km, k.flag_reason,
                   COALESCE(k.completed_at, k.created_at) AS recorded_at,
                   COALESCE(u.full_name, u.username) AS driver_name
            FROM kiem_tra_dau_ngay k
            LEFT JOIN users u ON k.driver_id = u.id
            WHERE COALESCE(k.km_confirmed, k.km_ocr, 0) > 0
               OR (k.img_dashboard IS NOT NULL AND TRIM(k.img_dashboard) <> '')
            ORDER BY COALESCE(k.completed_at, k.created_at) ASC, k.id ASC
            """
        )
        for r in cur.fetchall():
            d = dict(r)
            if ("inspection", int(d["id"])) in seen_keys:
                continue
            odo_val = _safe_float(d.get("km_confirmed")) or _safe_float(d.get("km_ocr"))
            photo = (d.get("img_dashboard") or "").strip() or None
            if (not odo_val or odo_val <= 0) and not photo:
                continue
            records.append(
                {
                    "uid": f"inspection:{d['id']}",
                    "id": None,
                    "plate_number": d.get("plate_number"),
                    "source_type": "inspection",
                    "source_id": int(d["id"]),
                    "order_code": None,
                    "odo_km": odo_val if (odo_val and odo_val > 0) else None,
                    "km_ocr": _safe_float(d.get("km_ocr")),
                    "liters_filled": None,
                    "photo_url": photo,
                    "extra_photo_url": None,
                    "recorded_by": d.get("driver_name"),
                    "driver_name": d.get("driver_name"),
                    "note": "Kiểm tra xe tuần (8 ảnh Thứ Bảy)",
                    "anomaly_flag": bool(d.get("flag_deviation_km")),
                    "anomaly_note": d.get("flag_reason"),
                    "recorded_at": d.get("recorded_at"),
                }
            )
            seen_keys.add(("inspection", int(d["id"])))
    except Exception as e:
        print(f"[odo_history] Lỗi đọc kiem_tra_dau_ngay: {e}")

    # 3. Đề xuất & Nghiệm thu đổ dầu (trước đổ & sau đổ)
    try:
        cur.execute(
            """
            SELECT fr.id, fr.plate_number, fr.order_code,
                   COALESCE(u.full_name, fr.driver_name, u.username) AS driver_name,
                   fr.gas_station_name,
                   fr.before_odo_km, fr.ai_before_odo_km, fr.before_taplo_photo_url,
                   fr.request_note, fr.requested_at,
                   fr.after_odo_km, fr.ai_after_odo_km, fr.after_taplo_photo_url,
                   fr.fuel_receipt_photo_url, fr.liters_filled, fr.ai_liters_filled,
                   fr.completion_note, fr.completed_at,
                   fr.ai_anomaly_flag, fr.ai_anomaly_note
            FROM fuel_requests fr
            LEFT JOIN users u ON fr.driver_id = u.id
            ORDER BY fr.requested_at ASC, fr.id ASC
            """
        )
        for r in cur.fetchall():
            d = dict(r)
            fid = int(d["id"])
            station = (d.get("gas_station_name") or "").strip()
            before_odo = _safe_float(d.get("before_odo_km")) or _safe_float(d.get("ai_before_odo_km"))
            before_photo = (d.get("before_taplo_photo_url") or "").strip() or None
            if ((before_odo and before_odo > 0) or before_photo) and ("fuel_before", fid) not in seen_keys:
                note_parts = [f"Đề xuất đổ dầu #{fid}"]
                if station:
                    note_parts.append(f"Cây dầu: {station}")
                if (d.get("request_note") or "").strip():
                    note_parts.append(str(d.get("request_note")).strip())
                records.append(
                    {
                        "uid": f"fuel_before:{fid}",
                        "id": None,
                        "plate_number": d.get("plate_number"),
                        "source_type": "fuel_before",
                        "source_id": fid,
                        "order_code": d.get("order_code"),
                        "odo_km": before_odo if (before_odo and before_odo > 0) else None,
                        "km_ocr": _safe_float(d.get("ai_before_odo_km")),
                        "liters_filled": None,
                        "photo_url": before_photo,
                        "extra_photo_url": None,
                        "recorded_by": d.get("driver_name"),
                        "driver_name": d.get("driver_name"),
                        "note": " | ".join(note_parts),
                        "anomaly_flag": bool(d.get("ai_anomaly_flag")),
                        "anomaly_note": d.get("ai_anomaly_note"),
                        "recorded_at": d.get("requested_at"),
                    }
                )
                seen_keys.add(("fuel_before", fid))

            after_odo = _safe_float(d.get("after_odo_km")) or _safe_float(d.get("ai_after_odo_km"))
            after_photo = (d.get("after_taplo_photo_url") or "").strip() or None
            liters = _safe_float(d.get("liters_filled")) or _safe_float(d.get("ai_liters_filled"))
            if ((after_odo and after_odo > 0) or after_photo) and ("fuel_after", fid) not in seen_keys:
                note_parts = [f"Nghiệm thu đổ dầu #{fid}"]
                if station:
                    note_parts.append(f"Cây dầu: {station}")
                if liters:
                    note_parts.append(f"{liters:g} lít")
                if (d.get("completion_note") or "").strip():
                    note_parts.append(str(d.get("completion_note")).strip())
                records.append(
                    {
                        "uid": f"fuel_after:{fid}",
                        "id": None,
                        "plate_number": d.get("plate_number"),
                        "source_type": "fuel_after",
                        "source_id": fid,
                        "order_code": d.get("order_code"),
                        "odo_km": after_odo if (after_odo and after_odo > 0) else None,
                        "km_ocr": _safe_float(d.get("ai_after_odo_km")),
                        "liters_filled": liters,
                        "photo_url": after_photo,
                        "extra_photo_url": d.get("fuel_receipt_photo_url"),
                        "recorded_by": d.get("driver_name"),
                        "driver_name": d.get("driver_name"),
                        "note": " | ".join(note_parts),
                        "anomaly_flag": bool(d.get("ai_anomaly_flag")),
                        "anomaly_note": d.get("ai_anomaly_note"),
                        "recorded_at": d.get("completed_at") or d.get("requested_at"),
                    }
                )
                seen_keys.add(("fuel_after", fid))
    except Exception as e:
        print(f"[odo_history] Lỗi đọc fuel_requests: {e}")

    # 4. Đơn hàng vận tải (B1. Vào nhà máy & B3. Đến công trình)
    try:
        cur.execute(
            """
            SELECT o.id, o.order_code, o.assigned_vehicle_plate,
                   COALESCE(u.full_name, u.username) AS driver_name,
                   o.pump_slip_before_odo_km, o.pump_slip_before_photo_url,
                   o.pump_slip_before_time, o.pump_slip_before_by, o.pump_slip_before_note,
                   o.arrival_photo_odo_km, o.arrival_photo_url,
                   o.arrival_photo_time, o.arrival_photo_note
            FROM orders o
            LEFT JOIN users u ON o.assigned_driver_id = u.id
            WHERE (o.pump_slip_before_odo_km IS NOT NULL AND o.pump_slip_before_odo_km > 0)
               OR (o.pump_slip_before_photo_url IS NOT NULL AND TRIM(o.pump_slip_before_photo_url) <> '')
               OR (o.arrival_photo_odo_km IS NOT NULL AND o.arrival_photo_odo_km > 0)
               OR (o.arrival_photo_url IS NOT NULL AND TRIM(o.arrival_photo_url) <> '')
            ORDER BY o.id ASC
            """
        )
        for r in cur.fetchall():
            d = dict(r)
            oid = int(d["id"])
            plate = d.get("assigned_vehicle_plate")
            b1_odo = _safe_float(d.get("pump_slip_before_odo_km"))
            b1_photo = (d.get("pump_slip_before_photo_url") or "").strip() or None
            if ((b1_odo and b1_odo > 0) or b1_photo) and ("order_pump_slip_before", oid) not in seen_keys:
                records.append(
                    {
                        "uid": f"order_b1:{oid}",
                        "id": None,
                        "plate_number": plate,
                        "source_type": "order_pump_slip_before",
                        "source_id": oid,
                        "order_code": d.get("order_code"),
                        "odo_km": b1_odo if (b1_odo and b1_odo > 0) else None,
                        "km_ocr": None,
                        "liters_filled": None,
                        "photo_url": b1_photo,
                        "extra_photo_url": None,
                        "recorded_by": d.get("pump_slip_before_by") or d.get("driver_name"),
                        "driver_name": d.get("driver_name"),
                        "note": d.get("pump_slip_before_note") or "B1. Vào nhà máy",
                        "anomaly_flag": False,
                        "anomaly_note": None,
                        "recorded_at": d.get("pump_slip_before_time"),
                    }
                )
                seen_keys.add(("order_pump_slip_before", oid))

            b3_odo = _safe_float(d.get("arrival_photo_odo_km"))
            b3_photo = (d.get("arrival_photo_url") or "").strip() or None
            if ((b3_odo and b3_odo > 0) or b3_photo) and ("order_arrival_photo", oid) not in seen_keys:
                records.append(
                    {
                        "uid": f"order_b3:{oid}",
                        "id": None,
                        "plate_number": plate,
                        "source_type": "order_arrival_photo",
                        "source_id": oid,
                        "order_code": d.get("order_code"),
                        "odo_km": b3_odo if (b3_odo and b3_odo > 0) else None,
                        "km_ocr": None,
                        "liters_filled": None,
                        "photo_url": b3_photo,
                        "extra_photo_url": None,
                        "recorded_by": d.get("driver_name"),
                        "driver_name": d.get("driver_name"),
                        "note": d.get("arrival_photo_note") or "B3. Đến công trình",
                        "anomaly_flag": False,
                        "anomaly_note": None,
                        "recorded_at": d.get("arrival_photo_time"),
                    }
                )
                seen_keys.add(("order_arrival_photo", oid))
    except Exception as e:
        print(f"[odo_history] Lỗi đọc orders ODO: {e}")

    return records, vehicles, norms_by_plate


def build_odo_history_excel_bytes(
    *,
    result: Dict[str, Any],
    exported_by: str = "",
    public_host: str = "",
) -> bytes:
    """Xuất báo cáo Excel (.xlsx) gồm 2 sheet: Lịch sử ODO & Đối chiếu định mức vận hành."""
    from openpyxl import Workbook
    from openpyxl.styles import Alignment, Border, Font, PatternFill, Side
    from openpyxl.utils import get_column_letter

    wb = Workbook()
    thin_side = Side(style="thin", color="CBD5E1")
    border_all = Border(left=thin_side, right=thin_side, top=thin_side, bottom=thin_side)

    header_fill = PatternFill(start_color="1E3A8A", end_color="1E3A8A", fill_type="solid")
    header_font = Font(name="Calibri", size=11, bold=True, color="FFFFFF")
    title_font = Font(name="Calibri", size=14, bold=True, color="0F172A")
    sub_font = Font(name="Calibri", size=10, italic=True, color="475569")
    body_font = Font(name="Calibri", size=10.5, color="0F172A")
    alert_fill = PatternFill(start_color="FEE2E2", end_color="FEE2E2", fill_type="solid")
    warn_fill = PatternFill(start_color="FEF3C7", end_color="FEF3C7", fill_type="solid")
    ok_fill = PatternFill(start_color="DCFCE7", end_color="DCFCE7", fill_type="solid")
    zebra_fill = PatternFill(start_color="F8FAFC", end_color="F8FAFC", fill_type="solid")

    def _full_photo(raw: Optional[str]) -> str:
        s = (raw or "").strip()
        if not s:
            return ""
        if s.startswith("http://") or s.startswith("https://"):
            return s
        host = public_host.rstrip("/")
        if host:
            return f"{host}/{s.lstrip('/')}"
        return s

    # ---------- SHEET 1: Lịch sử chỉ số ODO ----------
    ws1 = wb.active
    ws1.title = "Lịch sử ODO"
    now_str = datetime.now(VN_TZ).strftime("%d/%m/%Y %H:%M")
    summary = result.get("summary") or {}
    items = result.get("items") or []

    ws1["A1"] = "BÁO CÁO CHUỖI LỊCH SỬ CHỈ SỐ KM (ODO HISTORY)"
    ws1["A1"].font = title_font
    ws1.merge_cells("A1:O1")
    ws1["A2"] = (
        f"Xuất lúc: {now_str} | Người xuất: {exported_by or 'Quản trị'} | "
        f"Tổng bản ghi: {summary.get('total_records', 0)} | Số xe: {summary.get('vehicle_count', 0)} | "
        f"Bất thường ODO: {summary.get('anomaly_count', 0)}"
    )
    ws1["A2"].font = sub_font
    ws1.merge_cells("A2:O2")

    headers_1 = [
        ("STT", 7),
        ("Biển số xe", 15),
        ("Loại xe", 15),
        ("Thời gian ghi nhận", 19),
        ("Loại nghiệp vụ", 28),
        ("Mã đơn / Tham chiếu", 18),
        ("Tài xế / Người ghi nhận", 22),
        ("Chỉ số Km (ODO)", 16),
        ("Chỉ số Km AI OCR", 16),
        ("Lệch OCR (Km)", 15),
        ("Mốc ODO trước", 15),
        ("Quãng đường tăng (Km)", 19),
        ("Số lít dầu (L)", 14),
        ("Trạng thái / Cảnh báo", 30),
        ("Ảnh gốc đối chứng", 38),
    ]
    for col_idx, (label, width) in enumerate(headers_1, start=1):
        cell = ws1.cell(row=4, column=col_idx, value=label)
        cell.font = header_font
        cell.fill = header_fill
        cell.alignment = Alignment(horizontal="center", vertical="center", wrap_text=True)
        cell.border = border_all
        ws1.column_dimensions[get_column_letter(col_idx)].width = width
    ws1.row_dimensions[4].height = 28

    for idx, item in enumerate(items, start=1):
        row_num = 4 + idx
        is_anom = bool(item.get("anomaly_flag"))
        status_text = (
            f"BẤT THƯỜNG: {item.get('anomaly_note') or 'Kiểm tra lại ODO'}"
            if is_anom
            else "Hợp lệ"
        )
        vals = [
            idx,
            item.get("plate_number") or "",
            item.get("vehicle_type") or "",
            _fmt_vn_dt(item.get("recorded_at")),
            item.get("source_label") or "",
            item.get("order_code") or (f"#{item.get('source_id')}" if item.get("source_id") else ""),
            item.get("driver_name") or item.get("recorded_by") or "",
            item.get("odo_km"),
            item.get("km_ocr"),
            item.get("km_diff_ocr"),
            item.get("prev_odo_km"),
            item.get("delta_km"),
            item.get("liters_filled"),
            status_text,
            _full_photo(item.get("photo_url")),
        ]
        for c_idx, val in enumerate(vals, start=1):
            cell = ws1.cell(row=row_num, column=c_idx, value=val)
            cell.font = body_font
            cell.border = border_all
            if is_anom:
                cell.fill = alert_fill
            elif idx % 2 == 0:
                cell.fill = zebra_fill
            if c_idx in (1, 2, 4, 6):
                cell.alignment = Alignment(horizontal="center", vertical="center")
            elif c_idx in (8, 9, 10, 11, 12, 13):
                cell.alignment = Alignment(horizontal="right", vertical="center")
                if val is not None:
                    cell.number_format = "#,##0.##"
            else:
                cell.alignment = Alignment(horizontal="left", vertical="center", wrap_text=True)
    ws1.freeze_panes = "A5"

    # ---------- SHEET 2: Đối chiếu định mức vận hành ----------
    ws2 = wb.create_sheet(title="Đối chiếu định mức")
    ws2["A1"] = "BẢNG ĐỐI CHIẾU ĐỊNH MỨC NHIÊN LIỆU & CHU KỲ BẢO DƯỠNG / THAY LỐP"
    ws2["A1"].font = title_font
    ws2.merge_cells("A1:Q1")
    ws2["A2"] = (
        f"Xuất lúc: {now_str} | Tổng số xe: {summary.get('total_fleet_vehicles', 0)} | "
        f"Cảnh báo nhiên liệu: {summary.get('over_fuel_norm_count', 0)} | "
        f"Đến/quá hạn bảo dưỡng: {summary.get('overdue_oil_count', 0)} | "
        f"Đến/quá hạn thay lốp: {summary.get('overdue_tire_count', 0)}"
    )
    ws2["A2"].font = sub_font
    ws2.merge_cells("A2:Q2")

    headers_2 = [
        ("STT", 6),
        ("Biển số xe", 15),
        ("Loại xe", 15),
        ("Tài xế phụ trách", 20),
        ("ODO mới nhất (Km)", 17),
        ("Quãng đường kỳ (Km)", 18),
        ("Tổng lít dầu (L)", 15),
        ("Tiêu hao TT (L/100km)", 19),
        ("Định mức dầu (L/100km)", 20),
        ("Đánh giá nhiên liệu", 18),
        ("Mốc bảo dưỡng trước (Km)", 20),
        ("Chu kỳ bảo dưỡng (Km)", 19),
        ("Còn lại bảo dưỡng (Km)", 19),
        ("Trạng thái bảo dưỡng", 18),
        ("Mốc thay lốp trước (Km)", 20),
        ("Chu kỳ thay lốp (Km)", 18),
        ("Còn lại thay lốp (Km)", 19),
    ]
    for col_idx, (label, width) in enumerate(headers_2, start=1):
        cell = ws2.cell(row=4, column=col_idx, value=label)
        cell.font = header_font
        cell.fill = header_fill
        cell.alignment = Alignment(horizontal="center", vertical="center", wrap_text=True)
        cell.border = border_all
        ws2.column_dimensions[get_column_letter(col_idx)].width = width
    ws2.row_dimensions[4].height = 28

    fuel_label_map = {
        "ok": "Đạt định mức",
        "warning": "Cảnh báo (+5%)",
        "over_norm": "Vượt định mức",
        "no_data": "Chưa đủ dữ liệu",
    }
    cycle_label_map = {
        "ok": "Trong chu kỳ",
        "due_soon": "Sắp đến hạn",
        "overdue": "Quá hạn",
        "unset": "Chưa thiết lập mốc",
    }

    for idx, v in enumerate(result.get("vehicle_norms") or [], start=1):
        row_num = 4 + idx
        vals = [
            idx,
            v.get("plate_number") or "",
            v.get("vehicle_type") or "",
            v.get("driver_name") or "",
            v.get("latest_odo_km"),
            v.get("total_distance_km"),
            v.get("total_liters_filled"),
            v.get("actual_l_per_100km"),
            v.get("fuel_norm_l_per_100km"),
            fuel_label_map.get(v.get("fuel_status") or "no_data", ""),
            v.get("last_oil_change_km"),
            v.get("oil_change_cycle_km"),
            v.get("km_to_next_oil_change"),
            cycle_label_map.get(v.get("oil_status") or "unset", ""),
            v.get("last_tire_change_km"),
            v.get("tire_change_cycle_km"),
            v.get("km_to_next_tire_change"),
        ]
        for c_idx, val in enumerate(vals, start=1):
            cell = ws2.cell(row=row_num, column=c_idx, value=val)
            cell.font = body_font
            cell.border = border_all
            if idx % 2 == 0:
                cell.fill = zebra_fill
            if c_idx == 10:
                fst = v.get("fuel_status")
                if fst == "over_norm":
                    cell.fill = alert_fill
                elif fst == "warning":
                    cell.fill = warn_fill
                elif fst == "ok":
                    cell.fill = ok_fill
            elif c_idx == 14:
                ost = v.get("oil_status")
                if ost == "overdue":
                    cell.fill = alert_fill
                elif ost == "due_soon":
                    cell.fill = warn_fill
                elif ost == "ok":
                    cell.fill = ok_fill
            elif c_idx == 17:
                tst = v.get("tire_status")
                if tst == "overdue":
                    cell.fill = alert_fill
                elif tst == "due_soon":
                    cell.fill = warn_fill
                elif tst == "ok":
                    cell.fill = ok_fill

            if c_idx in (1, 2, 10, 14):
                cell.alignment = Alignment(horizontal="center", vertical="center")
            elif c_idx in (5, 6, 7, 8, 9, 11, 12, 13, 15, 16, 17):
                cell.alignment = Alignment(horizontal="right", vertical="center")
                if val is not None:
                    cell.number_format = "#,##0.##"
            else:
                cell.alignment = Alignment(horizontal="left", vertical="center")
    ws2.freeze_panes = "A5"

    buf = BytesIO()
    wb.save(buf)
    return buf.getvalue()


def persist_odo_reocr_result(
    cur,
    *,
    plate_number: str,
    source_type: str,
    source_id: Optional[int] = None,
    history_id: Optional[int] = None,
    photo_url: Optional[str] = None,
    ai_odo_km: Optional[float] = None,
    apply_odo_km: Optional[float] = None,
    overwrite_confirmed: bool = False,
    order_code: Optional[str] = None,
    recorded_at: Optional[Any] = None,
    recorded_by: Optional[str] = None,
    note: Optional[str] = None,
    extra_photo_url: Optional[str] = None,
    liters_filled: Optional[float] = None,
    ai_anomaly: bool = False,
    ai_anomaly_note: Optional[str] = None,
) -> Dict[str, Any]:
    """
    Lưu kết quả AI đọc lại ODO (hoặc áp dụng chỉ số Km xác nhận) đồng bộ vào
    cả bảng nghiệp vụ gốc (kiem_tra_dau_ngay / fuel_requests / orders) và bảng
    chuẩn hóa vehicle_odo_history.
    """
    plate = _normalize_plate(plate_number)
    st = (source_type or "manual_odo").strip().lower()
    sid = int(source_id) if source_id is not None else None
    hid = int(history_id) if history_id is not None else None

    target_ocr = _safe_float(ai_odo_km)
    if target_ocr is not None and target_ocr <= 0:
        target_ocr = None
    explicit_apply = _safe_float(apply_odo_km)
    if explicit_apply is not None and explicit_apply <= 0:
        explicit_apply = None

    if target_ocr is None and explicit_apply is None:
        return {
            "updated": False,
            "updated_confirmed": False,
            "history_id": hid,
            "odo_km": None,
            "km_ocr": None,
            "anomaly_flag": bool(ai_anomaly),
            "anomaly_note": (ai_anomaly_note or "").strip() or None,
        }

    # 1. Tra cứu bản ghi sẵn có trong vehicle_odo_history (nếu có)
    hist_row: Optional[Dict[str, Any]] = None
    if hid is not None:
        cur.execute("SELECT * FROM vehicle_odo_history WHERE id = %s LIMIT 1", (hid,))
        r = cur.fetchone()
        if r:
            hist_row = dict(r)
    if hist_row is None and sid is not None:
        cur.execute(
            """SELECT * FROM vehicle_odo_history
               WHERE source_type = %s AND source_id = %s
               ORDER BY id DESC LIMIT 1""",
            (st, sid),
        )
        r = cur.fetchone()
        if r:
            hist_row = dict(r)
            hid = int(hist_row["id"])

    # 2. Tra cứu bản ghi gốc tại bảng nghiệp vụ để lấy metadata & Km xác nhận hiện có
    src_confirmed: Optional[float] = None
    src_km_ocr: Optional[float] = None
    src_meta: Dict[str, Any] = {}

    if st == "inspection" and sid is not None:
        cur.execute(
            """SELECT k.plate_number, k.km_confirmed, k.km_ocr, k.img_dashboard,
                      COALESCE(k.completed_at, k.created_at) AS recorded_at,
                      COALESCE(u.full_name, u.username) AS recorded_by
               FROM kiem_tra_dau_ngay k
               LEFT JOIN users u ON k.driver_id = u.id
               WHERE k.id = %s LIMIT 1""",
            (sid,),
        )
        r = cur.fetchone()
        if r:
            d = dict(r)
            src_confirmed = _safe_float(d.get("km_confirmed"))
            src_km_ocr = _safe_float(d.get("km_ocr"))
            src_meta = {
                "plate_number": d.get("plate_number"),
                "photo_url": d.get("img_dashboard"),
                "recorded_at": d.get("recorded_at"),
                "recorded_by": d.get("recorded_by"),
                "note": "Kiểm tra xe tuần (8 ảnh Thứ Bảy)",
            }
    elif st in ("fuel_before", "fuel_after") and sid is not None:
        cur.execute(
            """SELECT fr.plate_number, fr.order_code, fr.gas_station_name,
                      COALESCE(u.full_name, fr.driver_name, u.username) AS recorded_by,
                      fr.before_odo_km, fr.ai_before_odo_km, fr.before_taplo_photo_url,
                      fr.request_note, fr.requested_at,
                      fr.after_odo_km, fr.ai_after_odo_km, fr.after_taplo_photo_url,
                      fr.fuel_receipt_photo_url, fr.liters_filled, fr.ai_liters_filled,
                      fr.completion_note, fr.completed_at
               FROM fuel_requests fr
               LEFT JOIN users u ON fr.driver_id = u.id
               WHERE fr.id = %s LIMIT 1""",
            (sid,),
        )
        r = cur.fetchone()
        if r:
            d = dict(r)
            station = (d.get("gas_station_name") or "").strip()
            if st == "fuel_before":
                src_confirmed = _safe_float(d.get("before_odo_km"))
                src_km_ocr = _safe_float(d.get("ai_before_odo_km"))
                parts = [f"Đề xuất đổ dầu #{sid}"]
                if station:
                    parts.append(f"Cây dầu: {station}")
                if (d.get("request_note") or "").strip():
                    parts.append(str(d.get("request_note")).strip())
                src_meta = {
                    "plate_number": d.get("plate_number"),
                    "order_code": d.get("order_code"),
                    "photo_url": d.get("before_taplo_photo_url"),
                    "recorded_at": d.get("requested_at"),
                    "recorded_by": d.get("recorded_by"),
                    "note": " | ".join(parts),
                }
            else:
                src_confirmed = _safe_float(d.get("after_odo_km"))
                src_km_ocr = _safe_float(d.get("ai_after_odo_km"))
                liters_val = _safe_float(d.get("liters_filled")) or _safe_float(d.get("ai_liters_filled"))
                parts = [f"Nghiệm thu đổ dầu #{sid}"]
                if station:
                    parts.append(f"Cây dầu: {station}")
                if liters_val:
                    parts.append(f"{liters_val:g} lít")
                if (d.get("completion_note") or "").strip():
                    parts.append(str(d.get("completion_note")).strip())
                src_meta = {
                    "plate_number": d.get("plate_number"),
                    "order_code": d.get("order_code"),
                    "photo_url": d.get("after_taplo_photo_url"),
                    "extra_photo_url": d.get("fuel_receipt_photo_url"),
                    "liters_filled": liters_val,
                    "recorded_at": d.get("completed_at") or d.get("requested_at"),
                    "recorded_by": d.get("recorded_by"),
                    "note": " | ".join(parts),
                }
    elif st in ("order_pump_slip_before", "order_arrival_photo") and sid is not None:
        cur.execute(
            """SELECT o.order_code, o.assigned_vehicle_plate,
                      COALESCE(u.full_name, u.username) AS driver_name,
                      o.pump_slip_before_odo_km, o.pump_slip_before_photo_url,
                      o.pump_slip_before_time, o.pump_slip_before_by, o.pump_slip_before_note,
                      o.arrival_photo_odo_km, o.arrival_photo_url,
                      o.arrival_photo_time, o.arrival_photo_note
               FROM orders o
               LEFT JOIN users u ON o.assigned_driver_id = u.id
               WHERE o.id = %s LIMIT 1""",
            (sid,),
        )
        r = cur.fetchone()
        if r:
            d = dict(r)
            if st == "order_pump_slip_before":
                src_confirmed = _safe_float(d.get("pump_slip_before_odo_km"))
                src_meta = {
                    "plate_number": d.get("assigned_vehicle_plate"),
                    "order_code": d.get("order_code"),
                    "photo_url": d.get("pump_slip_before_photo_url"),
                    "recorded_at": d.get("pump_slip_before_time"),
                    "recorded_by": d.get("pump_slip_before_by") or d.get("driver_name"),
                    "note": d.get("pump_slip_before_note") or "B1. Vào nhà máy",
                }
            else:
                src_confirmed = _safe_float(d.get("arrival_photo_odo_km"))
                src_meta = {
                    "plate_number": d.get("assigned_vehicle_plate"),
                    "order_code": d.get("order_code"),
                    "photo_url": d.get("arrival_photo_url"),
                    "recorded_at": d.get("arrival_photo_time"),
                    "recorded_by": d.get("driver_name"),
                    "note": d.get("arrival_photo_note") or "B3. Đến công trình",
                }

    hist_odo = _safe_float(hist_row.get("odo_km")) if hist_row else None
    hist_ocr = _safe_float(hist_row.get("km_ocr")) if hist_row else None
    existing_confirmed = (
        src_confirmed
        if (src_confirmed is not None and src_confirmed > 0)
        else (hist_odo if (hist_odo is not None and hist_odo > 0) else None)
    )
    existing_ocr = (
        hist_ocr
        if (hist_ocr is not None and hist_ocr > 0)
        else (src_km_ocr if (src_km_ocr is not None and src_km_ocr > 0) else None)
    )

    final_km_ocr = target_ocr if target_ocr is not None else (existing_ocr or explicit_apply)
    if explicit_apply is not None:
        final_odo_km = explicit_apply
        updated_confirmed = True
    elif target_ocr is not None:
        if existing_confirmed is None or overwrite_confirmed:
            final_odo_km = target_ocr
            updated_confirmed = True
        else:
            final_odo_km = existing_confirmed
            updated_confirmed = False
    else:
        final_odo_km = existing_confirmed
        updated_confirmed = False

    deviation_flag = bool(
        final_odo_km is not None
        and final_km_ocr is not None
        and abs(final_odo_km - final_km_ocr) > 20
    )
    anomaly_reasons: List[str] = []
    if deviation_flag:
        anomaly_reasons.append(
            f"Km xác nhận ({final_odo_km:g} km) lệch Km AI OCR ({final_km_ocr:g} km) hơn 20 km"
        )
    cleaned_ai_note = (ai_anomaly_note or "").strip()
    if ai_anomaly and cleaned_ai_note:
        anomaly_reasons.append(cleaned_ai_note)
    final_anomaly_flag = bool(deviation_flag or ai_anomaly)
    final_anomaly_note = " | ".join(dict.fromkeys(anomaly_reasons)) if anomaly_reasons else None

    # 3. Đồng bộ ngược về bảng nghiệp vụ gốc
    if st == "inspection" and sid is not None:
        cur.execute(
            """UPDATE kiem_tra_dau_ngay
               SET km_ocr = COALESCE(%s, km_ocr),
                   km_confirmed = CASE WHEN %s THEN %s ELSE km_confirmed END,
                   flag_deviation_km = %s,
                   flag_reason = CASE WHEN %s THEN %s ELSE NULL END
               WHERE id = %s""",
            (
                final_km_ocr,
                updated_confirmed,
                final_odo_km,
                deviation_flag,
                final_anomaly_flag,
                final_anomaly_note,
                sid,
            ),
        )
    elif st == "fuel_before" and sid is not None:
        cur.execute(
            """UPDATE fuel_requests
               SET ai_before_odo_km = COALESCE(%s, ai_before_odo_km),
                   before_odo_km = CASE WHEN %s THEN %s ELSE before_odo_km END,
                   ai_ocr_status = 'done',
                   ai_processed_at = CURRENT_TIMESTAMP
               WHERE id = %s""",
            (final_km_ocr, updated_confirmed, final_odo_km, sid),
        )
    elif st == "fuel_after" and sid is not None:
        cur.execute(
            """UPDATE fuel_requests
               SET ai_after_odo_km = COALESCE(%s, ai_after_odo_km),
                   after_odo_km = CASE WHEN %s THEN %s ELSE after_odo_km END,
                   ai_ocr_status = 'done',
                   ai_processed_at = CURRENT_TIMESTAMP
               WHERE id = %s""",
            (final_km_ocr, updated_confirmed, final_odo_km, sid),
        )
    elif st == "order_pump_slip_before" and sid is not None and updated_confirmed and final_odo_km is not None:
        cur.execute(
            "UPDATE orders SET pump_slip_before_odo_km = %s WHERE id = %s",
            (final_odo_km, sid),
        )
    elif st == "order_arrival_photo" and sid is not None and updated_confirmed and final_odo_km is not None:
        cur.execute(
            "UPDATE orders SET arrival_photo_odo_km = %s WHERE id = %s",
            (final_odo_km, sid),
        )

    # 4. Cập nhật hoặc chèn bản ghi chuẩn hóa trong vehicle_odo_history
    if hist_row is not None and hid is not None:
        cur.execute(
            """UPDATE vehicle_odo_history
               SET odo_km = COALESCE(%s, odo_km),
                   km_ocr = COALESCE(%s, km_ocr),
                   anomaly_flag = %s,
                   anomaly_note = %s
               WHERE id = %s""",
            (final_odo_km, final_km_ocr, final_anomaly_flag, final_anomaly_note, hid),
        )
    elif final_odo_km is not None and final_odo_km > 0:
        final_plate = _normalize_plate(src_meta.get("plate_number") or plate)
        final_order_code = (src_meta.get("order_code") or order_code or "").strip() or None
        final_photo = (src_meta.get("photo_url") or photo_url or "").strip() or None
        final_extra_photo = (src_meta.get("extra_photo_url") or extra_photo_url or "").strip() or None
        final_liters = _safe_float(src_meta.get("liters_filled")) or _safe_float(liters_filled)
        final_recorded_by = (src_meta.get("recorded_by") or recorded_by or "").strip() or None
        final_note = (src_meta.get("note") or note or "").strip() or None
        final_rec_dt = _parse_dt(src_meta.get("recorded_at") or recorded_at) or datetime.now(VN_TZ)
        cur.execute(
            """INSERT INTO vehicle_odo_history (
                   plate_number, source_type, source_id, order_code,
                   odo_km, km_ocr, liters_filled, photo_url, extra_photo_url,
                   recorded_by, note, anomaly_flag, anomaly_note, recorded_at
               )
               VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
               RETURNING id""",
            (
                final_plate,
                st,
                sid,
                final_order_code,
                final_odo_km,
                final_km_ocr,
                final_liters if (final_liters is not None and final_liters > 0) else None,
                final_photo,
                final_extra_photo,
                final_recorded_by,
                final_note,
                final_anomaly_flag,
                final_anomaly_note,
                final_rec_dt,
            ),
        )
        inserted = cur.fetchone()
        if inserted:
            hid = int(inserted["id"])

    return {
        "updated": True,
        "updated_confirmed": updated_confirmed,
        "history_id": hid,
        "odo_km": round(final_odo_km, 2) if final_odo_km is not None else None,
        "km_ocr": round(final_km_ocr, 2) if final_km_ocr is not None else None,
        "anomaly_flag": final_anomaly_flag,
        "anomaly_note": final_anomaly_note,
    }


def register_odo_history_routes(
    app,
    *,
    get_db: Callable[[], Any],
    require_dispatch_staff: Callable[..., Any],
    public_host_getter: Optional[Callable[[], str]] = None,
    run_taplo_ocr_fn: Optional[Callable[..., Dict[str, Any]]] = None,
) -> None:
    def _query_payload(
        *,
        plate_number: Optional[str],
        source_type: Optional[str],
        date_from: Optional[str],
        date_to: Optional[str],
        search: Optional[str],
        only_anomaly: bool,
        limit: int = 1000,
    ) -> Dict[str, Any]:
        conn = get_db()
        cur = conn.cursor()
        try:
            raw_records, vehicles, norms_by_plate = _fetch_unified_odo_raw_records(cur)
        finally:
            cur.close()
            conn.close()

        result = compute_odo_chain_and_norms(
            raw_records=raw_records,
            vehicles=vehicles,
            norms_by_plate=norms_by_plate,
            plate_filter=plate_number,
            source_type_filter=source_type,
            date_from=date_from,
            date_to=date_to,
            search=search,
            only_anomaly=only_anomaly,
        )
        if limit and limit > 0 and len(result["items"]) > limit:
            result["items"] = result["items"][:limit]
        return result

    @app.get("/api/v1/odo-history")
    def get_odo_history(
        plate_number: Optional[str] = Query(default=None),
        source_type: Optional[str] = Query(default=None),
        date_from: Optional[str] = Query(default=None),
        date_to: Optional[str] = Query(default=None),
        search: Optional[str] = Query(default=None),
        only_anomaly: bool = Query(default=False),
        limit: int = Query(default=1000, ge=1, le=5000),
        current_user: dict = Depends(require_dispatch_staff),
    ):
        """Tra cứu chuỗi lịch sử ODO và bảng đối chiếu định mức nhiên liệu, bảo dưỡng, thay lốp."""
        return _query_payload(
            plate_number=plate_number,
            source_type=source_type,
            date_from=date_from,
            date_to=date_to,
            search=search,
            only_anomaly=only_anomaly,
            limit=limit,
        )

    @app.put("/api/v1/odo-history/norms/{plate_number}")
    def upsert_vehicle_operational_norm(
        plate_number: str,
        body: VehicleOperationalNormUpdate,
        current_user: dict = Depends(require_dispatch_staff),
    ):
        """Cập nhật định mức nhiên liệu (L/100km), chu kỳ bảo dưỡng và chu kỳ thay lốp theo xe."""
        plate = _normalize_plate(plate_number)
        if not plate:
            raise HTTPException(status_code=400, detail="Biển số xe không hợp lệ")

        fuel_norm = _safe_float(body.fuel_norm_l_per_100km)
        oil_cycle = _safe_float(body.oil_change_cycle_km)
        tire_cycle = _safe_float(body.tire_change_cycle_km)
        if fuel_norm is not None and fuel_norm <= 0:
            raise HTTPException(status_code=400, detail="Định mức nhiên liệu (L/100km) phải lớn hơn 0")
        if oil_cycle is not None and oil_cycle <= 0:
            raise HTTPException(status_code=400, detail="Chu kỳ bảo dưỡng (Km) phải lớn hơn 0")
        if tire_cycle is not None and tire_cycle <= 0:
            raise HTTPException(status_code=400, detail="Chu kỳ thay lốp (Km) phải lớn hơn 0")

        actor = (current_user.get("full_name") or current_user.get("username") or "").strip()
        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute("SELECT * FROM vehicle_operational_norms WHERE plate_number = %s", (plate,))
            existing = cur.fetchone() or {}
            final_fuel = fuel_norm if fuel_norm is not None else (_safe_float(existing.get("fuel_norm_l_per_100km")) or DEFAULT_FUEL_NORM_L_PER_100KM)
            final_oil_cycle = oil_cycle if oil_cycle is not None else (_safe_float(existing.get("oil_change_cycle_km")) or DEFAULT_OIL_CHANGE_CYCLE_KM)
            final_tire_cycle = tire_cycle if tire_cycle is not None else (_safe_float(existing.get("tire_change_cycle_km")) or DEFAULT_TIRE_CHANGE_CYCLE_KM)
            final_last_oil = _safe_float(body.last_oil_change_km) if body.last_oil_change_km is not None else _safe_float(existing.get("last_oil_change_km"))
            final_last_tire = _safe_float(body.last_tire_change_km) if body.last_tire_change_km is not None else _safe_float(existing.get("last_tire_change_km"))
            final_note = (body.note.strip() if body.note is not None else existing.get("note")) or None

            cur.execute(
                """
                INSERT INTO vehicle_operational_norms (
                    plate_number, fuel_norm_l_per_100km, oil_change_cycle_km, tire_change_cycle_km,
                    last_oil_change_km, last_oil_change_at, last_tire_change_km, last_tire_change_at,
                    note, updated_by, updated_at
                )
                VALUES (
                    %s, %s, %s, %s,
                    %s, CASE WHEN %s IS NOT NULL THEN CURRENT_TIMESTAMP ELSE NULL END,
                    %s, CASE WHEN %s IS NOT NULL THEN CURRENT_TIMESTAMP ELSE NULL END,
                    %s, %s, CURRENT_TIMESTAMP
                )
                ON CONFLICT (plate_number) DO UPDATE SET
                    fuel_norm_l_per_100km = EXCLUDED.fuel_norm_l_per_100km,
                    oil_change_cycle_km = EXCLUDED.oil_change_cycle_km,
                    tire_change_cycle_km = EXCLUDED.tire_change_cycle_km,
                    last_oil_change_km = EXCLUDED.last_oil_change_km,
                    last_oil_change_at = CASE
                        WHEN EXCLUDED.last_oil_change_km IS DISTINCT FROM vehicle_operational_norms.last_oil_change_km
                        THEN CURRENT_TIMESTAMP
                        ELSE vehicle_operational_norms.last_oil_change_at
                    END,
                    last_tire_change_km = EXCLUDED.last_tire_change_km,
                    last_tire_change_at = CASE
                        WHEN EXCLUDED.last_tire_change_km IS DISTINCT FROM vehicle_operational_norms.last_tire_change_km
                        THEN CURRENT_TIMESTAMP
                        ELSE vehicle_operational_norms.last_tire_change_at
                    END,
                    note = EXCLUDED.note,
                    updated_by = EXCLUDED.updated_by,
                    updated_at = CURRENT_TIMESTAMP
                RETURNING *
                """,
                (
                    plate,
                    final_fuel,
                    final_oil_cycle,
                    final_tire_cycle,
                    final_last_oil,
                    final_last_oil,
                    final_last_tire,
                    final_last_tire,
                    final_note,
                    actor,
                ),
            )
            saved = dict(cur.fetchone())
            conn.commit()
            return {"ok": True, "norm": saved}
        except HTTPException:
            conn.rollback()
            raise
        except Exception as e:
            conn.rollback()
            raise HTTPException(status_code=400, detail=str(e))
        finally:
            cur.close()
            conn.close()

    @app.post("/api/v1/odo-history/manual", status_code=201)
    def create_manual_odo_record(
        body: ManualOdoRecordCreate,
        current_user: dict = Depends(require_dispatch_staff),
    ):
        """Ghi nhận bổ sung mốc ODO (Thay nhớt/Bảo dưỡng, Thay lốp, hoặc mốc chuẩn hóa) có đối chiếu."""
        plate = _normalize_plate(body.plate_number)
        if not plate:
            raise HTTPException(status_code=400, detail="Vui lòng nhập biển số xe")
        odo_val = _safe_float(body.odo_km)
        if odo_val is None or odo_val <= 0:
            raise HTTPException(status_code=400, detail="Chỉ số Km (ODO) phải lớn hơn 0")
        st = (body.source_type or "manual_odo").strip().lower()
        if st not in ODO_SOURCE_LABELS:
            raise HTTPException(status_code=400, detail=f"Loại nghiệp vụ không hợp lệ: {st}")

        km_ocr = _safe_float(body.km_ocr)
        liters = _safe_float(body.liters_filled)
        rec_dt = _parse_dt(body.recorded_at) or datetime.now(VN_TZ)
        actor = (current_user.get("full_name") or current_user.get("username") or "").strip()
        anomaly_flag = bool(km_ocr is not None and km_ocr > 0 and abs(odo_val - km_ocr) > 20)
        anomaly_note = (
            f"Km xác nhận ({odo_val:g} km) lệch Km OCR ({km_ocr:g} km) hơn 20 km"
            if anomaly_flag
            else None
        )

        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute(
                """
                INSERT INTO vehicle_odo_history (
                    plate_number, source_type, source_id, order_code,
                    odo_km, km_ocr, liters_filled, photo_url,
                    recorded_by, note, anomaly_flag, anomaly_note, recorded_at
                )
                VALUES (%s, %s, NULL, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
                RETURNING *
                """,
                (
                    plate,
                    st,
                    (body.order_code or "").strip() or None,
                    odo_val,
                    km_ocr if (km_ocr is not None and km_ocr > 0) else None,
                    liters if (liters is not None and liters > 0) else None,
                    (body.photo_url or "").strip() or None,
                    actor,
                    (body.note or "").strip() or None,
                    anomaly_flag,
                    anomaly_note,
                    rec_dt,
                ),
            )
            created = dict(cur.fetchone())
            conn.commit()
            return {"ok": True, "record": created}
        except Exception as e:
            conn.rollback()
            raise HTTPException(status_code=400, detail=str(e))
        finally:
            cur.close()
            conn.close()

    def _export_response(
        *,
        plate_number: Optional[str],
        source_type: Optional[str],
        date_from: Optional[str],
        date_to: Optional[str],
        search: Optional[str],
        only_anomaly: bool,
        current_user: dict,
    ) -> Response:
        result = _query_payload(
            plate_number=plate_number,
            source_type=source_type,
            date_from=date_from,
            date_to=date_to,
            search=search,
            only_anomaly=only_anomaly,
            limit=5000,
        )
        exported_by = (current_user.get("full_name") or current_user.get("username") or "").strip()
        host = public_host_getter() if public_host_getter else ""
        xlsx_bytes = build_odo_history_excel_bytes(
            result=result,
            exported_by=exported_by,
            public_host=host,
        )
        ts = datetime.now(VN_TZ).strftime("%Y%m%d_%H%M%S")
        suffix = f"_{_normalize_plate(plate_number).replace('-', '')}" if plate_number and str(plate_number).upper() != "ALL" else ""
        filename = f"Lich_Su_ODO_Dinh_Muc{suffix}_{ts}.xlsx"
        return Response(
            content=xlsx_bytes,
            media_type="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
            headers={"Content-Disposition": f'attachment; filename="{filename}"'},
        )

    @app.post("/api/v1/odo-history/export-excel")
    def export_odo_history_excel_post(
        body: Optional[OdoExportExcelRequest] = None,
        current_user: dict = Depends(require_dispatch_staff),
    ):
        b = body or OdoExportExcelRequest()
        return _export_response(
            plate_number=b.plate_number,
            source_type=b.source_type,
            date_from=b.date_from,
            date_to=b.date_to,
            search=b.search,
            only_anomaly=b.only_anomaly,
            current_user=current_user,
        )

    @app.get("/api/v1/odo-history/export-excel")
    def export_odo_history_excel_get(
        plate_number: Optional[str] = Query(default=None),
        source_type: Optional[str] = Query(default=None),
        date_from: Optional[str] = Query(default=None),
        date_to: Optional[str] = Query(default=None),
        search: Optional[str] = Query(default=None),
        only_anomaly: bool = Query(default=False),
        current_user: dict = Depends(require_dispatch_staff),
    ):
        return _export_response(
            plate_number=plate_number,
            source_type=source_type,
            date_from=date_from,
            date_to=date_to,
            search=search,
            only_anomaly=only_anomaly,
            current_user=current_user,
        )

    @app.post("/api/v1/odo-history/ai-reocr")
    def ai_reocr_odo_history_record(
        body: OdoReocrRequest,
        current_user: dict = Depends(require_dispatch_staff),
    ):
        """
        Cho phép Điều phối/Quản lý kích hoạt AI đọc lại chỉ số ODO từ ảnh Taplo
        đối chứng (hoặc áp dụng nhanh chỉ số AI đã đọc làm Km xác nhận) và lưu
        đồng bộ vào DB.
        """
        plate = _normalize_plate(body.plate_number)
        if not plate:
            raise HTTPException(status_code=400, detail="Thiếu biển số xe hợp lệ.")
        st = (body.source_type or "manual_odo").strip().lower()
        actor = (current_user.get("full_name") or current_user.get("username") or "Điều phối").strip()

        explicit_apply = _safe_float(body.apply_odo_km)
        if explicit_apply is not None and explicit_apply > 0:
            conn = get_db()
            cur = conn.cursor()
            try:
                saved = persist_odo_reocr_result(
                    cur,
                    plate_number=plate,
                    source_type=st,
                    source_id=body.source_id,
                    history_id=body.history_id,
                    photo_url=body.photo_url,
                    ai_odo_km=explicit_apply,
                    apply_odo_km=explicit_apply,
                    overwrite_confirmed=True,
                    order_code=body.order_code,
                    recorded_at=body.recorded_at,
                    recorded_by=body.recorded_by or actor,
                    note=body.note,
                    extra_photo_url=body.extra_photo_url,
                    liters_filled=body.liters_filled,
                )
                conn.commit()
                return {
                    "ok": True,
                    "readable": True,
                    "updated": saved["updated"],
                    "updated_confirmed": saved["updated_confirmed"],
                    "history_id": saved["history_id"],
                    "ai_odo_km": explicit_apply,
                    "odo_km": saved["odo_km"],
                    "km_ocr": saved["km_ocr"],
                    "anomaly": saved["anomaly_flag"],
                    "anomaly_note": saved["anomaly_note"] or "",
                    "summary": f"Đã áp dụng chỉ số ODO {explicit_apply:g} km làm Km xác nhận.",
                    "message": f"Đã cập nhật Km xác nhận ODO = {explicit_apply:g} km cho xe {plate}.",
                }
            except HTTPException:
                conn.rollback()
                raise
            except Exception as e:
                conn.rollback()
                raise HTTPException(status_code=400, detail=f"Lỗi lưu chỉ số ODO: {e}")
            finally:
                cur.close()
                conn.close()

        photo_ref = (body.photo_url or "").strip()
        if not photo_ref:
            raise HTTPException(
                status_code=400,
                detail="Bản ghi này chưa có ảnh đồng hồ Taplo để AI đọc lại.",
            )
        if run_taplo_ocr_fn is None:
            raise HTTPException(
                status_code=503,
                detail="Dịch vụ AI OCR Taplo chưa được kết nối trên máy chủ.",
            )

        ai_res = run_taplo_ocr_fn(
            plate_number=plate,
            photo_url=photo_ref,
            context_label=f"Đọc lại ODO - {_source_label(st)}",
            triggered_by=actor,
        )
        if not ai_res.get("success"):
            raise HTTPException(
                status_code=503,
                detail=ai_res.get("message") or "Không thể chạy AI đọc ảnh Taplo lúc này.",
            )

        ai_odo_km = _safe_float(ai_res.get("odo_km"))
        readable = bool(ai_res.get("readable")) and ai_odo_km is not None and ai_odo_km > 0
        if not readable:
            reason = (
                str(ai_res.get("anomaly_note") or "").strip()
                or str(ai_res.get("summary") or "").strip()
                or "AI chưa đọc rõ chỉ số ODO trên ảnh này."
            )
            return {
                "ok": True,
                "readable": False,
                "updated": False,
                "updated_confirmed": False,
                "history_id": body.history_id,
                "ai_odo_km": None,
                "odo_km": None,
                "km_ocr": None,
                "raw_text": str(ai_res.get("raw_text") or "").strip(),
                "confidence": _safe_float(ai_res.get("confidence")),
                "summary": str(ai_res.get("summary") or "").strip(),
                "anomaly": True,
                "anomaly_note": reason,
                "duration_seconds": ai_res.get("duration_seconds"),
                "message": reason,
            }

        conn = get_db()
        cur = conn.cursor()
        try:
            saved = persist_odo_reocr_result(
                cur,
                plate_number=plate,
                source_type=st,
                source_id=body.source_id,
                history_id=body.history_id,
                photo_url=photo_ref,
                ai_odo_km=ai_odo_km,
                overwrite_confirmed=bool(body.overwrite_confirmed),
                order_code=body.order_code,
                recorded_at=body.recorded_at,
                recorded_by=body.recorded_by or actor,
                note=body.note,
                extra_photo_url=body.extra_photo_url,
                liters_filled=body.liters_filled,
                ai_anomaly=bool(ai_res.get("anomaly")),
                ai_anomaly_note=str(ai_res.get("anomaly_note") or "").strip() or None,
            )
            conn.commit()
            msg = (
                f"AI đã đọc ODO {ai_odo_km:g} km và tự động cập nhật Km xác nhận + Km AI OCR."
                if saved["updated_confirmed"]
                else f"AI đã đọc ODO {ai_odo_km:g} km và cập nhật vào cột Km AI OCR."
            )
            return {
                "ok": True,
                "readable": True,
                "updated": saved["updated"],
                "updated_confirmed": saved["updated_confirmed"],
                "history_id": saved["history_id"],
                "ai_odo_km": ai_odo_km,
                "odo_km": saved["odo_km"],
                "km_ocr": saved["km_ocr"],
                "raw_text": str(ai_res.get("raw_text") or "").strip(),
                "confidence": _safe_float(ai_res.get("confidence")),
                "summary": str(ai_res.get("summary") or "").strip(),
                "anomaly": saved["anomaly_flag"],
                "anomaly_note": saved["anomaly_note"] or str(ai_res.get("anomaly_note") or "").strip(),
                "duration_seconds": ai_res.get("duration_seconds"),
                "message": msg,
            }
        except HTTPException:
            conn.rollback()
            raise
        except Exception as e:
            conn.rollback()
            raise HTTPException(status_code=400, detail=f"AI đã đọc được {ai_odo_km:g} km nhưng lưu DB lỗi: {e}")
        finally:
            cur.close()
            conn.close()
