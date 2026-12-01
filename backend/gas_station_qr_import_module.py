"""
Module import hàng loạt ảnh Mã QR Cây dầu theo xe từ tệp Excel (.xlsx).

Hỗ trợ mẫu chuẩn `DANH SÁCH MÃ QR ĐỔ DẦU.xlsx` (và các biến thể cột tương đương):
- Cột biển số đầu kéo (`Số Đầu kéo`, `Biển số`, `Biển số xe`, ...)
- Cột số rơ-mooc (`Số Mooc`, `Mooc`, ...)
- Cột tài xế (`Họ và tên`, `Tài xế`, ...) & số điện thoại (`Số điện thoại`, `SĐT`, ...)
- Cột ảnh Mã QR nhúng trực tiếp trong sheet (`Mã QR`)

Lưu ý kỹ thuật:
- Trong Excel, ảnh nhúng dạng TwoCellAnchor thường có mép trên chạm đáy dòng phía trên
  (rowOff sát chiều cao dòng trước). Module tính tọa độ Y theo chiều cao thực tế từng
  dòng (đơn vị EMU, 1 pt = 12700 EMU) và gán ảnh cho dòng có phần chồng lấp dọc lớn nhất,
  đảm bảo khớp 100% đúng biển số xe, không bị lệch dòng.
"""

from __future__ import annotations

import hashlib
import json
import os
import re
import unicodedata
from io import BytesIO
from typing import Any, Callable, Dict, List, Optional, Tuple

from fastapi import Depends, File, Form, HTTPException, UploadFile

MAX_QR_EXCEL_BYTES = 30 * 1024 * 1024  # 30 MB (file 25-60 ảnh QR PNG nhúng)
EMU_PER_POINT = 12700
EMU_PER_PIXEL = 9525
DEFAULT_ROW_HEIGHT_PT = 15.0

_HEADER_ALIASES: Dict[str, Tuple[str, ...]] = {
    "plate": (
        "so dau keo",
        "dau keo",
        "bien so xe",
        "bien so",
        "bien kiem soat",
        "bks",
        "so xe",
        "plate",
        "plate number",
    ),
    "trailer": (
        "so mooc",
        "mooc",
        "so ro mooc",
        "ro mooc",
        "romooc",
        "trailer",
        "trailer number",
    ),
    "driver_name": (
        "ho va ten",
        "ho ten",
        "ten tai xe",
        "tai xe",
        "lai xe",
        "driver",
        "driver name",
    ),
    "driver_phone": (
        "so dien thoai",
        "dien thoai",
        "sdt",
        "phone",
        "driver phone",
    ),
    "qr": (
        "ma qr",
        "qr code",
        "qr",
        "anh qr",
        "hinh qr",
    ),
    "qr_label": (
        "nhan qr",
        "ten ma qr",
        "qr label",
        "qr code label",
    ),
    "note": (
        "ghi chu",
        "note",
    ),
}


def _normalize_text_key(value: Any) -> str:
    if value is None:
        return ""
    text = str(value).strip()
    if not text:
        return ""
    text = text.replace("Đ", "D").replace("đ", "d")
    decomposed = unicodedata.normalize("NFD", text)
    no_accent = "".join(ch for ch in decomposed if unicodedata.category(ch) != "Mn")
    no_accent = re.sub(r"[^a-zA-Z0-9]+", " ", no_accent).strip().lower()
    return no_accent


def _clean_cell_text(value: Any) -> str:
    if value is None:
        return ""
    if isinstance(value, bool):
        return ""
    if isinstance(value, (int, float)):
        if isinstance(value, float) and value.is_integer():
            return str(int(value))
        return str(value).strip()
    return str(value).strip()


def _clean_phone_text(value: Any) -> str:
    raw = _clean_cell_text(value)
    if not raw:
        return ""
    compact = re.sub(r"[\s.\-]+", "", raw)
    # Excel thường làm mất số 0 đầu của SĐT di động VN (còn 9 chữ số bắt đầu bằng 3/5/7/8/9)
    if re.fullmatch(r"[35789]\d{8}", compact):
        return f"0{compact}"
    return raw


