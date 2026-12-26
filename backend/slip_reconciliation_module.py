"""
Module rà soát và đồng bộ thông tin đơn hàng từ kết quả AI OCR Phiếu giao hàng / Phiếu cân.

Dùng chung cho cả 3 điểm chạm:
1. Tài xế chụp Bước 4 (delivery_slip) trong App (qua OCR nền hoặc khi đẩy Zalo OA).
2. Tài xế nội bộ / tài xế ngoài gửi ảnh phiếu trực tiếp lên nhóm Zalo OA (chuyển Hoàn thành).
3. Phiếu gửi bổ sung / ảnh rõ hơn lên nhóm Zalo OA cho đơn đã Hoàn thành (bổ sung trường thiếu / chuẩn hóa kg->tấn).

Nguyên tắc an toàn:
- KHÔNG ghi đè các trường đã có dữ liệu hợp lệ (địa chỉ thật, tên hàng ngắn gọn của điều phối, người nhận đã nhập,
  hoặc khối lượng phiếu cân B2 hợp lệ theo tấn).
- Cập nhật `cargo_weight_tons` theo khối lượng thực giao từ OCR Phiếu giao B4 khi đọc rõ (confidence >= 0.6 hoặc không có trường confidence, nằm trong 1.0..120.0 tấn) để bảng Đơn hàng hiển thị đúng số tấn đã giao.
- Chuẩn hóa lỗi legacy ghi kg (> 500) vào cột tấn (`weigh_slip_tonnage`, `cargo_weight_tons`) về đơn vị tấn.
- Bỏ qua tên công ty nội bộ (Sao Mai / VinTrans) và chuỗi rác/chỉ số khi chọn `receiver_name` / `pickup_address`.
- Ghi rõ mọi chênh lệch (lệch KL, lệch biển số, chưa ký nhận, đa phiếu) vào `delivery_slip_note` và log kiểm toán.
"""

from __future__ import annotations

import json
import math
import re
import unicodedata
from datetime import date, datetime, timedelta, timezone
from typing import Any, Callable, Dict, List, Optional, Tuple

VN_TZ = timezone(timedelta(hours=7))

_PLACEHOLDER_PATTERNS = {
    "",
    "n/a",
    "na",
    "none",
    "null",
    "-",
    "--",
    "---",
    "...",
    "tbd",
    "khong co",
    "chua co",
    "chua cap nhat",
    "cho cap nhat",
    "cho cap nhat diem nhan",
    "cho cap nhat diem giao",
    "dang cap nhat",
}

_TRUNCATED_GENERIC_COMPANY_NAMES = {
    "cong ty",
    "cong ty tnhh",
    "cong ty cp",
    "cong ty co phan",
    "cong ty co phan dau tu",
    "cong ty tnhh tm",
    "cong ty tnhh sx",
    "cong ty tnhh sx tm",
    "cong ty tnhh tm dv",
    "cty",
    "cty tnhh",
    "cty cp",
    "cty cp dau tu",
    "xi nghiep",
    "nha may",
    "chi nhanh",
    "khach hang",
    "ben nhan",
}

_OWN_COMPANY_SUBSTRINGS = (
    "xi mang sao mai",
    "xm sao mai",
    "vintrans",
    "saomai",
)


def strip_vi_accents(value: Any) -> str:
    txt = str(value or "").strip().lower()
    if not txt:
        return ""
    txt = txt.replace("đ", "d").replace("Đ", "d")
    decomposed = unicodedata.normalize("NFD", txt)
    no_marks = "".join(ch for ch in decomposed if unicodedata.category(ch) != "Mn")
    return re.sub(r"\s+", " ", no_marks).strip()


def _clean_text(value: Any, max_len: int = 255) -> Optional[str]:
    if value is None:
        return None
    s = re.sub(r"\s+", " ", str(value)).strip()
    if not s:
        return None
    if len(s) > max_len:
        s = s[:max_len].rstrip(" ,;-")
    return s or None


