"""
Module đóng dấu watermark thông tin (Số tấn, Thời điểm giao hàng, Tọa độ GPS, Địa chỉ)
vào chân ảnh chụp Bước 4 (phiếu giao hàng) trước khi upload lên nhóm Zalo OA.

Thiết kế:
- Nối thêm dải banner nền xanh đậm (#0B1F3A) kèm vạch nhấn vàng (#F5A400) ngay BÊN DƯỚI ảnh gốc
  để tuyệt đối không che khuất chữ ký khách hàng, con dấu hay số liệu viết tay trên phiếu giao hàng.
- Giữ nguyên tệp ảnh gốc trên ổ đĩa (chỉ xuất bản sao `<stem>_zalo_wm.jpg`) để phục vụ OCR lại & lưu trữ đối soát.
- Tự động xoay đúng chiều theo EXIF (`ImageOps.exif_transpose`) và dùng font Unicode hỗ trợ đầy đủ dấu tiếng Việt.
"""

from __future__ import annotations

import os
import re
from datetime import datetime, timedelta, timezone
from typing import Any, Dict, List, Optional, Tuple

from PIL import Image, ImageDraw, ImageFont, ImageOps

from slip_reconciliation_module import (
    extract_ocr_net_tons,
    is_placeholder_text,
    normalize_tonnage_to_tons,
)

VN_TZ = timezone(timedelta(hours=7))

_FONT_BOLD_CANDIDATES = (
    "/opt/ai_agent/api.saomai/backend/fonts/BeVietnamPro-Bold.ttf",
    "/usr/share/fonts/dejavu/DejaVuSans-Bold.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
    "/usr/share/fonts/liberation/LiberationSans-Bold.ttf",
    "/usr/share/fonts/truetype/liberation/LiberationSans-Bold.ttf",
)

_FONT_REGULAR_CANDIDATES = (
    "/opt/ai_agent/api.saomai/backend/fonts/BeVietnamPro-Regular.ttf",
    "/usr/share/fonts/dejavu/DejaVuSans.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
    "/usr/share/fonts/liberation/LiberationSans-Regular.ttf",
    "/usr/share/fonts/truetype/liberation/LiberationSans-Regular.ttf",
)

_BG_COLOR = (11, 31, 58)        # #0B1F3A - Navy Sao Mai
_ACCENT_COLOR = (245, 164, 0)   # #F5A400 - Amber Sao Mai
_LABEL_COLOR = (185, 198, 218)  # #B9C6DA - Slate nhạt
_VALUE_WHITE = (255, 255, 255)


def _resolve_font_path(candidates: Tuple[str, ...]) -> Optional[str]:
    base_dir = os.path.dirname(os.path.abspath(__file__))
    local_app_fonts = os.path.abspath(
        os.path.join(base_dir, "..", "app_tai_xe", "assets", "fonts")
    )
    extra: List[str] = []
    if candidates is _FONT_BOLD_CANDIDATES:
        extra.append(os.path.join(local_app_fonts, "BeVietnamPro-Bold.ttf"))
    else:
        extra.append(os.path.join(local_app_fonts, "BeVietnamPro-Regular.ttf"))
    for path in (*candidates, *extra):
        if os.path.isfile(path):
            return path
    return None


def _load_font(size: int, *, bold: bool = False):
    candidates = _FONT_BOLD_CANDIDATES if bold else _FONT_REGULAR_CANDIDATES
    font_path = _resolve_font_path(candidates)
    if font_path:
        try:
            return ImageFont.truetype(font_path, size=size)
        except Exception:
            pass
    try:
        return ImageFont.load_default(size=size)
    except TypeError:
        return ImageFont.load_default()