def _match_header_field(norm_header: str) -> Optional[str]:
    if not norm_header:
        return None
    for field, aliases in _HEADER_ALIASES.items():
        if norm_header in aliases:
            return field
    for field, aliases in _HEADER_ALIASES.items():
        for alias in aliases:
            if len(alias) >= 4 and alias in norm_header:
                return field
    return None


def _find_header_row(ws) -> Tuple[Optional[int], Dict[str, int]]:
    """Tìm dòng tiêu đề chứa tối thiểu cột biển số (`plate`). Trả về (row_1based, col_map_1based)."""
    max_scan = min(ws.max_row or 0, 25)
    max_col = min(ws.max_column or 0, 30)
    best_row: Optional[int] = None
    best_map: Dict[str, int] = {}

    for r in range(1, max_scan + 1):
        col_map: Dict[str, int] = {}
        for c in range(1, max_col + 1):
            norm = _normalize_text_key(ws.cell(r, c).value)
            field = _match_header_field(norm)
            if field and field not in col_map:
                col_map[field] = c
        if "plate" in col_map and len(col_map) > len(best_map):
            best_row = r
            best_map = col_map
    return best_row, best_map


def _build_row_vertical_bounds(ws, extra_rows: int = 10) -> Dict[int, Tuple[int, int]]:
    """Tính tọa độ (top_emu, bottom_emu) của từng dòng 1-based dựa trên chiều cao thực tế trong Excel."""
    max_r = (ws.max_row or 0) + extra_rows
    bounds: Dict[int, Tuple[int, int]] = {}
    cursor = 0
    for r in range(1, max_r + 1):
        dim = ws.row_dimensions.get(r)
        height_pt = dim.height if (dim is not None and dim.height is not None) else DEFAULT_ROW_HEIGHT_PT
        if height_pt <= 0:
            height_pt = DEFAULT_ROW_HEIGHT_PT
        height_emu = int(round(float(height_pt) * EMU_PER_POINT))
        bounds[r] = (cursor, cursor + height_emu)
        cursor += height_emu
    return bounds


def _detect_or_convert_image(raw_bytes: bytes) -> Tuple[bytes, str]:
    """Xác định phần mở rộng ảnh hợp lệ (.png/.jpg/.webp), hoặc chuyển đổi sang PNG bằng Pillow."""
    if not raw_bytes or len(raw_bytes) < 16:
        raise ValueError("Dữ liệu ảnh trống hoặc quá ngắn")
    if raw_bytes.startswith(b"\x89PNG\r\n\x1a\n"):
        return raw_bytes, ".png"
    if raw_bytes.startswith(b"\xff\xd8\xff"):
        return raw_bytes, ".jpg"
    if raw_bytes[:4] == b"RIFF" and raw_bytes[8:12] == b"WEBP":
        return raw_bytes, ".webp"
    # Chuyển đổi các định dạng ảnh hợp lệ khác (BMP, GIF, TIFF...) sang PNG chuẩn
    from PIL import Image

    im = Image.open(BytesIO(raw_bytes))
    out = BytesIO()
    im.save(out, format="PNG")
    return out.getvalue(), ".png"