def _to_float(value: Any) -> Optional[float]:
    if value is None or isinstance(value, bool):
        return None
    try:
        num = float(str(value).strip().replace(",", "."))
    except (TypeError, ValueError):
        return None
    if not math.isfinite(num):
        return None
    return num


def _normalize_plate_alnum(plate: Any) -> str:
    return re.sub(r"[^A-Za-z0-9]", "", str(plate or "")).upper()


def _plates_loosely_match(plate_a: Any, trailer_a: Any, target_plate: Any) -> bool:
    norm_t = _normalize_plate_alnum(target_plate)
    if not norm_t:
        return False
    for cand in (plate_a, trailer_a):
        norm_c = _normalize_plate_alnum(cand)
        if not norm_c:
            continue
        if norm_c == norm_t:
            return True
        if len(norm_c) >= 7 and len(norm_t) >= 7 and (norm_c in norm_t or norm_t in norm_c):
            return True
    return False


def normalize_tonnage_to_tons(value: Any) -> Optional[float]:
    """Chuẩn hóa khối lượng về đơn vị tấn; nếu phát hiện giá trị > 500 (tài xế nhập kg) thì chia 1000."""
    num = _to_float(value)
    if num is None or num <= 0:
        return None
    if num > 500.0:
        if num > 200000.0:
            return None
        num = round(num / 1000.0, 3)
    if num < 0.1 or num > 200.0:
        return None
    return round(num, 3)


def extract_ocr_net_tons(extracted: Dict[str, Any]) -> Optional[float]:
    if not isinstance(extracted, dict):
        return None
    t_val = normalize_tonnage_to_tons(extracted.get("net_weight_tons"))
    if t_val is not None:
        return t_val
    kg_val = _to_float(extracted.get("net_weight_kg"))
    if kg_val is not None and kg_val > 0:
        tons = kg_val / 1000.0 if kg_val > 200.0 else kg_val
        return normalize_tonnage_to_tons(tons)
    return None


def is_own_company_name(value: Any) -> bool:
    norm = strip_vi_accents(value)
    if not norm:
        return False
    if norm in ("sao mai", "cty sao mai", "cong ty sao mai"):
        return True
    return any(sub in norm for sub in _OWN_COMPANY_SUBSTRINGS)


def is_placeholder_text(value: Any) -> bool:
    norm = strip_vi_accents(value)
    norm_clean = norm.strip(" .,:;-_/|")
    return norm_clean in _PLACEHOLDER_PATTERNS


def _is_usable_receiver_company(value: Any) -> bool:
    txt = _clean_text(value, 150)
    if not txt or len(txt) < 3:
        return False
    if is_placeholder_text(txt) or is_own_company_name(txt):
        return False
    # Bỏ qua chuỗi thuần số/ký hiệu như "889" (mã trạm, không phải tên người nhận)
    if re.fullmatch(r"[\d\s./#-]+", txt):
        return False
    norm = strip_vi_accents(txt).strip(" .,:;-")
    if norm in _TRUNCATED_GENERIC_COMPANY_NAMES:
        return False
    return True


def _is_usable_signer_name(value: Any) -> bool:
    txt = _clean_text(value, 100)
    if not txt or len(txt) < 2:
        return False
    if is_placeholder_text(txt) or is_own_company_name(txt):
        return False
    if re.fullmatch(r"[\d\s./#-]+", txt):
        return False
    return True


def choose_best_receiver_name(extracted: Dict[str, Any]) -> Optional[str]:
    company = _clean_text(extracted.get("receiver_name"), 150)
    signer = _clean_text(extracted.get("receiver_signer_name"), 100)
    use_company = _is_usable_receiver_company(company)
    use_signer = _is_usable_signer_name(signer)

    if use_company and use_signer:
        assert company is not None and signer is not None
        if strip_vi_accents(signer) in strip_vi_accents(company):
            return company
        combined = f"{company} ({signer})"
        if len(combined) <= 150:
            return combined
        return company[:150].rstrip(" ,;-")
    if use_company:
        return company
    if use_signer:
        return signer
    return None