def format_vn_tonnage_label(tons_value: Optional[float]) -> str:
    """Định dạng số tấn chuẩn tiếng Việt, khớp phong cách tin nhắn Zalo OA (vd: '34,32 tấn (34.320 kg)')."""
    if tons_value is None or tons_value <= 0:
        return "Chưa xác định"
    tons_rounded = round(float(tons_value), 3)
    tons_txt = f"{tons_rounded:.2f}".rstrip("0").rstrip(".") if abs(tons_rounded * 100 - round(tons_rounded * 100)) < 1e-6 else f"{tons_rounded:.3f}".rstrip("0").rstrip(".")
    tons_vi = tons_txt.replace(".", ",")
    kg_val = int(round(tons_rounded * 1000.0))
    kg_vi = f"{kg_val:,}".replace(",", ".")
    return f"{tons_vi} tấn ({kg_vi} kg)"


def format_gps_label(
    gps_lat: Optional[float],
    gps_lng: Optional[float],
    gps_accuracy: Optional[float] = None,
) -> str:
    """Định dạng tọa độ GPS thập phân để khách hàng/điều phối sao chép thẳng vào Google Maps."""
    if gps_lat is None or gps_lng is None:
        return "Chưa có tọa độ"
    try:
        lat_f = float(gps_lat)
        lng_f = float(gps_lng)
    except (TypeError, ValueError):
        return "Chưa có tọa độ"
    if lat_f == 0.0 and lng_f == 0.0:
        return "Chưa có tọa độ"
    coord = f"{lat_f:.6f}, {lng_f:.6f}"
    if gps_accuracy is not None:
        try:
            acc_f = float(gps_accuracy)
            if acc_f > 0:
                return f"{coord} (±{int(round(acc_f))} m)"
        except (TypeError, ValueError):
            pass
    return coord


def format_delivered_at_label(
    delivered_at: Any = None,
    *,
    ocr_extracted: Optional[Dict[str, Any]] = None,
) -> str:
    """Định dạng thời điểm giao hàng theo múi giờ Việt Nam (HH:MM dd/mm/YYYY), tránh lệch +7 giờ."""
    if delivered_at is not None:
        dt: Optional[datetime] = None
        if isinstance(delivered_at, datetime):
            dt = delivered_at
        elif isinstance(delivered_at, str) and delivered_at.strip():
            try:
                dt = datetime.fromisoformat(delivered_at.strip().replace("Z", "+00:00"))
            except ValueError:
                dt = None
        if dt is not None:
            if dt.tzinfo is None:
                local_tz = datetime.now().astimezone().tzinfo or VN_TZ
                dt = dt.replace(tzinfo=local_tz)
            return dt.astimezone(VN_TZ).strftime("%H:%M %d/%m/%Y")

    if isinstance(ocr_extracted, dict) and ocr_extracted.get("readable"):
        s_date = str(ocr_extracted.get("slip_date") or "").strip()
        s_time = str(ocr_extracted.get("weigh_out_time") or ocr_extracted.get("weigh_in_time") or "").strip()
        if s_date and s_time and s_date not in s_time:
            return f"{s_time} {s_date}"
        if s_time:
            return s_time
        if s_date:
            return s_date
    return "Chưa xác định"


def resolve_delivery_address(
    *,
    order_delivery_address: Any = None,
    ocr_extracted: Optional[Dict[str, Any]] = None,
    max_len: int = 220,
) -> Optional[str]:
    """Ưu tiên địa chỉ giao trên đơn hàng; nếu trống/giữ chỗ thì lấy địa chỉ đọc từ OCR phiếu."""
    candidates = [order_delivery_address]
    if isinstance(ocr_extracted, dict) and ocr_extracted.get("readable"):
        candidates.append(ocr_extracted.get("delivery_address"))
    for raw in candidates:
        if raw is None:
            continue
        cleaned = re.sub(r"\s+", " ", str(raw)).strip()
        if not cleaned or is_placeholder_text(cleaned):
            continue
        if len(cleaned) > max_len:
            cleaned = cleaned[: max_len - 3].rstrip(" ,;-") + "..."
        return cleaned
    return None