def _match_images_to_rows(ws, qr_col: Optional[int] = None) -> Dict[int, Tuple[bytes, str]]:
    """Ánh xạ mỗi ảnh nhúng trong worksheet về đúng số dòng 1-based có phần chồng lấp dọc lớn nhất."""
    images = list(getattr(ws, "_images", []) or [])
    if not images:
        return {}

    row_bounds = _build_row_vertical_bounds(ws, extra_rows=10)
    max_r = max(row_bounds.keys()) if row_bounds else 1

    # (row_1based) -> (score_tuple, raw_bytes, ext)
    # score_tuple ưu tiên: (khớp gần cột QR, tỷ lệ/độ lớn chồng lấp dọc)
    matched: Dict[int, Tuple[Tuple[int, int], bytes, str]] = {}

    for img in images:
        anchor = getattr(img, "anchor", None)
        fr = getattr(anchor, "_from", None)
        if fr is None:
            continue
        from_row = int(fr.row) + 1
        from_col = int(fr.col) + 1
        from_off = int(getattr(fr, "rowOff", 0) or 0)
        if from_row < 1 or from_row > max_r:
            continue

        y_start = row_bounds[from_row][0] + from_off
        to = getattr(anchor, "to", None)
        if to is not None:
            to_row = min(max(int(to.row) + 1, 1), max_r)
            to_off = int(getattr(to, "rowOff", 0) or 0)
            y_end = row_bounds[to_row][0] + to_off
            scan_start = max(1, min(from_row, to_row))
            scan_end = min(max_r, max(from_row, to_row))
        else:
            ext_obj = getattr(anchor, "ext", None)
            cy = int(getattr(ext_obj, "cy", 0) or 0) if ext_obj is not None else 0
            if cy <= 0:
                cy = int(round((getattr(img, "height", 100) or 100) * EMU_PER_PIXEL))
            y_end = y_start + cy
            scan_start = from_row
            scan_end = min(max_r, from_row + 3)

        if y_end <= y_start:
            y_end = y_start + EMU_PER_POINT

        best_row = from_row
        best_overlap = -1
        for r in range(scan_start, scan_end + 1):
            r_top, r_bot = row_bounds[r]
            overlap = min(y_end, r_bot) - max(y_start, r_top)
            if overlap > best_overlap:
                best_overlap = overlap
                best_row = r

        try:
            raw_bytes = img._data()
            img_bytes, ext = _detect_or_convert_image(raw_bytes)
        except Exception:
            continue

        # Ưu tiên ảnh nằm gần cột Mã QR nếu có nhiều ảnh trên cùng 1 dòng
        col_priority = 1
        if qr_col is not None:
            col_dist = abs(from_col - qr_col)
            col_priority = 2 if col_dist == 0 else (1 if col_dist <= 1 else 0)
        score = (col_priority, best_overlap)

        prev = matched.get(best_row)
        if prev is None or score > prev[0]:
            matched[best_row] = (score, img_bytes, ext)

    return {row_num: (payload[1], payload[2]) for row_num, payload in matched.items()}