def select_best_slip_code(extracted: Dict[str, Any]) -> Optional[str]:
    for key in ("slip_number", "delivery_order_no"):
        val = _clean_text(extracted.get(key), 100)
        if val and not is_placeholder_text(val):
            return val
    return None


def _parse_slip_datetime_vn(extracted: Dict[str, Any]) -> Optional[datetime]:
    raw_date = str(extracted.get("slip_date") or "").strip()
    raw_time = str(extracted.get("weigh_out_time") or extracted.get("weigh_in_time") or "").strip()

    # Một số OCR gộp cả ngày giờ vào weigh_out_time / weigh_in_time
    combined_source = raw_time if re.search(r"\d{2,4}[-/.]\d{1,2}[-/.]\d{2,4}", raw_time) else raw_date
    d_obj: Optional[date] = None
    m_iso = re.search(r"(\d{4})[-/](\d{1,2})[-/](\d{1,2})", combined_source)
    if m_iso:
        try:
            d_obj = date(int(m_iso.group(1)), int(m_iso.group(2)), int(m_iso.group(3)))
        except ValueError:
            d_obj = None
    if d_obj is None:
        m_vn = re.search(r"(\d{1,2})[-/.](\d{1,2})[-/.](\d{4})", combined_source)
        if m_vn:
            try:
                d_obj = date(int(m_vn.group(3)), int(m_vn.group(2)), int(m_vn.group(1)))
            except ValueError:
                d_obj = None
    if d_obj is None or d_obj.year < 2020:
        return None

    hh, mm, ss = 0, 0, 0
    has_time = False
    m_hm = re.search(r"\b(\d{1,2}):(\d{2})(?::(\d{2}))?\b", raw_time)
    if m_hm:
        h_i = int(m_hm.group(1))
        m_i = int(m_hm.group(2))
        s_i = int(m_hm.group(3) or 0)
        if 0 <= h_i <= 23 and 0 <= m_i <= 59 and 0 <= s_i <= 59:
            hh, mm, ss = h_i, m_i, s_i
            has_time = True
    if not has_time:
        return None

    dt = datetime(d_obj.year, d_obj.month, d_obj.day, hh, mm, ss, tzinfo=VN_TZ)
    if dt > datetime.now(VN_TZ) + timedelta(days=2):
        return None
    return dt


def _format_tons_short(val: float) -> str:
    return f"{val:.3f}".rstrip("0").rstrip(".")


def _should_upgrade_ocr_json(existing_ocr: Any, new_extracted: Dict[str, Any], force_overwrite: bool) -> bool:
    if force_overwrite:
        return True
    if not existing_ocr:
        return True
    if isinstance(existing_ocr, str):
        try:
            existing_ocr = json.loads(existing_ocr)
        except Exception:
            return True
    if not isinstance(existing_ocr, dict):
        return True
    if not existing_ocr.get("readable") and new_extracted.get("readable"):
        return True
    # Nếu OCR cũ thiếu khối lượng / số phiếu mà OCR mới đầy đủ hơn -> nâng cấp
    old_score = sum(
        1 for k in ("net_weight_tons", "slip_number", "delivery_order_no", "receiver_name", "plate_number", "product_name")
        if existing_ocr.get(k)
    )
    new_score = sum(
        1 for k in ("net_weight_tons", "slip_number", "delivery_order_no", "receiver_name", "plate_number", "product_name")
        if new_extracted.get(k)
    )
    return new_score > old_score