def resolve_delivery_slip_tonnage_tons(
    *,
    ocr_extracted: Optional[Dict[str, Any]] = None,
    weigh_slip_tonnage: Any = None,
    cargo_weight_tons: Any = None,
) -> Optional[float]:
    """Ưu tiên lấy số tấn thực tế từ OCR phiếu giao B4 -> KL phiếu cân B2 -> KL đơn (tự chuẩn hóa kg > 500)."""
    if isinstance(ocr_extracted, dict) and ocr_extracted.get("readable"):
        ocr_tons = extract_ocr_net_tons(ocr_extracted)
        if ocr_tons is not None:
            return ocr_tons
    for fallback in (weigh_slip_tonnage, cargo_weight_tons):
        norm = normalize_tonnage_to_tons(fallback)
        if norm is not None:
            return norm
    return None


def resolve_local_upload_file(upload_dir: str, photo_path: Optional[str]) -> Optional[str]:
    """Ánh xạ an toàn đường dẫn `/uploads/...` sang tệp vật lý trong `upload_dir` (chống path traversal)."""
    raw = (photo_path or "").strip()
    if not raw or raw.startswith("http://") or raw.startswith("https://"):
        return None
    rel = raw.split("?", 1)[0].lstrip("/")
    if rel.startswith("uploads/"):
        rel = rel[len("uploads/"):]
    if not rel:
        return None
    base = os.path.realpath(upload_dir)
    target = os.path.realpath(os.path.join(base, rel))
    if not (target == base or target.startswith(base + os.sep)):
        return None
    return target if os.path.isfile(target) else None


def _text_width(draw: ImageDraw.ImageDraw, text: str, font) -> int:
    bbox = draw.textbbox((0, 0), text, font=font)
    return int(bbox[2] - bbox[0])


def _text_height(draw: ImageDraw.ImageDraw, text: str, font) -> int:
    bbox = draw.textbbox((0, 0), text, font=font)
    return int(bbox[3] - bbox[1])


def _fit_font_pair(
    draw: ImageDraw.ImageDraw,
    max_text_width: int,
    rows: List[Tuple[str, str]],
    initial_size: int,
) -> Tuple[Any, Any, int]:
    """Thu nhỏ cỡ chữ vừa khít bề ngang ảnh nếu ảnh hẹp để không bao giờ tràn/cắt chữ."""
    size = initial_size
    while size >= 12:
        f_label = _load_font(size, bold=False)
        f_val = _load_font(size, bold=True)
        fits = True
        for label, value in rows:
            if _text_width(draw, label, f_label) + _text_width(draw, value, f_val) > max_text_width:
                fits = False
                break
        if fits:
            return f_label, f_val, size
        size -= 1
    return _load_font(12, bold=False), _load_font(12, bold=True), 12


def _wrap_value_text(draw: ImageDraw.ImageDraw, text: str, font, max_w: int) -> List[str]:
    if _text_width(draw, text, font) <= max_w:
        return [text]
    words = text.split(" ")
    lines: List[str] = []
    cur = ""
    for w in words:
        cand = f"{cur} {w}".strip()
        if not cur or _text_width(draw, cand, font) <= max_w:
            cur = cand
        else:
            lines.append(cur)
            cur = w
    if cur:
        lines.append(cur)
    return lines