def parse_gas_station_qr_excel(raw_excel_bytes: bytes) -> Dict[str, Any]:
    """Đọc tệp .xlsx, trích xuất danh sách dòng xe kèm đầy đủ thông tin và ảnh Mã QR từng dòng."""
    import openpyxl

    try:
        wb = openpyxl.load_workbook(BytesIO(raw_excel_bytes), data_only=True)
    except Exception as exc:
        raise ValueError(f"Không đọc được tệp Excel (.xlsx): {exc}") from exc

    chosen_ws = None
    header_row = None
    col_map: Dict[str, int] = {}

    for sheet_name in wb.sheetnames:
        ws = wb[sheet_name]
        h_row, c_map = _find_header_row(ws)
        if h_row is not None and "plate" in c_map:
            chosen_ws = ws
            header_row = h_row
            col_map = c_map
            if getattr(ws, "_images", []):
                break

    if chosen_ws is None or header_row is None:
        raise ValueError(
            "Không tìm thấy dòng tiêu đề hợp lệ trong tệp Excel "
            "(cần có tối thiểu cột 'Số Đầu kéo' hoặc 'Biển số')."
        )

    row_images = _match_images_to_rows(chosen_ws, qr_col=col_map.get("qr"))

    rows: List[Dict[str, Any]] = []
    max_r = chosen_ws.max_row or 0
    for r in range(header_row + 1, max_r + 1):
        plate_raw = _clean_cell_text(chosen_ws.cell(r, col_map["plate"]).value)
        trailer_raw = (
            _clean_cell_text(chosen_ws.cell(r, col_map["trailer"]).value)
            if "trailer" in col_map
            else ""
        )
        driver_name = (
            _clean_cell_text(chosen_ws.cell(r, col_map["driver_name"]).value)
            if "driver_name" in col_map
            else ""
        )
        driver_phone = (
            _clean_phone_text(chosen_ws.cell(r, col_map["driver_phone"]).value)
            if "driver_phone" in col_map
            else ""
        )
        qr_label = (
            _clean_cell_text(chosen_ws.cell(r, col_map["qr_label"]).value)
            if "qr_label" in col_map
            else ""
        )
        note_raw = (
            _clean_cell_text(chosen_ws.cell(r, col_map["note"]).value)
            if "note" in col_map
            else ""
        )
        img_pair = row_images.get(r)

        # Bỏ qua dòng hoàn toàn trống
        if not plate_raw and not trailer_raw and not driver_name and img_pair is None:
            continue

        rows.append(
            {
                "row": r,
                "raw_plate": plate_raw,
                "trailer_number": trailer_raw,
                "driver_name": driver_name,
                "driver_phone": driver_phone,
                "qr_label": qr_label,
                "note_raw": note_raw,
                "image_bytes": img_pair[0] if img_pair else None,
                "image_ext": img_pair[1] if img_pair else None,
            }
        )

    return {
        "sheet_name": chosen_ws.title,
        "header_row": header_row,
        "columns_detected": sorted(col_map.keys()),
        "total_images_in_sheet": len(getattr(chosen_ws, "_images", []) or []),
        "matched_images_count": sum(1 for item in rows if item["image_bytes"] is not None),
        "rows": rows,
    }


def parse_gas_station_ids(raw_ids: str) -> List[int]:
    """Phân tích danh sách gas_station_ids từ chuỗi comma-separated ('1,3') hoặc JSON array ('[1,3]')."""
    text = (raw_ids or "").strip()
    if not text:
        return []
    values: List[Any]
    if text.startswith("["):
        try:
            parsed = json.loads(text)
            if not isinstance(parsed, list):
                raise ValueError("Danh sách cây dầu không hợp lệ")
            values = parsed
        except Exception as exc:
            raise ValueError(f"Định dạng danh sách cây dầu không hợp lệ: {exc}") from exc
    else:
        values = [part.strip() for part in text.split(",") if part.strip()]

    result: List[int] = []
    for v in values:
        try:
            sid = int(str(v).strip())
        except (TypeError, ValueError) as exc:
            raise ValueError(f"Mã cây dầu không hợp lệ: {v}") from exc
        if sid > 0 and sid not in result:
            result.append(sid)
    return result


def _save_qr_image_dedup(upload_dir: str, image_bytes: bytes, ext: str) -> str:
    """Lưu ảnh QR theo mã băm SHA-256 để tránh nhân bản file rác khi áp dụng cho nhiều cây dầu."""
    digest = hashlib.sha256(image_bytes).hexdigest()[:20]
    qr_subdir = os.path.join(upload_dir, "gas_station_qr")
    os.makedirs(qr_subdir, exist_ok=True)
    filename = f"qr_{digest}{ext}"
    target_path = os.path.join(qr_subdir, filename)
    if not os.path.exists(target_path):
        with open(target_path, "wb") as fh:
            fh.write(image_bytes)
    return f"/uploads/gas_station_qr/{filename}"


def _build_qr_note_and_label(
    *,
    plate: str,
    trailer_number: str,
    driver_name: str,
    driver_phone: str,
    explicit_label: str,
    explicit_note: str,
) -> Tuple[str, Optional[str]]:
    if explicit_label:
        label = explicit_label[:150]
    elif trailer_number:
        label = f"QR {plate} ({trailer_number})"[:150]
    else:
        label = f"QR {plate}"[:150]

    note_parts: List[str] = []
    if trailer_number:
        note_parts.append(f"Mooc: {trailer_number}")
    if driver_name:
        note_parts.append(f"Tài xế: {driver_name}")
    if driver_phone:
        note_parts.append(f"SĐT: {driver_phone}")
    if explicit_note:
        note_parts.append(explicit_note)
    note_text = " | ".join(note_parts) if note_parts else None
    return label, note_text