def apply_slip_ocr_to_order(
    cur,
    order_row: Dict[str, Any],
    extracted: Dict[str, Any],
    *,
    doc_kind: str = "delivery_slip",
    ocr_summary: Optional[str] = None,
    photo_url: Optional[str] = None,
    fallback_time: Optional[datetime] = None,
    base_note: Optional[str] = None,
    set_completed: bool = False,
    force_overwrite_ocr: bool = False,
    find_vehicle_fn: Optional[Callable[[Any, Optional[str]], Optional[dict]]] = None,
) -> Dict[str, Any]:
    """
    Rà soát toàn bộ kết quả OCR phiếu giao hàng / phiếu cân và cập nhật trực tiếp bản ghi `orders`.

    Trả về dict:
        {
            "updated": bool,
            "updated_fields": List[str],
            "changes": Dict[str, {"before": Any, "after": Any}],
            "warnings": List[str],
            "reconcile_summary": str,
        }
    """
    ord_id = int(order_row["id"])
    norm_doc_kind = "weigh_slip" if doc_kind == "weigh_slip" else "delivery_slip"
    is_readable = isinstance(extracted, dict) and bool(extracted.get("readable"))

    set_clauses: List[str] = []
    params: List[Any] = []
    changes: Dict[str, Dict[str, Any]] = {}
    warnings: List[str] = []

    def _record_change(col: str, before: Any, after: Any) -> None:
        changes[col] = {"before": before, "after": after}

    def _add_set(col: str, sql_expr: str, value: Any, *, before: Any = None, track: bool = True) -> None:
        set_clauses.append(f"{col} = {sql_expr}")
        params.append(value)
        if track:
            _record_change(col, before, value)

    # 1. Ảnh & mốc thời gian chứng từ (giữ ảnh/giờ đã có nếu đang tồn tại)
    clean_photo = _clean_text(photo_url, 1000)
    if norm_doc_kind == "weigh_slip" and clean_photo:
        if not _clean_text(order_row.get("weigh_slip_photo_url"), 1000):
            _add_set("weigh_slip_photo_url", "%s", clean_photo, before=order_row.get("weigh_slip_photo_url"))
    if clean_photo:
        if not _clean_text(order_row.get("delivery_slip_photo_url"), 1000):
            _add_set("delivery_slip_photo_url", "%s", clean_photo, before=order_row.get("delivery_slip_photo_url"))

    ocr_dt = _parse_slip_datetime_vn(extracted) if is_readable else None
    slip_ts = fallback_time or ocr_dt
    if norm_doc_kind == "weigh_slip" and slip_ts is not None and not order_row.get("weigh_slip_time"):
        _add_set("weigh_slip_time", "%s", slip_ts, before=None)
    if slip_ts is not None and not order_row.get("delivery_slip_time"):
        _add_set("delivery_slip_time", "%s", slip_ts, before=None)

    # 2. Lưu dữ liệu JSON OCR & tóm tắt (nâng cấp khi bản cũ trống / unreadable / ít thông tin hơn)
    clean_summary = _clean_text(ocr_summary, 500)
    if isinstance(extracted, dict):
        ocr_json_str = json.dumps(extracted, ensure_ascii=False)
        if norm_doc_kind == "weigh_slip":
            if _should_upgrade_ocr_json(order_row.get("weigh_slip_ocr_json"), extracted, force_overwrite_ocr):
                _add_set("weigh_slip_ocr_json", "%s::jsonb", ocr_json_str, before=None, track=False)
                _add_set("weigh_slip_ocr_summary", "%s", clean_summary, before=None, track=False)
            if _should_upgrade_ocr_json(order_row.get("delivery_slip_ocr_json"), extracted, False):
                _add_set("delivery_slip_ocr_json", "%s::jsonb", ocr_json_str, before=None, track=False)
                _add_set("delivery_slip_ocr_summary", "%s", clean_summary, before=None, track=False)
        else:
            if _should_upgrade_ocr_json(order_row.get("delivery_slip_ocr_json"), extracted, force_overwrite_ocr):
                _add_set("delivery_slip_ocr_json", "%s::jsonb", ocr_json_str, before=None, track=False)
                _add_set("delivery_slip_ocr_summary", "%s", clean_summary, before=None, track=False)

    # 3. Nếu OCR không đọc được thì dừng ở bước lưu JSON/ảnh, tuyệt đối không sửa trường nghiệp vụ
    ext_plate_candidate: Optional[str] = None
    if is_readable:
        for w in extracted.get("verification_warnings") or []:
            w_txt = _clean_text(w, 220)
            if w_txt and w_txt not in warnings:
                warnings.append(w_txt)

        # 3a. Số phiếu cân / mã giao hàng -> weigh_slip_code
        cur_slip_code = _clean_text(order_row.get("weigh_slip_code"), 100)
        new_slip_code = select_best_slip_code(extracted)
        if not cur_slip_code and new_slip_code:
            _add_set("weigh_slip_code", "%s", new_slip_code, before=order_row.get("weigh_slip_code"))

        # 3b. Khối lượng thực giao -> weigh_slip_tonnage (luôn đơn vị tấn)
        ocr_net_tons = extract_ocr_net_tons(extracted)
        cur_weigh_raw = _to_float(order_row.get("weigh_slip_tonnage"))
        if cur_weigh_raw is None or cur_weigh_raw <= 0:
            if ocr_net_tons is not None:
                _add_set("weigh_slip_tonnage", "%s", ocr_net_tons, before=order_row.get("weigh_slip_tonnage"))
        elif cur_weigh_raw > 500.0:
            norm_existing_tons = normalize_tonnage_to_tons(cur_weigh_raw)
            target_tons = ocr_net_tons if ocr_net_tons is not None else norm_existing_tons
            if target_tons is not None:
                _add_set("weigh_slip_tonnage", "%s", target_tons, before=cur_weigh_raw)
                if norm_existing_tons is not None and ocr_net_tons is not None and abs(norm_existing_tons - ocr_net_tons) > 0.05:
                    warnings.append(
                        f"KL phiếu cân trước lưu {cur_weigh_raw:g} kg ({_format_tons_short(norm_existing_tons)} tấn), "
                        f"phiếu giao đọc được {_format_tons_short(ocr_net_tons)} tấn"
                    )
        else:
            if ocr_net_tons is not None and abs(cur_weigh_raw - ocr_net_tons) > 0.05:
                warnings.append(
                    f"Chênh lệch KL: phiếu cân lưu {_format_tons_short(cur_weigh_raw)} tấn, "
                    f"phiếu giao đọc được {_format_tons_short(ocr_net_tons)} tấn"
                )

        # 3c. Khối lượng đơn (cargo_weight_tons):
        # - Thiếu hoặc lỗi legacy kg > 500: luôn điền/chuẩn hóa.
        # - Với phiếu giao Bước 4 (delivery_slip) đọc rõ & tin cậy: cập nhật lại theo số tấn thực giao
        #   để bảng Đơn hàng hiển thị đúng khối lượng thực tế (vẫn giữ nguyên weigh_slip_tonnage B2 để đối chiếu).
        cur_cargo_raw = _to_float(order_row.get("cargo_weight_tons"))
        ocr_conf = _to_float(extracted.get("confidence"))
        can_sync_delivered_cargo = (
            norm_doc_kind == "delivery_slip"
            and ocr_net_tons is not None
            and 1.0 <= ocr_net_tons <= 120.0
            and (ocr_conf is None or ocr_conf >= 0.6)
        )
        if cur_cargo_raw is None or cur_cargo_raw <= 0:
            if ocr_net_tons is not None:
                _add_set("cargo_weight_tons", "%s", ocr_net_tons, before=order_row.get("cargo_weight_tons"))
        elif cur_cargo_raw > 500.0:
            norm_cargo = normalize_tonnage_to_tons(cur_cargo_raw)
            if norm_cargo is not None:
                target_cargo = ocr_net_tons if can_sync_delivered_cargo else norm_cargo
                _add_set("cargo_weight_tons", "%s", target_cargo, before=cur_cargo_raw)
        elif can_sync_delivered_cargo and ocr_net_tons is not None and abs(cur_cargo_raw - ocr_net_tons) > 0.005:
            _add_set("cargo_weight_tons", "%s", ocr_net_tons, before=cur_cargo_raw)

        # 3d. Người / đơn vị nhận hàng -> receiver_name
        cur_receiver = _clean_text(order_row.get("receiver_name"), 150)
        new_receiver = choose_best_receiver_name(extracted)
        if not cur_receiver and new_receiver:
            _add_set("receiver_name", "%s", new_receiver, before=order_row.get("receiver_name"))

        # 3e. Hàng hóa -> product_detail (chỉ điền khi trống để giữ tên ngắn gọn điều phối đặt)
        cur_prod = _clean_text(order_row.get("product_detail"), 255)
        new_prod = _clean_text(extracted.get("product_name"), 255)
        if not cur_prod and new_prod and not is_placeholder_text(new_prod):
            _add_set("product_detail", "%s", new_prod, before=order_row.get("product_detail"))

        # 3f. Điểm nhận / điểm giao: chỉ điền khi đang trống hoặc là chữ giữ chỗ
        cur_pickup = order_row.get("pickup_address")
        new_pickup = _clean_text(extracted.get("sender_name"), 255)
        if is_placeholder_text(cur_pickup) and new_pickup and not is_own_company_name(new_pickup) and not is_placeholder_text(new_pickup):
            _add_set("pickup_address", "%s", new_pickup, before=cur_pickup)

        cur_delivery = order_row.get("delivery_address")
        new_delivery = _clean_text(extracted.get("delivery_address"), 255)
        if is_placeholder_text(cur_delivery) and new_delivery and len(new_delivery) >= 4 and not is_placeholder_text(new_delivery):
            _add_set("delivery_address", "%s", new_delivery, before=cur_delivery)

        # 3g. Biển số xe / tài xế (dành cho đơn waiting tự tạo chưa gán xe hoặc tài xế ngoài)
        cur_plate = _clean_text(order_row.get("assigned_vehicle_plate"), 20)
        ocr_plate = _clean_text(extracted.get("plate_number"), 20)
        ocr_trailer = _clean_text(extracted.get("trailer_number"), 20)
        if cur_plate:
            if (ocr_plate or ocr_trailer) and not _plates_loosely_match(ocr_plate, ocr_trailer, cur_plate):
                msg = f"Biển số trên phiếu ({ocr_plate or ocr_trailer}) khác biển số gán đơn ({cur_plate})"
                if not any("Biển số trên phiếu" in w for w in warnings):
                    warnings.append(msg)
        elif ocr_plate:
            matched_veh = None
            if find_vehicle_fn is not None:
                try:
                    matched_veh = find_vehicle_fn(cur, ocr_plate)
                except Exception:
                    matched_veh = None
            if matched_veh and matched_veh.get("plate_number"):
                canonical_plate = str(matched_veh["plate_number"]).strip()[:20]
                _add_set("assigned_vehicle_plate", "%s", canonical_plate, before=order_row.get("assigned_vehicle_plate"))
                if not order_row.get("assigned_driver_id") and matched_veh.get("default_driver_id"):
                    _add_set(
                        "assigned_driver_id",
                        "%s",
                        matched_veh["default_driver_id"],
                        before=order_row.get("assigned_driver_id"),
                    )
            else:
                ext_plate_candidate = ocr_plate

        # 3h. Cảnh báo chữ ký nhận & ghi chú đa phiếu
        if extracted.get("receiver_signed") is False:
            warnings.append("Phiếu chưa thấy chữ ký bên nhận hàng")
        raw_ocr_note = _clean_text(extracted.get("note"), 240)
        if raw_ocr_note:
            norm_note = strip_vi_accents(raw_ocr_note)
            if any(kw in norm_note for kw in ("2 phieu", "3 phieu", "hai phieu", "ba phieu", "chenh", "khac nhau")):
                warnings.append(raw_ocr_note)

    # 4. Cập nhật ghi chú delivery_slip_note (nối cảnh báo đối soát nếu chưa có)
    cur_note = str(order_row.get("delivery_slip_note") or "").strip()
    note_to_write: Optional[str] = None
    if not cur_note and (base_note or "").strip():
        note_to_write = str(base_note).strip()
    else:
        note_to_write = cur_note

    if warnings:
        warn_tag = f"[Rà soát phiếu: {'; '.join(warnings[:4])}]"
        if warn_tag not in (note_to_write or ""):
            if note_to_write:
                note_to_write = f"{note_to_write}\n{warn_tag}"
            else:
                note_to_write = warn_tag
    if note_to_write and note_to_write != cur_note:
        _add_set("delivery_slip_note", "%s", note_to_write[:1500], before=cur_note or None, track=bool(base_note or warnings))

    # 5. Chuyển Hoàn thành nếu được yêu cầu (luồng Zalo OA phiếu hợp lệ khớp đơn mở)
    if set_completed and str(order_row.get("status") or "").strip().lower() not in ("completed", "delivered", "cancelled"):
        set_clauses.append("status = 'completed'")
        _record_change("status", order_row.get("status"), "completed")

    # 6. Thực thi UPDATE chính trên bảng orders
    if set_clauses:
        set_clauses.append("updated_at = CURRENT_TIMESTAMP")
        sql = f"UPDATE orders SET {', '.join(set_clauses)} WHERE id = %s"
        params.append(ord_id)
        cur.execute(sql, tuple(params))

    # 7. Với biển số xe ngoài không nằm trong bảng vehicles: dùng SAVEPOINT để an toàn với cả schema có/không FK
    if ext_plate_candidate:
        try:
            cur.execute("SAVEPOINT sp_slip_ext_plate")
            cur.execute(
                "UPDATE orders SET assigned_vehicle_plate = %s, updated_at = CURRENT_TIMESTAMP WHERE id = %s",
                (ext_plate_candidate, ord_id),
            )
            cur.execute("RELEASE SAVEPOINT sp_slip_ext_plate")
            _record_change("assigned_vehicle_plate", order_row.get("assigned_vehicle_plate"), ext_plate_candidate)
            warnings.append(f"Biển số xe ngoài ({ext_plate_candidate}) chưa có trong danh mục xe nội bộ")
        except Exception:
            try:
                cur.execute("ROLLBACK TO SAVEPOINT sp_slip_ext_plate")
            except Exception:
                pass
            ext_warn = f"Biển số xe ngoài trên phiếu: {ext_plate_candidate} (chưa có trong danh mục xe nội bộ)"
            if ext_warn not in warnings:
                warnings.append(ext_warn)

    updated_fields = list(changes.keys())
    summary_parts: List[str] = []
    if updated_fields:
        label_map = {
            "weigh_slip_code": "số phiếu",
            "weigh_slip_tonnage": "KL phiếu cân (tấn)",
            "cargo_weight_tons": "KL đơn (tấn)",
            "receiver_name": "người nhận",
            "product_detail": "hàng hóa",
            "pickup_address": "điểm nhận",
            "delivery_address": "điểm giao",
            "assigned_vehicle_plate": "biển số xe",
            "assigned_driver_id": "tài xế",
            "delivery_slip_photo_url": "ảnh phiếu giao",
            "weigh_slip_photo_url": "ảnh phiếu cân",
            "delivery_slip_time": "giờ giao",
            "weigh_slip_time": "giờ cân",
            "delivery_slip_note": "ghi chú rà soát",
            "status": "trạng thái",
        }
        summary_parts.append(
            "Đã cập nhật: " + ", ".join(label_map.get(f, f) for f in updated_fields)
        )
    if warnings:
        summary_parts.append("Lưu ý: " + "; ".join(warnings[:3]))

    return {
        "updated": bool(set_clauses or ("assigned_vehicle_plate" in changes)),
        "updated_fields": updated_fields,
        "changes": changes,
        "warnings": warnings,
        "reconcile_summary": " | ".join(summary_parts),
    }