def watermark_delivery_slip_image(
    source_path: str,
    *,
    output_path: Optional[str] = None,
    tonnage_tons: Optional[float] = None,
    delivered_at: Any = None,
    gps_lat: Optional[float] = None,
    gps_lng: Optional[float] = None,
    gps_accuracy: Optional[float] = None,
    delivery_address: Optional[str] = None,
    ocr_extracted: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    """
    Tạo bản sao ảnh phiếu giao hàng Bước 4 có đóng dấu dải watermark ở chân ảnh:
    Số tấn, Thời điểm giao hàng, Tọa độ GPS và Địa chỉ giao hàng.
    Trả về dict `{output_path, tonnage_label, delivered_at_label, gps_label, address_label, width, height}`.
    """
    if not source_path or not os.path.isfile(source_path):
        raise FileNotFoundError(f"Không tìm thấy ảnh nguồn để watermark: {source_path}")

    tonnage_label = format_vn_tonnage_label(tonnage_tons)
    delivered_at_label = format_delivered_at_label(delivered_at, ocr_extracted=ocr_extracted)
    gps_label = format_gps_label(gps_lat, gps_lng, gps_accuracy)
    resolved_addr = resolve_delivery_address(
        order_delivery_address=delivery_address,
        ocr_extracted=ocr_extracted,
    )
    address_label = resolved_addr or "Chưa xác định"

    # Không đưa dòng Địa chỉ (thường dài) vào bước tính cỡ chữ để tránh co chữ toàn bộ banner quá nhỏ
    rows: List[Tuple[str, str, Tuple[int, int, int], bool]] = [
        ("Số tấn: ", tonnage_label, _ACCENT_COLOR, True),
        ("Thời điểm giao: ", delivered_at_label, _VALUE_WHITE, True),
        ("GPS: ", gps_label, _VALUE_WHITE, True),
        ("Địa chỉ: ", address_label, _VALUE_WHITE, False),
    ]

    with Image.open(source_path) as raw_im:
        base_im = ImageOps.exif_transpose(raw_im).convert("RGB")
        orig_w, orig_h = base_im.size

        pad_x = max(16, round(orig_w * 0.032))
        pad_y = max(12, round(orig_w * 0.022))
        line_gap = max(6, round(orig_w * 0.012))
        accent_h = max(3, min(8, round(orig_w * 0.006)))
        initial_font = max(15, min(40, round(orig_w * 0.028)))
        max_text_w = max(120, orig_w - pad_x * 2)

        probe_draw = ImageDraw.Draw(base_im)
        font_label, font_val, font_size = _fit_font_pair(
            probe_draw,
            max_text_w,
            [(lbl, val) for lbl, val, _, fit_single in rows if fit_single],
            initial_font,
        )

        # Tính trước chiều cao dải footer (Địa chỉ tự xuống dòng gọn gàng nếu dài)
        rendered_lines: List[Tuple[str, str, Tuple[int, int, int]]] = []
        for lbl, val, color, _ in rows:
            lbl_w = _text_width(probe_draw, lbl, font_label)
            avail_val_w = max(80, max_text_w - lbl_w)
            wrapped = _wrap_value_text(probe_draw, val, font_val, avail_val_w)
            for idx, part in enumerate(wrapped):
                rendered_lines.append((lbl if idx == 0 else " " * 2, part, color))

        sample_bbox = probe_draw.textbbox((0, 0), "Số tấn: Thời điểm giao Địa chỉ 34,32 (±12 m)", font=font_val)
        sample_top = int(sample_bbox[1])
        sample_h = max(int(sample_bbox[3] - sample_bbox[1]), font_size)
        banner_h = accent_h + pad_y * 2 + len(rendered_lines) * sample_h + max(0, len(rendered_lines) - 1) * line_gap

        canvas = Image.new("RGB", (orig_w, orig_h + banner_h), _BG_COLOR)
        canvas.paste(base_im, (0, 0))
        draw = ImageDraw.Draw(canvas)

        # Vạch nhấn amber tách biệt rõ ảnh phiếu gốc và dải thông tin watermark
        draw.rectangle([0, orig_h, orig_w, orig_h + accent_h], fill=_ACCENT_COLOR)

        y = orig_h + accent_h + pad_y
        for lbl, val, val_color in rendered_lines:
            x = pad_x
            text_y = y - sample_top
            if lbl.strip():
                draw.text((x, text_y), lbl, font=font_label, fill=_LABEL_COLOR)
                x += _text_width(draw, lbl, font_label)
            draw.text((x, text_y), val, font=font_val, fill=val_color)
            y += sample_h + line_gap

        if not output_path:
            stem, _ext = os.path.splitext(source_path)
            if stem.endswith("_zalo_wm"):
                output_path = f"{stem}.jpg"
            else:
                output_path = f"{stem}_zalo_wm.jpg"

        os.makedirs(os.path.dirname(os.path.abspath(output_path)), exist_ok=True)
        canvas.save(output_path, format="JPEG", quality=92, subsampling=0, optimize=True)
        out_w, out_h = canvas.size

    return {
        "output_path": output_path,
        "tonnage_label": tonnage_label,
        "delivered_at_label": delivered_at_label,
        "gps_label": gps_label,
        "address_label": address_label,
        "width": out_w,
        "height": out_h,
    }