def register_gas_station_qr_import_routes(
    app,
    *,
    get_db: Callable,
    get_current_user: Callable,
    require_qr_manager: Callable,
    find_vehicle_fn: Callable,
    upload_dir: str,
):
    """Đăng ký endpoint POST /api/v1/gas-station-qr-codes/import-excel lên FastAPI app."""

    @app.post("/api/v1/gas-station-qr-codes/import-excel")
    async def import_gas_station_qr_excel(
        file: UploadFile = File(...),
        gas_station_ids: str = Form(...),
        current_user: dict = Depends(get_current_user),
    ):
        require_qr_manager(current_user)

        filename = (file.filename or "").strip()
        if not filename.lower().endswith(".xlsx"):
            raise HTTPException(
                status_code=400,
                detail="Hệ thống chỉ hỗ trợ tệp Excel định dạng .xlsx có nhúng ảnh Mã QR.",
            )

        try:
            station_ids = parse_gas_station_ids(gas_station_ids)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc))
        if not station_ids:
            raise HTTPException(
                status_code=400,
                detail="Vui lòng chọn ít nhất 01 cây dầu để áp dụng Mã QR.",
            )

        raw_bytes = await file.read()
        if not raw_bytes:
            raise HTTPException(status_code=400, detail="Tệp Excel trống.")
        if len(raw_bytes) > MAX_QR_EXCEL_BYTES:
            raise HTTPException(
                status_code=413,
                detail="Kích thước tệp Excel vượt quá giới hạn 30MB.",
            )

        try:
            parsed = parse_gas_station_qr_excel(raw_bytes)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc))

        rows = parsed["rows"]
        if not rows:
            raise HTTPException(
                status_code=400,
                detail="Không tìm thấy dòng dữ liệu phương tiện nào trong tệp Excel.",
            )

        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute(
                "SELECT id, name, address FROM gas_stations WHERE id = ANY(%s) ORDER BY id ASC",
                (station_ids,),
            )
            found_stations = list(cur.fetchall() or [])
            if not found_stations:
                raise HTTPException(
                    status_code=404,
                    detail="Không tìm thấy cây dầu hợp lệ trong danh sách đã chọn.",
                )
            valid_station_ids = [int(s["id"]) for s in found_stations]
            stations_meta = [
                {
                    "id": int(s["id"]),
                    "name": (s.get("name") or f"Trạm #{s['id']}").strip(),
                    "address": (s.get("address") or "").strip(),
                }
                for s in found_stations
            ]

            actor = current_user.get("full_name") or current_user.get("username") or "manager"
            inserted = 0
            updated = 0
            skipped = 0
            skipped_details: List[str] = []
            errors: List[str] = []
            items_preview: List[Dict[str, Any]] = []
            unique_vehicles_imported = 0

            for item in rows:
                row_num = item["row"]
                raw_plate = (item["raw_plate"] or "").strip()
                if not raw_plate:
                    skipped += 1
                    skipped_details.append(f"Dòng {row_num}: Thiếu biển số xe (Số Đầu kéo)")
                    continue

                img_bytes = item["image_bytes"]
                img_ext = item["image_ext"]
                if not img_bytes or not img_ext:
                    skipped += 1
                    skipped_details.append(
                        f"Dòng {row_num} ({raw_plate}): Không tìm thấy ảnh Mã QR nhúng tương ứng"
                    )
                    continue

                # Chuẩn hóa biển số theo bảng vehicles nếu trùng khớp
                canonical_plate = raw_plate.upper()
                try:
                    v_info = find_vehicle_fn(cur, raw_plate)
                    if v_info and v_info.get("plate_number"):
                        canonical_plate = str(v_info["plate_number"]).strip()
                except Exception:
                    pass

                try:
                    qr_image_url = _save_qr_image_dedup(upload_dir, img_bytes, img_ext)
                except Exception as save_err:
                    errors.append(f"Dòng {row_num} ({canonical_plate}): Lỗi lưu ảnh QR ({save_err})")
                    continue

                trailer_num = item["trailer_number"] or None
                driver_name = item["driver_name"] or None
                driver_phone = item["driver_phone"] or None
                qr_label, qr_note = _build_qr_note_and_label(
                    plate=canonical_plate,
                    trailer_number=item["trailer_number"],
                    driver_name=item["driver_name"],
                    driver_phone=item["driver_phone"],
                    explicit_label=item["qr_label"],
                    explicit_note=item["note_raw"],
                )

                row_saved = False
                for sid in valid_station_ids:
                    cur.execute(
                        """SELECT id FROM gas_station_vehicle_qr_codes
                           WHERE gas_station_id = %s AND plate_number = %s""",
                        (sid, canonical_plate),
                    )
                    existed = cur.fetchone() is not None
                    cur.execute(
                        """INSERT INTO gas_station_vehicle_qr_codes
                               (gas_station_id, plate_number, qr_image_url, qr_code_label,
                                note, trailer_number, excel_driver_name, excel_driver_phone,
                                is_active, updated_by, updated_at)
                           VALUES (%s, %s, %s, %s, %s, %s, %s, %s, TRUE, %s, CURRENT_TIMESTAMP)
                           ON CONFLICT (gas_station_id, plate_number) DO UPDATE SET
                               qr_image_url = EXCLUDED.qr_image_url,
                               qr_code_label = EXCLUDED.qr_code_label,
                               note = EXCLUDED.note,
                               trailer_number = COALESCE(EXCLUDED.trailer_number, gas_station_vehicle_qr_codes.trailer_number),
                               excel_driver_name = COALESCE(EXCLUDED.excel_driver_name, gas_station_vehicle_qr_codes.excel_driver_name),
                               excel_driver_phone = COALESCE(EXCLUDED.excel_driver_phone, gas_station_vehicle_qr_codes.excel_driver_phone),
                               is_active = TRUE,
                               updated_by = EXCLUDED.updated_by,
                               updated_at = CURRENT_TIMESTAMP""",
                        (
                            sid,
                            canonical_plate,
                            qr_image_url,
                            qr_label,
                            qr_note,
                            trailer_num,
                            driver_name,
                            driver_phone,
                            actor,
                        ),
                    )
                    if existed:
                        updated += 1
                    else:
                        inserted += 1
                    row_saved = True

                if row_saved:
                    unique_vehicles_imported += 1
                    if len(items_preview) < 100:
                        items_preview.append(
                            {
                                "row": row_num,
                                "plate_number": canonical_plate,
                                "raw_plate": raw_plate,
                                "trailer_number": item["trailer_number"],
                                "driver_name": item["driver_name"],
                                "driver_phone": item["driver_phone"],
                                "qr_image_url": qr_image_url,
                            }
                        )

            conn.commit()
            return {
                "success": True,
                "sheet_name": parsed["sheet_name"],
                "stations": stations_meta,
                "station_count": len(stations_meta),
                "total_excel_rows": len(rows),
                "matched_images": parsed["matched_images_count"],
                "vehicles_imported": unique_vehicles_imported,
                "inserted": inserted,
                "updated": updated,
                "skipped": skipped,
                "skipped_details": skipped_details[:50],
                "errors": errors[:50],
                "items_preview": items_preview,
            }
        except HTTPException:
            conn.rollback()
            raise
        except Exception as exc:
            conn.rollback()
            raise HTTPException(
                status_code=400,
                detail=f"Lỗi import Mã QR từ Excel: {exc}",
            )
        finally:
            cur.close()
            conn.close()
