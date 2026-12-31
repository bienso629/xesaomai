"""Module tự động đọc & bóc tách yêu cầu đặt chuyến (số xe, số tấn, sản phẩm, biển số)
từ tin nhắn khách hàng gửi trong các nhóm Zalo OA theo Phụ lục 01 Hợp đồng (Mục 3 & Mục 9)
và Đặc tả App Tài xế & Điều phối (Mục 2).
"""

from __future__ import annotations

import json
import re
import unicodedata
from datetime import date, datetime, timedelta, timezone
from typing import Any, Callable, Dict, List, Optional, Set, Tuple

from fastapi import Body, Depends, FastAPI, HTTPException, Query
from pydantic import BaseModel

VN_TZ = timezone(timedelta(hours=7))


# ---------------------------------------------------------------------------
# 1. CẤU TRÚC BẢNG CSDL LƯU YÊU CẦU ĐẶT CHUYẾN TỪ NHÓM ZALO OA
# ---------------------------------------------------------------------------

ZALO_ORDER_REQUESTS_DDL = [
    """
    CREATE TABLE IF NOT EXISTS zalo_oa_order_requests (
        id SERIAL PRIMARY KEY,
        message_id INT UNIQUE REFERENCES zalo_oa_group_messages(id) ON DELETE CASCADE,
        group_id VARCHAR(64) NOT NULL,
        group_name VARCHAR(255),
        customer_id INT REFERENCES customers(id) ON DELETE SET NULL,
        customer_code VARCHAR(80),
        customer_name VARCHAR(255),
        sender_id VARCHAR(64),
        sender_name VARCHAR(255),
        raw_text TEXT NOT NULL,
        clean_text TEXT NOT NULL,
        vehicle_count INT,
        code_count INT,
        tonnage_per_vehicle DOUBLE PRECISION,
        total_tonnage DOUBLE PRECISION,
        product_hint VARCHAR(150),
        brand_hint VARCHAR(80),
        matched_product_id INT REFERENCES products(id) ON DELETE SET NULL,
        transport_type_hint VARCHAR(30) DEFAULT 'INTERNAL',
        vehicle_plate_hint VARCHAR(50),
        delivery_date_hint DATE,
        schedule_note VARCHAR(255),
        confidence VARCHAR(20) DEFAULT 'high',
        status VARCHAR(24) DEFAULT 'pending',
        created_order_ids JSONB DEFAULT '[]'::jsonb,
        handled_by_id INT REFERENCES users(id) ON DELETE SET NULL,
        handled_by_name VARCHAR(150),
        handled_note TEXT,
        handled_at TIMESTAMP WITH TIME ZONE,
        message_sent_at TIMESTAMP WITH TIME ZONE,
        created_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP,
        updated_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
    )
    """,
    "CREATE INDEX IF NOT EXISTS ix_zalo_order_req_status_sent ON zalo_oa_order_requests(status, message_sent_at DESC)",
    "CREATE INDEX IF NOT EXISTS ix_zalo_order_req_group_id ON zalo_oa_order_requests(group_id)",
]


# ---------------------------------------------------------------------------
# 2. TIỆN ÍCH XỬ LÝ CHUỖI & NHẬN DIỆN NGỮ NGHĨA TIẾNG VIỆT
# ---------------------------------------------------------------------------

_MENTION_RE = re.compile(r"\[@[^\]]+\]")
_PHONE_RE = re.compile(r"\b0\d{2,3}[\s.\-]?\d{3}[\s.\-]?\d{3,4}\b")
_DATE_FULL_RE = re.compile(r"\b(\d{1,2})[/\-](\d{1,2})(?:[/\-](\d{2,4}))?\b")
_DATE_RANGE_RE = re.compile(
    r"\btừ\s+\d{1,2}\s*[-–]\s*(\d{1,2})[/\-](\d{1,2})(?:[/\-](\d{2,4}))?\b",
    re.IGNORECASE,
)
_CLOCK_TIME_RE = re.compile(
    r"(?<!\d)(\d{1,2})\s*(?:h\d{0,2}|:\d{2}|giờ)(?!\w)",
    re.IGNORECASE,
)
_MOOC_PLATE_RE = re.compile(
    r"\b\d{2}\s*R[M]?\s*[-.\s]?\s*\d{4,5}\b",
    re.IGNORECASE,
)
_TRACTOR_PLATE_RE = re.compile(
    r"\b(\d{2}[A-HJ-NP-Z])\s*[-.\s]?\s*(\d{3})\s*[.\s]?\s*(\d{2})\b",
    re.IGNORECASE,
)
_CEMENT_GRADE_RE = re.compile(
    r"\bpcb\s*(?:bfs)?\s*\d{2}\s*(?:bfs|cn|ms)?\b",
    re.IGNORECASE,
)
_LOCATION_NUMBER_RE = re.compile(
    r"\b(?:ql|quốc\s*lộ|km|trạm|tram|cổng|đường|quận|q\.?|tuyến|line|da|dự\s*án)\s*\d+[a-z]?\b",
    re.IGNORECASE,
)
_PRICE_RE = re.compile(
    r"(?:\b\d+\s*(?:k|nghìn|ngàn|đ|vnd)\s*(?:/|\s+1\s+|\s+một\s+)\s*(?:tấn|tan|t|xe)\b|\b(?:ck|chuyển\s*khoản|thanh\s*toán)\s+\d+\s*(?:tr|triệu|tỷ|k)\b)",
    re.IGNORECASE,
)

# Danh sách tên hiển thị thường gặp của nhân sự nội bộ Sao Mai trong nhóm Zalo
_BUILTIN_INTERNAL_SENDERS = {
    "zalo oa sao mai",
    "he thong nhom",
    "hoang quan",
    "vu hoang quan",
    "nguyen van tan",
    "tan dieu phoi",
    "tan dieu phoi sao mai",
    "trieu thi hue",
    "thu hien",
}


def _strip_accents(s: str) -> str:
    if not s:
        return ""
    s_norm = unicodedata.normalize("NFD", s)
    no_mark = "".join(ch for ch in s_norm if unicodedata.category(ch) != "Mn")
    return no_mark.replace("đ", "d").replace("Đ", "D")


def _clean_display_text(raw: str) -> str:
    """Làm sạch tag [@id] của Zalo để hiển thị dễ đọc trên màn hình Điều phối."""
    if not raw:
        return ""
    cleaned = _MENTION_RE.sub(" ", raw)
    lines = []
    for ln in cleaned.splitlines():
        compact = re.sub(r"[ \t]+", " ", ln).strip()
        if compact:
            lines.append(compact)
    return "\n".join(lines)


def _coerce_vn_dt(val: Any) -> Optional[datetime]:
    if val is None:
        return None
    if isinstance(val, datetime):
        if val.tzinfo is None:
            return val.replace(tzinfo=VN_TZ)
        return val.astimezone(VN_TZ)
    if isinstance(val, str):
        s = val.strip()
        if not s:
            return None
        try:
            dt = datetime.fromisoformat(s.replace("Z", "+00:00"))
            return dt.astimezone(VN_TZ) if dt.tzinfo else dt.replace(tzinfo=VN_TZ)
        except Exception:
            return None
    return None


def _normalize_tractor_plate(prefix: str, mid3: str, last2: str) -> str:
    return f"{prefix.upper()}-{mid3}.{last2}"


def _is_internal_staff_sender(
    sender_name: str,
    extra_staff_names: Optional[Set[str]] = None,
) -> bool:
    norm = _strip_accents((sender_name or "").strip()).lower()
    norm = re.sub(r"\s+", " ", norm)
    if not norm:
        return False
    if "dieu phoi" in norm or "zalo oa" in norm:
        return True
    if norm in _BUILTIN_INTERNAL_SENDERS:
        return True
    if extra_staff_names and norm in extra_staff_names:
        return True
    return False


def _detect_product_and_brand(text_lower: str, ascii_lower: str) -> Tuple[Optional[str], Optional[str], Optional[str]]:
    """Nhận diện gợi ý mặt hàng, thương hiệu nhà máy và nhóm sản phẩm (TRO_BAY / XI_MANG_ROI / XI_MANG_BAO / XI_LO_CAO)."""
    brand: Optional[str] = None
    if "insee" in ascii_lower or "insse" in ascii_lower or "thi vai" in ascii_lower or "nhon trach" in ascii_lower or "hon chong" in ascii_lower:
        brand = "Insee"
    elif "ha tien" in ascii_lower:
        brand = "Hà Tiên"
    elif "cam pha" in ascii_lower:
        brand = "Cẩm Phả"
    elif re.search(r"\bscg\b", ascii_lower):
        brand = "SCG"
    elif "nghi son" in ascii_lower:
        brand = "Nghi Sơn"
    elif "holcim" in ascii_lower:
        brand = "Holcim"

    grade_m = re.search(r"\b(pcb\s*(?:bfs)?\s*\d{2}\s*(?:bfs|cn|ms)?)\b", ascii_lower, re.I)
    grade_label = re.sub(r"\s+", "", grade_m.group(1)).upper() if grade_m else None

    if "tro bay" in ascii_lower or re.search(r"\btro\b", ascii_lower):
        return ("Tro bay", brand, "TRO_BAY")

    if "50kg" in ascii_lower or "xi mang bao" in ascii_lower or "dong bao" in ascii_lower or "quick cast" in ascii_lower:
        label = "Xi măng bao"
        if brand:
            label = f"{label} {brand}"
        return (label, brand, "XI_MANG_BAO")

    if ("xi lo cao" in ascii_lower or "xi hạt" in text_lower or "xi tro" in ascii_lower) and "xi mang" not in ascii_lower:
        return ("Xỉ lò cao", brand, "XI_LO_CAO")

    has_cement = (
        "xi mang" in ascii_lower
        or "xe mang" in ascii_lower
        or re.search(r"\bxm\b", ascii_lower)
        or re.search(r"\bxi\b", ascii_lower)
        or grade_label is not None
        or brand is not None
        or "easy flow" in ascii_lower
        or "stable soil" in ascii_lower
    )
    if has_cement:
        parts = ["Xi măng"]
        if grade_label:
            parts.append(grade_label)
        if brand:
            parts.append(brand)
        return (" ".join(parts), brand, "XI_MANG_ROI")

    return (None, brand, None)


def _extract_delivery_date(raw_text: str, ascii_lower: str, base_dt: Optional[datetime]) -> Optional[date]:
    ref_date = (base_dt or datetime.now(VN_TZ)).date()
    # Ưu tiên ngày cụ thể dd/mm(/yyyy) trong câu đặt hàng
    range_m = _DATE_RANGE_RE.search(raw_text)
    for m in _DATE_FULL_RE.finditer(raw_text):
        if range_m and m.start() >= range_m.start() and m.end() <= range_m.end():
            continue
        day_v = int(m.group(1))
        mon_v = int(m.group(2))
        yr_raw = m.group(3)
        if day_v == 24 and mon_v == 24:
            continue
        if not (1 <= day_v <= 31 and 1 <= mon_v <= 12):
            continue
        if yr_raw:
            yr_v = int(yr_raw)
            if yr_v < 100:
                yr_v += 2000
        else:
            yr_v = ref_date.year
        try:
            return date(yr_v, mon_v, day_v)
        except ValueError:
            continue

    if re.search(r"\b(?:ngay\s+mai|sáng\s+mai|sang\s+mai|chieu\s+mai| tối\s+mai|mai)\b", ascii_lower):
        return ref_date + timedelta(days=1)
    if re.search(r"\b(?:hom\s+nay|chieu\s+nay|toi\s+nay|sang\s+nay|khuya\s+nay)\b", ascii_lower):
        return ref_date
    return None


def parse_zalo_customer_order_text(
    text_content: Optional[str],
    *,
    sender_name: str = "",
    direction: str = "incoming",
    sent_at: Optional[datetime] = None,
    internal_staff_names: Optional[Set[str]] = None,
) -> Optional[Dict[str, Any]]:
    """Phân tích tin nhắn văn bản trong nhóm Zalo OA để bóc tách yêu cầu đặt hàng của khách.

    Trả về `None` nếu tin nhắn là tin hội thoại thông thường, tin trả lời của Điều phối Sao Mai,
    báo cáo biên bản giao nhận (BBGN), báo giá hoặc câu hỏi kiểm tra tiến độ xe.
    """
    if (direction or "incoming").strip().lower() != "incoming":
        return None
    if not text_content or not text_content.strip():
        return None

    if _is_internal_staff_sender(sender_name, internal_staff_names):
        return None

    clean_text = _clean_display_text(text_content)
    if len(clean_text) < 4:
        return None

    text_lower = clean_text.lower()
    ascii_lower = _strip_accents(clean_text).lower()

    # 1. Loại trừ tin tự động của OA, BBGN, báo giá, chuyển khoản hoặc phản hồi mã số của điều phối
    if clean_text.startswith("[CẬP NHẬT GIAO HÀNG") or "[cập nhật giao hàng" in text_lower:
        return None
    if re.search(r"\bbbgn\b|bien\s+ban\s+giao\s+nhan", ascii_lower):
        return None
    if _PRICE_RE.search(text_lower) or "gia van chuyen" in ascii_lower or "thanh toan them" in ascii_lower:
        return None
    # Tin chỉ chứa cặp "Biển số : Mã số" hoặc chuỗi mã số cách bằng dấu /
    if re.fullmatch(r"[\s0-9A-Za-z.\-:/|]+", clean_text) and not re.search(r"\b(xe|tan|ma|dat|cap|lay)\b", ascii_lower):
        return None
    if re.fullmatch(r"(?:\s*\d{2}[A-Z][-\s.]?\d{3,5}[.\s]?\d{0,2}\s*:\s*[\d\-]+\s*[|\n]?)+", clean_text, re.I):
        return None

    # Loại trừ tin than phiền / giải thích / hỏi thăm trạng thái xe không phải đặt hàng
    non_order_phrases = (
        "ko hua chac",
        "khong hua",
        "nha may dang qua tai",
        "khong giao kip",
        "hon 12 tieng",
        "10 den 12 tieng",
        "12h den 15 tieng",
        "chien dich 60 ngay dem",
        "chi noi cho da mom",
        "bao nhieu tan vay",
        "muon ve dau",
        "da lay hang chua",
        "den dau roi",
        "toi dau r",
        "toi chua a",
        "ve chua em",
        "ve chua a",
        "lay xi xong chua",
        "khi nao ve",
        "dang bom xe",
        "bql kcn nhac nho",
    )
    if any(p in ascii_lower for p in non_order_phrases):
        return None

    # Câu tổng kết lửng lơ ("tổng là 3 xe") ngay sau tin đặt chính, không có hành động/sản phẩm/ngày
    if re.fullmatch(r"[\s,.!]*tong\s+(?:la|cong)?\s*\d{1,2}\s*xe[\s,.!]*", ascii_lower):
        return None

    # 2. Tách biển số xe khách tự chở (nếu có) trước khi mask chuỗi
    plates_found: List[str] = []
    text_no_mooc = _MOOC_PLATE_RE.sub(" <MOOC> ", clean_text)
    for pm in _TRACTOR_PLATE_RE.finditer(text_no_mooc):
        p_prefix = pm.group(1).upper()
        if p_prefix.endswith("R"):
            continue
        norm_p = _normalize_tractor_plate(p_prefix, pm.group(2), pm.group(3))
        if norm_p not in plates_found:
            plates_found.append(norm_p)
    vehicle_plate_hint = plates_found[0] if plates_found else None

    # 3. Kiểm tra dấu hiệu Ý ĐỊNH ĐẶT CHUYẾN / XIN CẤP MÃ / KẾ HOẠCH NHẬP HÀNG
    strong_intent_patterns = [
        r"\bdon\s+dat\s+hang\b",
        r"\bke\s+hoach\s+(?:nhap|xi|lay|giao|cap)\b",
        r"\b(?:cho\s+(?:e|em|a|anh|c|chi)\s+dat|(?:e|em|a|anh|c|chi|ben\s+em|ben\s+a)\s+dat|dat\s+them|dat\s+hang)\b",
        r"\bxin\s+cap\b",
        r"\bcap\s+cho\s+xe\b",
        r"\bcap\s*\d{1,2}\s*ma\b",
        r"\bcho\s+(?:e|em|a|anh|c|chi)\s+\d{1,2}\s*ma\b",
        r"\blay\s+(?:cho\s+xe\s+nay\s+)?\d{1,2}\s*(?:xe|ma)\b",
        r"\blen\s+(?:ms|ma)\s+giup\b",
        r"\b(?:nhap|ve|giao)\s+(?:dum|gium|giup)\b",
        r"\b(?:dky|dang\s+ky)\s+cho\s+(?:e|em|a|anh)\b",
        r"\bngay\s+mai\s+\d{1,2}\s*xe\b.*\bnua\b",
        r"(?:^|\n|\|)\s*\+\s*\d{1,2}\s*(?:h\d{0,2}|:\d{2})?\s*[:\-]?\s*\d{1,2}\s*(?:xe|\(\s*\d+\s*(?:tan|t)\s*/\s*xe\s*\))",
        r"(?:^|\n|\|)\s*\+\s*\d{1,2}\s*xe\s+[a-z0-9\s]+\bve\s+tram\b",
        r"\bngay\s+\d{1,2}[/\-]\d{1,2}(?:[/\-]\d{2,4})?\s*:\s*.*\b\d{1,2}\s*xe\b",
    ]
    has_intent = any(re.search(pat, ascii_lower) for pat in strong_intent_patterns)
    if not has_intent:
        return None

    # Nếu kết thúc bằng dấu '?' mà không có từ khóa đặt rõ ràng thì bỏ qua
    if "?" in clean_text and not re.search(r"\b(don\s+dat\s+hang|ke\s+hoach|xin\s+cap|cap\s+cho\s+xe|cho\s+\w+\s+dat)\b", ascii_lower):
        return None

    # 4. Mask các thực thể số không phải sản lượng (mention, SĐT, ngày, giờ, biển số, mác xi măng, trạm/km)
    masked = text_no_mooc
    masked = _TRACTOR_PLATE_RE.sub(" <PLATE> ", masked)
    masked = _PHONE_RE.sub(" <PHONE> ", masked)
    masked = _DATE_RANGE_RE.sub(" <DATERANGE> ", masked)
    masked = _DATE_FULL_RE.sub(" <DATE> ", masked)
    masked = _CEMENT_GRADE_RE.sub(" <GRADE> ", masked)
    masked = _LOCATION_NUMBER_RE.sub(" <LOCNUM> ", masked)
    masked = _CLOCK_TIME_RE.sub(" <TIME> ", masked)
    masked_ascii = _strip_accents(masked).lower()

    vehicle_count: Optional[int] = None
    code_count: Optional[int] = None
    tonnage_per_vehicle: Optional[float] = None
    total_tonnage: Optional[float] = None

    def _to_float(num_str: str) -> Optional[float]:
        try:
            v = float(num_str.replace(",", "."))
            return v if 1.0 <= v <= 5000.0 else None
        except Exception:
            return None

    # 4.1. Trường hợp "+ <TIME>: 3 (40 tấn/xe)"
    slot_per_veh = re.findall(
        r"(?:<time>|\+)\s*[:\-]?\s*(\d{1,2})\s*\(\s*(\d+(?:[.,]\d+)?)\s*(?:tan|t)\s*/\s*xe\s*\)",
        masked_ascii,
    )
    if slot_per_veh:
        vehicle_count = sum(int(m[0]) for m in slot_per_veh)
        tonnage_per_vehicle = _to_float(slot_per_veh[0][1])

    # 4.2. Tổng số xe tường minh: "Tổng cộng 06 xe", "Tổng 8xe"
    tot_veh_m = re.search(r"\btong(?:\s+cong|\s+la)?\s*[:\-]?\s*(\d{1,2})\s*xe\b", masked_ascii)
    if tot_veh_m:
        v = int(tot_veh_m.group(1))
        if 1 <= v <= 50:
            vehicle_count = v

    # 4.3. Số lượng xe tường minh: "số lượng : 1 xe"
    if vehicle_count is None:
        sl_veh_m = re.search(r"\bso\s+luong\s*[:\-]?\s*(\d{1,2})\s*xe\b", masked_ascii)
        if sl_veh_m:
            v = int(sl_veh_m.group(1))
            if 1 <= v <= 50:
                vehicle_count = v

    # 4.4. Đếm các cụm "<N> xe" (loại trừ "mỗi xe", "1 xe chờ", "/xe")
    if vehicle_count is None:
        # Kiểm tra kiểu liệt kê thứ tự "xe 1: ... | xe 2: ..."
        enum_indices = [int(x) for x in re.findall(r"\bxe\s+(\d{1,2})\s*[:;]", masked_ascii)]
        if len(enum_indices) >= 2 and min(enum_indices) == 1 and max(enum_indices) <= 20:
            vehicle_count = max(enum_indices)

    if vehicle_count is None:
        # Bỏ qua mệnh đề kể chuyện ngày hôm qua (vd: "tối hôm qua đc 1 xe sáng nay chạy gần hết")
        ascii_for_veh = re.sub(
            r"\b(?:toi\s+|chieu\s+|sang\s+|ngay\s+)?hom\s+qua\b[^,.\n|]{0,45}?\b\d{1,2}\s*xe\b",
            " ",
            masked_ascii,
        )
        xe_matches = re.findall(r"(?<!/\s)(?<!/)(?<!moi\s)\b(\d{1,2})\s*xe\b", ascii_for_veh)
        valid_xe = [int(x) for x in xe_matches if 1 <= int(x) <= 30]
        if valid_xe:
            # Chỉ cộng gộp khi là danh sách nhiều dòng dấu '+' hoặc nhiều khung giờ '<time> ... N xe'
            slot_xe = re.findall(r"<time>\s*[:\-]?\s*(\d{1,2})\s*xe\b", ascii_for_veh)
            plus_xe = re.findall(r"\+\s*(\d{1,2})\s*xe\b", ascii_for_veh)
            if len(slot_xe) >= 2:
                vehicle_count = sum(int(x) for x in slot_xe if 1 <= int(x) <= 30)
            elif len(plus_xe) >= 2:
                vehicle_count = sum(int(x) for x in plus_xe if 1 <= int(x) <= 30)
            else:
                vehicle_count = valid_xe[0]

    # 4.5. Bóc tách số "mã" (cấp X mã / lấy X mã)
    ma_matches = re.findall(r"\b(?:cap|lay|cho\s+(?:e|em|a|anh|c|chi))\s+(?:cho\s+xe\s+<plate>\s*)?(\d{1,2})\s*ma\b", masked_ascii)
    if not ma_matches:
        ma_matches = re.findall(r"(?<!moi\sxe\s)\b(\d{1,2})\s*ma\b", masked_ascii)
    valid_ma = [int(x) for x in ma_matches if 1 <= int(x) <= 30]
    if valid_ma:
        code_count = valid_ma[0]
        per_veh_ma = re.search(r"\bmoi\s+xe\s+(\d{1,2})\s*ma\b", masked_ascii)
        if vehicle_count is None:
            if per_veh_ma and int(per_veh_ma.group(1)) > 0:
                # Mỗi mã lệnh tương ứng 1 đơn lấy hàng trên hệ thống
                vehicle_count = code_count
            else:
                vehicle_count = code_count

    # 4.6. Trường hợp khách đăng ký nhiều biển số xe ("Xe 51C-63554 | Xe 50H-91830 | Anh dky cho em luôn")
    if vehicle_count is None and plates_found:
        vehicle_count = len(plates_found)

    # 4.7. Trường hợp đặt 1 xe không ghi chữ số ("mai nhập dùm e xe tro bay")
    if vehicle_count is None and re.search(r"\b(?:nhap|lay|ve|giao)\s+(?:dum|gium|giup)\s+(?:e|em|a|anh)?\s*xe\b", masked_ascii):
        vehicle_count = 1

    # 5. Bóc tách SỐ TẤN (tonnage_per_vehicle & total_tonnage)
    # 5.1. Định dạng "<M> tấn/xe"
    if tonnage_per_vehicle is None:
        per_v_m = re.search(r"\b(\d+(?:[.,]\d+)?)\s*(?:tan|t)\s*/\s*xe\b", masked_ascii)
        if per_v_m:
            tonnage_per_vehicle = _to_float(per_v_m.group(1))

    # 5.2. Định dạng "Số lượng: 60 tấn" / "Tổng: 120 tấn"
    tot_t_m = re.search(r"\b(?:so\s+luong|tong(?:\s+cong|\s+khoi\s+luong)?)\s*[:\-]?\s*(\d+(?:[.,]\d+)?)\s*(?:tan|t)\b", masked_ascii)
    if tot_t_m:
        total_tonnage = _to_float(tot_t_m.group(1))

    # 5.3. Các cụm "<M> tấn" hoặc "<M>t" đi kèm xe/mã/ngoặc đơn
    ton_candidates = [
        _to_float(m.group(1))
        for m in re.finditer(r"(?<![a-z0-9])(\d{1,4}(?:[.,]\d+)?)\s*(?:tan\b|t\b)", masked_ascii)
    ]
    ton_values = [t for t in ton_candidates if t is not None and 5.0 <= t <= 2000.0]

    if ton_values:
        if total_tonnage is not None:
            smaller = [t for t in ton_values if abs(t - total_tonnage) > 0.01 and t < total_tonnage]
            if smaller and tonnage_per_vehicle is None:
                tonnage_per_vehicle = smaller[0]
            elif tonnage_per_vehicle is None and vehicle_count and vehicle_count > 0:
                tonnage_per_vehicle = round(total_tonnage / vehicle_count, 2)
        elif tonnage_per_vehicle is not None:
            if vehicle_count and vehicle_count > 0:
                total_tonnage = round(tonnage_per_vehicle * vehicle_count, 2)
            else:
                total_tonnage = tonnage_per_vehicle
        else:
            # Nếu mọi dòng đều lặp cùng 1 mức tấn (vd 6 dòng "01 xe xi măng 30t") hoặc 1 mức chuẩn (20..55 tấn)
            first_t = ton_values[0]
            if len(set(ton_values)) == 1 and first_t <= 60.0:
                tonnage_per_vehicle = first_t
                if vehicle_count and vehicle_count > 0:
                    total_tonnage = round(first_t * vehicle_count, 2)
                else:
                    vehicle_count = 1
                    total_tonnage = first_t
            elif first_t > 60.0:
                total_tonnage = first_t
                if vehicle_count and vehicle_count > 0:
                    tonnage_per_vehicle = round(first_t / vehicle_count, 2)
            else:
                tonnage_per_vehicle = first_t
                if vehicle_count and vehicle_count > 0:
                    total_tonnage = round(first_t * vehicle_count, 2)
                else:
                    total_tonnage = first_t
    elif tonnage_per_vehicle is not None and total_tonnage is None:
        total_tonnage = round(tonnage_per_vehicle * (vehicle_count or 1), 2)

    # Phải bóc được ít nhất số lượng xe/mã hoặc số tấn thì mới coi là yêu cầu đặt hàng hợp lệ
    if not vehicle_count and not total_tonnage and not tonnage_per_vehicle:
        return None

    product_hint, brand_hint, product_category_code = _detect_product_and_brand(text_lower, ascii_lower)
    delivery_date = _extract_delivery_date(clean_text, ascii_lower, sent_at)

    # Tóm tắt ngắn lịch giao/ghi chú (khung giờ, trạm, số mã)
    note_parts: List[str] = []
    if code_count:
        note_parts.append(f"Xin cấp {code_count} mã")
    if len(plates_found) > 1:
        note_parts.append("Xe: " + ", ".join(plates_found[:4]))
    time_slots = re.findall(r"\b\d{1,2}\s*(?:h\d{0,2}|:\d{2})\b", clean_text, re.I)
    if time_slots:
        uniq_slots = list(dict.fromkeys(s.strip() for s in time_slots))[:6]
        note_parts.append("Khung giờ: " + ", ".join(uniq_slots))
    schedule_note = " • ".join(note_parts)[:250] if note_parts else None

    transport_type_hint = "CUSTOMER_SELF" if vehicle_plate_hint else "INTERNAL"
    confidence = "high" if (vehicle_count and (tonnage_per_vehicle or total_tonnage or product_hint)) else "medium"

    return {
        "clean_text": clean_text,
        "vehicle_count": vehicle_count,
        "code_count": code_count,
        "tonnage_per_vehicle": tonnage_per_vehicle,
        "total_tonnage": total_tonnage,
        "product_hint": product_hint,
        "brand_hint": brand_hint,
        "product_category_code": product_category_code,
        "transport_type_hint": transport_type_hint,
        "vehicle_plate_hint": vehicle_plate_hint,
        "delivery_date_hint": delivery_date,
        "schedule_note": schedule_note,
        "confidence": confidence,
    }


# ---------------------------------------------------------------------------
# 3. ĐỐI CHIẾU KHÁCH HÀNG & SẢN PHẨM THEO GROUP_ID ZALO OA
# ---------------------------------------------------------------------------

def _load_internal_staff_names(cur) -> Set[str]:
    names: Set[str] = set(_BUILTIN_INTERNAL_SENDERS)
    try:
        cur.execute(
            """SELECT DISTINCT u.full_name
               FROM users u
               JOIN user_roles ur ON ur.user_id = u.id
               JOIN roles r ON r.id = ur.role_id
               WHERE LOWER(COALESCE(r.code, r.name, '')) IN ('admin', 'manager', 'dispatcher', 'mechanic')
                 AND COALESCE(TRIM(u.full_name), '') <> ''"""
        )
        for row in cur.fetchall():
            fn = _strip_accents((row.get("full_name") or "").strip()).lower()
            fn = re.sub(r"\s+", " ", fn)
            if fn:
                names.add(fn)
    except Exception:
        pass
    return names


def _resolve_customer_and_product_for_group(
    cur,
    group_id: str,
    parsed: Dict[str, Any],
) -> Tuple[Optional[Dict[str, Any]], Optional[int], str]:
    """Từ group_id Zalo OA + gợi ý mặt hàng/thương hiệu, chọn khách hàng và product_id khớp nhất."""
    gid = (group_id or "").strip()
    cur.execute(
        """SELECT id, code, name, product_code, pickup_location_name, delivery_location_name
           FROM customers
           WHERE is_active = TRUE
             AND COALESCE(source, 'manual') <> 'zalo_oa'
             AND zalo_group_id = %s
           ORDER BY id ASC""",
        (gid,),
    )
    linked_customers = [dict(r) for r in cur.fetchall()]

    cat_code = parsed.get("product_category_code")
    brand = (parsed.get("brand_hint") or "").strip().lower()
    raw_ascii = _strip_accents(parsed.get("clean_text") or "").lower()

    best_cust: Optional[Dict[str, Any]] = None
    if linked_customers:
        best_score = -999
        for c in linked_customers:
            score = 0
            c_code_l = _strip_accents((c.get("code") or "")).lower()
            c_prod_l = _strip_accents((c.get("product_code") or "")).lower()
            is_tro_cust = c_code_l.startswith("t_") or "tro bay" in c_prod_l

            if cat_code == "TRO_BAY":
                score += 50 if is_tro_cust else -25
            elif cat_code in ("XI_MANG_ROI", "XI_MANG_BAO"):
                score += -30 if is_tro_cust else 20

            if brand == "insee" and ("/i." in c_code_l or "insee" in c_prod_l or "easy flow" in c_prod_l):
                score += 30
            elif brand == "hà tiên" and ("/h." in c_code_l or "pcb40_cn" in c_prod_l or "pcb40_bfs" in c_prod_l):
                score += 30
            elif brand == "cẩm phả" and ("/c." in c_code_l or "cp " in c_prod_l or "4316" in c_prod_l):
                score += 30
            elif brand == "scg" and ("/s." in c_code_l or "scg" in c_prod_l):
                score += 30

            if "bfs" in raw_ascii and "bfs" in (c_code_l + " " + c_prod_l):
                score += 15

            if score > best_score:
                best_score = score
                best_cust = c

    # Đối chiếu product_id từ bảng products
    matched_product_id: Optional[int] = None
    try:
        cur.execute("SELECT id, code, name FROM products ORDER BY id ASC")
        prods = [dict(r) for r in cur.fetchall()]
        if cat_code:
            for p in prods:
                if (p.get("code") or "").strip().upper() == cat_code:
                    matched_product_id = int(p["id"])
                    break
        if matched_product_id is None and prods:
            # Suy từ khách hàng liên kết nếu tin nhắn chỉ ghi "cấp 2 mã"
            if best_cust:
                cp = _strip_accents((best_cust.get("product_code") or "") + " " + (best_cust.get("code") or "")).lower()
                target_code = "TRO_BAY" if ("tro bay" in cp or cp.strip().startswith("t_")) else "XI_MANG_ROI"
                for p in prods:
                    if (p.get("code") or "").strip().upper() == target_code:
                        matched_product_id = int(p["id"])
                        break
            if matched_product_id is None:
                matched_product_id = int(prods[0]["id"])
    except Exception:
        pass

    # Kiểm tra nếu biển số xe nằm trong Đội xe nội bộ Sao Mai thì giữ transport_type = INTERNAL
    transport_hint = parsed.get("transport_type_hint") or "INTERNAL"
    plate_hint = parsed.get("vehicle_plate_hint")
    if plate_hint:
        norm_alnum = re.sub(r"[^A-Z0-9]", "", plate_hint.upper())
        try:
            cur.execute(
                "SELECT plate_number FROM vehicles WHERE REGEXP_REPLACE(UPPER(plate_number), '[^A-Z0-9]', '', 'g') = %s LIMIT 1",
                (norm_alnum,),
            )
            v_row = cur.fetchone()
            if v_row:
                transport_hint = "INTERNAL"
                parsed["vehicle_plate_hint"] = v_row["plate_number"]
        except Exception:
            pass

    return best_cust, matched_product_id, transport_hint


# ---------------------------------------------------------------------------
# 4. GHI NHẬN TỰ ĐỘNG KHI CÓ TIN NHẮN MỚI HOẶC QUÉT LỊCH SỬ
# ---------------------------------------------------------------------------

def _ingest_msg_row_with_cursor(
    cur,
    msg: Dict[str, Any],
    staff_names: Set[str],
    *,
    force_reparse: bool = False,
) -> Optional[int]:
    message_id = int(msg["id"])
    sender_name = (msg.get("sender_name") or msg.get("member_display_name") or "").strip()
    sent_dt = _coerce_vn_dt(msg.get("sent_at") or msg.get("received_at")) or datetime.now(VN_TZ)

    parsed = parse_zalo_customer_order_text(
        msg.get("text_content"),
        sender_name=sender_name,
        direction=msg.get("direction") or "incoming",
        sent_at=sent_dt,
        internal_staff_names=staff_names,
    )
    if not parsed:
        if force_reparse:
            cur.execute(
                "DELETE FROM zalo_oa_order_requests WHERE message_id = %s AND status = 'pending'",
                (message_id,),
            )
        return None

    best_cust, matched_prod_id, transport_hint = _resolve_customer_and_product_for_group(
        cur, msg.get("group_id") or "", parsed
    )
    prod_hint = parsed.get("product_hint")
    if not prod_hint and best_cust and best_cust.get("product_code"):
        prod_hint = str(best_cust["product_code"]).strip()[:150]

    cur.execute(
        """INSERT INTO zalo_oa_order_requests (
               message_id, group_id, group_name,
               customer_id, customer_code, customer_name,
               sender_id, sender_name,
               raw_text, clean_text,
               vehicle_count, code_count, tonnage_per_vehicle, total_tonnage,
               product_hint, brand_hint, matched_product_id,
               transport_type_hint, vehicle_plate_hint,
               delivery_date_hint, schedule_note, confidence,
               message_sent_at, updated_at
           )
           VALUES (
               %s, %s, %s,
               %s, %s, %s,
               %s, %s,
               %s, %s,
               %s, %s, %s, %s,
               %s, %s, %s,
               %s, %s,
               %s, %s, %s,
               %s, CURRENT_TIMESTAMP
           )
           ON CONFLICT (message_id) DO UPDATE SET
               group_name = COALESCE(NULLIF(TRIM(EXCLUDED.group_name), ''), zalo_oa_order_requests.group_name),
               sender_name = COALESCE(NULLIF(TRIM(EXCLUDED.sender_name), ''), zalo_oa_order_requests.sender_name),
               customer_id = COALESCE(zalo_oa_order_requests.customer_id, EXCLUDED.customer_id),
               customer_code = COALESCE(zalo_oa_order_requests.customer_code, EXCLUDED.customer_code),
               customer_name = COALESCE(zalo_oa_order_requests.customer_name, EXCLUDED.customer_name),
               matched_product_id = COALESCE(zalo_oa_order_requests.matched_product_id, EXCLUDED.matched_product_id),
               clean_text = CASE WHEN zalo_oa_order_requests.status = 'pending' THEN EXCLUDED.clean_text ELSE zalo_oa_order_requests.clean_text END,
               vehicle_count = CASE WHEN zalo_oa_order_requests.status = 'pending' THEN EXCLUDED.vehicle_count ELSE zalo_oa_order_requests.vehicle_count END,
               code_count = CASE WHEN zalo_oa_order_requests.status = 'pending' THEN EXCLUDED.code_count ELSE zalo_oa_order_requests.code_count END,
               tonnage_per_vehicle = CASE WHEN zalo_oa_order_requests.status = 'pending' THEN EXCLUDED.tonnage_per_vehicle ELSE zalo_oa_order_requests.tonnage_per_vehicle END,
               total_tonnage = CASE WHEN zalo_oa_order_requests.status = 'pending' THEN EXCLUDED.total_tonnage ELSE zalo_oa_order_requests.total_tonnage END,
               updated_at = CURRENT_TIMESTAMP
           RETURNING id""",
        (
            message_id,
            (msg.get("group_id") or "").strip()[:64],
            (msg.get("group_name") or "").strip()[:255] or None,
            best_cust["id"] if best_cust else None,
            best_cust["code"] if best_cust else None,
            best_cust["name"] if best_cust else None,
            (msg.get("sender_id") or "").strip()[:64] or None,
            sender_name[:255] or None,
            msg.get("text_content") or "",
            parsed["clean_text"],
            parsed.get("vehicle_count"),
            parsed.get("code_count"),
            parsed.get("tonnage_per_vehicle"),
            parsed.get("total_tonnage"),
            prod_hint,
            parsed.get("brand_hint"),
            matched_prod_id,
            transport_hint,
            parsed.get("vehicle_plate_hint"),
            parsed.get("delivery_date_hint"),
            parsed.get("schedule_note"),
            parsed.get("confidence") or "high",
            sent_dt,
        ),
    )
    row = cur.fetchone()
    return int(row["id"]) if row and row.get("id") is not None else None


def _lookup_location_details(cur, loc_name: Optional[str], kind_hint: str) -> Dict[str, Any]:
    name_clean = (loc_name or "").strip()
    if not name_clean:
        return {}
    try:
        cur.execute(
            """SELECT name, address, latitude, longitude, radius_m,
                      delivery_hours, contact_person, phone, mobile
               FROM locations
               WHERE LOWER(TRIM(COALESCE(name, ''))) = LOWER(%s)
                  OR LOWER(TRIM(COALESCE(address, ''))) = LOWER(%s)
               ORDER BY CASE WHEN UPPER(COALESCE(kind, '')) = %s THEN 0 ELSE 1 END, id ASC
               LIMIT 1""",
            (name_clean, name_clean, kind_hint.upper()),
        )
        row = cur.fetchone()
        return dict(row) if row else {}
    except Exception:
        return {}


def _start_of_vn_day(target_date: date) -> datetime:
    return datetime(
        target_date.year,
        target_date.month,
        target_date.day,
        0,
        0,
        0,
        tzinfo=VN_TZ,
    )


def _vn_day_bounds(target_date: Optional[date] = None) -> Tuple[datetime, datetime]:
    day = target_date or datetime.now(VN_TZ).date()
    start = _start_of_vn_day(day)
    return start, start + timedelta(days=1)


def auto_create_waiting_orders_for_request(
    cur,
    request_id: int,
    *,
    max_vehicles: int = 20,
    today_vn: Optional[date] = None,
) -> List[Dict[str, Any]]:
    """Tự động tạo các đơn hàng ở trạng thái 'waiting' (chưa gắn xe & tài xế) từ yêu cầu Zalo OA.

    Chỉ tạo đơn cho tin nhắn phát sinh trong ĐÚNG ngày hiện tại (UTC+7); tuyệt đối không
    tạo bù hoặc tạo lại cho tin nhắn của ngày trước hiện tại.
    Đảm bảo idempotent: khóa dòng FOR UPDATE và bỏ qua nếu yêu cầu đã có đơn trong created_order_ids
    hoặc không còn ở trạng thái 'pending'.
    """
    cur.execute(
        "SELECT * FROM zalo_oa_order_requests WHERE id = %s FOR UPDATE",
        (request_id,),
    )
    req_row = cur.fetchone()
    if not req_row:
        return []
    req = dict(req_row)

    target_today = today_vn or datetime.now(VN_TZ).date()
    msg_dt = _coerce_vn_dt(req.get("message_sent_at") or req.get("created_at"))
    if msg_dt is None or msg_dt.date() != target_today:
        return []

    cur_status = (req.get("status") or "pending").strip().lower()
    if cur_status != "pending":
        return []

    existing = req.get("created_order_ids")
    if isinstance(existing, str):
        try:
            existing = json.loads(existing)
        except Exception:
            existing = []
    if isinstance(existing, list) and len(existing) > 0:
        return []

    raw_veh_count = req.get("vehicle_count")
    try:
        desired_count = int(raw_veh_count) if raw_veh_count is not None else 1
    except Exception:
        desired_count = 1
    if desired_count < 1:
        desired_count = 1
    capped_count = min(desired_count, max(1, int(max_vehicles)))

    ton_per_v = req.get("tonnage_per_vehicle")
    tot_ton = req.get("total_tonnage")
    try:
        cargo_weight: Optional[float] = float(ton_per_v) if ton_per_v is not None else None
    except Exception:
        cargo_weight = None
    if cargo_weight is None and tot_ton is not None:
        try:
            cargo_weight = round(float(tot_ton) / float(desired_count), 2)
        except Exception:
            cargo_weight = None
    if cargo_weight is not None and cargo_weight <= 0:
        cargo_weight = None

    cust_code = (req.get("customer_code") or "").strip() or None
    cust_pickup_name = None
    cust_delivery_name = None
    cust_product_code = None
    cust_contact_person = None
    cust_phone = None
    if cust_code:
        try:
            cur.execute(
                """SELECT code, pickup_location_name, delivery_location_name, product_code,
                          contact_person, phone
                   FROM customers
                   WHERE code = %s
                   LIMIT 1""",
                (cust_code,),
            )
            crow = cur.fetchone()
            if crow:
                cust_pickup_name = (crow.get("pickup_location_name") or "").strip() or None
                cust_delivery_name = (crow.get("delivery_location_name") or "").strip() or None
                cust_product_code = (crow.get("product_code") or "").strip() or None
                cust_contact_person = (crow.get("contact_person") or "").strip() or None
                cust_phone = (crow.get("phone") or "").strip() or None
        except Exception:
            pass

    brand_hint = (req.get("brand_hint") or "").strip() or None
    group_name = (req.get("group_name") or "").strip() or None
    group_id = (req.get("group_id") or "").strip()[:100] or None

    pickup_address = (
        cust_pickup_name
        or (f"Nhà máy {brand_hint}" if brand_hint else None)
        or "Chờ cập nhật điểm nhận"
    )
    delivery_address = (
        cust_delivery_name
        or group_name
        or "Chờ cập nhật điểm giao"
    )

    pickup_loc = _lookup_location_details(cur, cust_pickup_name, "PICKUP")
    delivery_loc = _lookup_location_details(cur, cust_delivery_name, "DELIVERY")

    factory_code = (cust_code or brand_hint or group_name or "ZALO_OA")[:50]
    transport_type = (req.get("transport_type_hint") or "INTERNAL").strip().upper()
    if transport_type not in ("INTERNAL", "RENTAL", "CUSTOMER_SELF"):
        transport_type = "INTERNAL"
    initial_status = "completed" if transport_type == "CUSTOMER_SELF" else "waiting"

    prod_base = (req.get("product_hint") or cust_product_code or "").strip()
    sched_note = (req.get("schedule_note") or "").strip()
    deliv_date = req.get("delivery_date_hint")
    detail_parts: List[str] = []
    if prod_base:
        detail_parts.append(prod_base)
    if deliv_date:
        try:
            detail_parts.append(f"Giao {deliv_date.strftime('%d/%m/%Y')}")
        except Exception:
            pass
    if sched_note:
        detail_parts.append(sched_note)
    product_detail = " | ".join(detail_parts)[:255] or None

    receiver_name = (
        (delivery_loc.get("contact_person") or "").strip()
        or cust_contact_person
        or None
    )
    if receiver_name:
        receiver_name = receiver_name[:150]
    receiver_phone = (
        (delivery_loc.get("phone") or delivery_loc.get("mobile") or "").strip()
        or cust_phone
        or None
    )
    if receiver_phone:
        receiver_phone = receiver_phone[:50]
    delivery_hours = (delivery_loc.get("delivery_hours") or "").strip()[:100] or None

    ref_dt = _coerce_vn_dt(req.get("message_sent_at") or req.get("created_at")) or datetime.now(VN_TZ)
    day_tag = ref_dt.strftime("%d%m")

    created_orders: List[Dict[str, Any]] = []
    order_entries: List[Dict[str, Any]] = []

    # Tách toàn bộ biển số đã phát hiện từ tin nhắn / vehicle_plate_hint để tự động gắn vào đơn hàng
    candidate_plates: List[str] = []
    raw_hint_plate = (req.get("vehicle_plate_hint") or "").strip()
    if raw_hint_plate:
        candidate_plates.append(raw_hint_plate)
    raw_msg_text = (req.get("clean_text") or "").strip()
    if raw_msg_text:
        text_no_mooc = _MOOC_PLATE_RE.sub(" <MOOC> ", raw_msg_text)
        for pm in _TRACTOR_PLATE_RE.finditer(text_no_mooc):
            p_prefix = pm.group(1).upper()
            if p_prefix.endswith("R"):
                continue
            norm_p = _normalize_tractor_plate(p_prefix, pm.group(2), pm.group(3))
            if norm_p and norm_p not in candidate_plates:
                candidate_plates.append(norm_p)

    for idx in range(1, capped_count + 1):
        suffix = f"-{idx:02d}" if capped_count > 1 else ""
        order_code = f"ZLO-{day_tag}-R{request_id}{suffix}"[:50]
        assigned_plate: Optional[str] = None
        assigned_driver_id: Optional[int] = None
        if idx - 1 < len(candidate_plates):
            assigned_plate = candidate_plates[idx - 1]
        elif len(candidate_plates) == 1:
            assigned_plate = candidate_plates[0]
        if assigned_plate:
            norm_alnum = re.sub(r"[^A-Z0-9]", "", assigned_plate.upper())
            try:
                cur.execute(
                    """SELECT plate_number, default_driver_id
                       FROM vehicles
                       WHERE REGEXP_REPLACE(UPPER(plate_number), '[^A-Z0-9]', '', 'g') = %s
                       LIMIT 1""",
                    (norm_alnum,),
                )
                v_match = cur.fetchone()
                if v_match:
                    assigned_plate = v_match["plate_number"]
                    assigned_driver_id = v_match.get("default_driver_id")
            except Exception:
                pass

        order_status = (
            "completed"
            if transport_type == "CUSTOMER_SELF"
            else ("assigned" if assigned_plate else initial_status)
        )
        cur.execute(
            """INSERT INTO orders (
                   order_code, customer_code, factory_code, product_id, product_detail,
                   transport_type, customer_group_id,
                   pickup_address, pickup_lat, pickup_lng, pickup_radius_m,
                   delivery_address, delivery_lat, delivery_lng, delivery_radius_m,
                   receiver_name, receiver_phone, delivery_hours,
                   assigned_vehicle_plate, assigned_driver_id,
                   cargo_weight_tons, status
               )
               VALUES (
                   %s, %s, %s, %s, %s,
                   %s, %s,
                   %s, %s, %s, %s,
                   %s, %s, %s, %s,
                   %s, %s, %s,
                   %s, %s,
                   %s, %s
               )
               ON CONFLICT (order_code) DO NOTHING
               RETURNING *""",
            (
                order_code,
                cust_code,
                factory_code,
                req.get("matched_product_id"),
                product_detail,
                transport_type,
                group_id,
                pickup_address,
                pickup_loc.get("latitude"),
                pickup_loc.get("longitude"),
                pickup_loc.get("radius_m"),
                delivery_address,
                delivery_loc.get("latitude"),
                delivery_loc.get("longitude"),
                delivery_loc.get("radius_m"),
                receiver_name,
                receiver_phone,
                delivery_hours,
                assigned_plate,
                assigned_driver_id,
                cargo_weight,
                order_status,
            ),
        )
        created_row = cur.fetchone()
        if not created_row:
            continue
        created_dict = dict(created_row)
        created_orders.append(created_dict)
        order_entries.append(
            {
                "id": created_dict.get("id"),
                "order_code": created_dict.get("order_code") or order_code,
                "vehicle_plate": created_dict.get("assigned_vehicle_plate") or "",
                "cargo_weight_tons": created_dict.get("cargo_weight_tons"),
                "created_at": datetime.now(VN_TZ).isoformat(),
                "auto_created": True,
            }
        )

    if order_entries:
        assigned_plates_summary = [e["vehicle_plate"] for e in order_entries if e.get("vehicle_plate")]
        if transport_type == "CUSTOMER_SELF":
            note_parts = [
                f"Tự động tạo {len(order_entries)} đơn Khách tự lấy (tự động Hoàn thành)."
            ]
        elif assigned_plates_summary:
            note_parts = [
                f"Tự động tạo {len(order_entries)} đơn và tự gắn xe: {', '.join(assigned_plates_summary)}."
            ]
        else:
            note_parts = [
                f"Tự động tạo {len(order_entries)} đơn chờ Điều phối gắn xe và tài xế."
            ]
        if desired_count > capped_count:
            note_parts.append(
                f"Giới hạn an toàn {capped_count}/{desired_count} xe, vui lòng kiểm tra lại."
            )
        if not cust_code:
            note_parts.append("Chưa khớp mã khách hàng, cần kiểm tra điểm nhận/giao.")
        if cargo_weight is None:
            note_parts.append("Chưa rõ số tấn/xe.")
        cur.execute(
            """UPDATE zalo_oa_order_requests
               SET created_order_ids = %s::jsonb,
                   status = 'ordered',
                   handled_by_name = 'Hệ thống tự động (Zalo OA)',
                   handled_note = %s,
                   handled_at = CURRENT_TIMESTAMP,
                   updated_at = CURRENT_TIMESTAMP
               WHERE id = %s""",
            (
                json.dumps(order_entries, ensure_ascii=False),
                " ".join(note_parts),
                request_id,
            ),
        )

    return created_orders


def ingest_zalo_message_for_order_request(
    get_db: Callable[[], Any],
    message_id: int,
    *,
    force_reparse: bool = False,
    auto_create_orders: bool = True,
    on_orders_created: Optional[Callable[[List[Dict[str, Any]]], None]] = None,
    today_vn: Optional[date] = None,
) -> Optional[int]:
    """Phân tích 1 bản ghi trong zalo_oa_group_messages, upsert vào zalo_oa_order_requests
    và tự động tạo đơn 'waiting' (chưa gắn xe & tài xế) nếu bật auto_create_orders.

    Chỉ xử lý tin nhắn của ĐÚNG ngày hiện tại (UTC+7), không quét lại hoặc tạo lại
    đơn hàng cho các tin nhắn ở thời điểm ngày trước hiện tại.
    """
    if not message_id:
        return None
    target_today = today_vn or datetime.now(VN_TZ).date()
    conn = get_db()
    cur = conn.cursor()
    created_orders: List[Dict[str, Any]] = []
    try:
        cur.execute(
            """SELECT m.id, m.group_id, m.direction, m.sender_id, m.sender_name,
                      m.msg_type, m.text_content, m.sent_at, m.received_at,
                      g.name AS group_name,
                      gm.display_name AS member_display_name
               FROM zalo_oa_group_messages m
               LEFT JOIN zalo_oa_chat_groups g ON g.group_id = m.group_id
               LEFT JOIN zalo_oa_chat_group_members gm
                      ON gm.group_id = m.group_id AND gm.zalo_user_id = m.sender_id
               WHERE m.id = %s""",
            (message_id,),
        )
        msg = cur.fetchone()
        if not msg:
            return None
        msg_dict = dict(msg)
        msg_dt = _coerce_vn_dt(msg_dict.get("sent_at") or msg_dict.get("received_at"))
        is_today = msg_dt is not None and msg_dt.date() == target_today
        if not is_today and not force_reparse:
            return None
        staff_names = _load_internal_staff_names(cur)
        req_id = _ingest_msg_row_with_cursor(
            cur, msg_dict, staff_names, force_reparse=force_reparse
        )
        if req_id and auto_create_orders and is_today:
            created_orders = auto_create_waiting_orders_for_request(
                cur, req_id, today_vn=target_today
            )
        conn.commit()
    except Exception as e:
        try:
            conn.rollback()
        except Exception:
            pass
        print(f"[zalo_order_requests] Lỗi phân tích tin nhắn #{message_id}: {e}")
        return None
    finally:
        cur.close()
        conn.close()

    if created_orders:
        print(
            f"[zalo_order_requests] Đã tự động tạo {len(created_orders)} đơn waiting từ yêu cầu #{req_id}."
        )
        if on_orders_created:
            try:
                on_orders_created(created_orders)
            except Exception:
                pass
    return req_id


def scan_recent_zalo_messages_for_orders(
    get_db: Callable[[], Any],
    *,
    days: int = 1,
    reparse_existing: bool = False,
    auto_create_orders: bool = False,
    on_orders_created: Optional[Callable[[List[Dict[str, Any]]], None]] = None,
    only_today: bool = True,
    today_vn: Optional[date] = None,
) -> Dict[str, int]:
    """Quét hàng loạt tin nhắn nhóm Zalo OA trên 1 kết nối CSDL duy nhất.

    Mặc định chỉ quét trong đúng ngày hiện tại (UTC+7, từ 00:00:00 hôm nay đến hiện tại),
    không quét lại hoặc tạo lại đơn hàng cho thời điểm ngày trước hiện tại.
    """
    conn = get_db()
    cur = conn.cursor()
    all_created_orders: List[Dict[str, Any]] = []
    try:
        target_today = today_vn or datetime.now(VN_TZ).date()
        if only_today:
            cutoff = _start_of_vn_day(target_today)
        else:
            cutoff = datetime.now(VN_TZ) - timedelta(days=max(1, min(days, 365)))
        staff_names = _load_internal_staff_names(cur)
        if reparse_existing:
            cur.execute(
                """SELECT m.id, m.group_id, m.direction, m.sender_id, m.sender_name,
                          m.msg_type, m.text_content, m.sent_at, m.received_at,
                          g.name AS group_name,
                          gm.display_name AS member_display_name
                   FROM zalo_oa_group_messages m
                   LEFT JOIN zalo_oa_chat_groups g ON g.group_id = m.group_id
                   LEFT JOIN zalo_oa_chat_group_members gm
                          ON gm.group_id = m.group_id AND gm.zalo_user_id = m.sender_id
                   WHERE m.direction = 'incoming'
                     AND COALESCE(TRIM(m.text_content), '') <> ''
                     AND COALESCE(m.sent_at, m.received_at) >= %s
                   ORDER BY m.sent_at ASC NULLS LAST, m.id ASC""",
                (cutoff,),
            )
        else:
            cur.execute(
                """SELECT m.id, m.group_id, m.direction, m.sender_id, m.sender_name,
                          m.msg_type, m.text_content, m.sent_at, m.received_at,
                          g.name AS group_name,
                          gm.display_name AS member_display_name
                   FROM zalo_oa_group_messages m
                   LEFT JOIN zalo_oa_order_requests r ON r.message_id = m.id
                   LEFT JOIN zalo_oa_chat_groups g ON g.group_id = m.group_id
                   LEFT JOIN zalo_oa_chat_group_members gm
                          ON gm.group_id = m.group_id AND gm.zalo_user_id = m.sender_id
                   WHERE r.id IS NULL
                     AND m.direction = 'incoming'
                     AND COALESCE(TRIM(m.text_content), '') <> ''
                     AND COALESCE(m.sent_at, m.received_at) >= %s
                   ORDER BY m.sent_at ASC NULLS LAST, m.id ASC""",
                (cutoff,),
            )
        msg_rows = [dict(r) for r in cur.fetchall()]
        if only_today:
            msg_rows = [
                m
                for m in msg_rows
                if (_coerce_vn_dt(m.get("sent_at") or m.get("received_at")) or datetime.min.replace(tzinfo=VN_TZ)).date()
                == target_today
            ]
        detected = 0
        for msg in msg_rows:
            req_id = _ingest_msg_row_with_cursor(
                cur, msg, staff_names, force_reparse=reparse_existing
            )
            if req_id:
                detected += 1
                if auto_create_orders:
                    all_created_orders.extend(
                        auto_create_waiting_orders_for_request(
                            cur, req_id, today_vn=target_today
                        )
                    )
        conn.commit()
        if all_created_orders and on_orders_created:
            try:
                on_orders_created(all_created_orders)
            except Exception:
                pass
        return {
            "scanned_messages": len(msg_rows),
            "detected_requests": detected,
            "auto_created_orders": len(all_created_orders),
        }
    except Exception as e:
        try:
            conn.rollback()
        except Exception:
            pass
        print(f"[zalo_order_requests] Lỗi quét hàng loạt: {e}")
        return {"scanned_messages": 0, "detected_requests": 0, "auto_created_orders": 0}
    finally:
        cur.close()
        conn.close()


def ensure_zalo_order_requests_tables(get_db: Callable[[], Any]) -> None:
    conn = get_db()
    cur = conn.cursor()
    try:
        for ddl in ZALO_ORDER_REQUESTS_DDL:
            cur.execute(ddl)
        conn.commit()
    except Exception as e:
        try:
            conn.rollback()
        except Exception:
            pass
        print(f"[zalo_order_requests] Không khởi tạo được bảng zalo_oa_order_requests: {e}")
        return
    finally:
        cur.close()
        conn.close()

    try:
        res = scan_recent_zalo_messages_for_orders(
            get_db,
            days=1,
            reparse_existing=False,
            auto_create_orders=False,
            only_today=True,
        )
        if res["detected_requests"] > 0:
            print(
                f"[zalo_order_requests] Đã tự động bóc tách {res['detected_requests']} yêu cầu đặt chuyến trong ngày hôm nay từ tin nhắn Zalo OA."
            )
    except Exception as e:
        print(f"[zalo_order_requests] Quét khởi động bỏ qua: {e}")


def attach_order_requests_to_messages(cur, messages: List[Dict[str, Any]]) -> None:
    """Đính kèm metadata yêu cầu đặt chuyến trực tiếp vào danh sách tin nhắn trả về cho hộp thoại chat Zalo OA."""
    if not messages:
        return
    msg_ids = [int(m["id"]) for m in messages if m.get("id") is not None]
    if not msg_ids:
        return
    try:
        cur.execute(
            """SELECT id, message_id, customer_code, customer_name,
                      vehicle_count, code_count, tonnage_per_vehicle, total_tonnage,
                      product_hint, matched_product_id, transport_type_hint, vehicle_plate_hint,
                      delivery_date_hint, schedule_note, status, created_order_ids
               FROM zalo_oa_order_requests
               WHERE message_id = ANY(%s)""",
            (msg_ids,),
        )
        by_msg: Dict[int, Dict[str, Any]] = {}
        for r in cur.fetchall():
            d = dict(r)
            orders_list = d.get("created_order_ids")
            if isinstance(orders_list, str):
                try:
                    orders_list = json.loads(orders_list)
                except Exception:
                    orders_list = []
            if not isinstance(orders_list, list):
                orders_list = []
            by_msg[int(d["message_id"])] = {
                "id": d["id"],
                "customer_code": d.get("customer_code") or "",
                "customer_name": d.get("customer_name") or "",
                "vehicle_count": d.get("vehicle_count"),
                "code_count": d.get("code_count"),
                "tonnage_per_vehicle": d.get("tonnage_per_vehicle"),
                "total_tonnage": d.get("total_tonnage"),
                "product_hint": d.get("product_hint") or "",
                "matched_product_id": d.get("matched_product_id"),
                "transport_type_hint": d.get("transport_type_hint") or "INTERNAL",
                "vehicle_plate_hint": d.get("vehicle_plate_hint") or "",
                "delivery_date_hint": d["delivery_date_hint"].isoformat() if d.get("delivery_date_hint") else None,
                "schedule_note": d.get("schedule_note") or "",
                "status": d.get("status") or "pending",
                "created_orders": orders_list,
            }
        for m in messages:
            mid = m.get("id")
            if mid is not None and int(mid) in by_msg:
                m["order_request"] = by_msg[int(mid)]
    except Exception:
        pass


def record_created_order_for_zalo_request(
    cur,
    request_id: int,
    created_order: Dict[str, Any],
    current_user: Optional[Dict[str, Any]] = None,
) -> Optional[Dict[str, Any]]:
    """Gắn đơn hàng vừa tạo vào yêu cầu Zalo OA; giữ trạng thái 'pending' để Điều phối chủ động bấm Đã xử lý khi đủ số chuyến."""
    cur.execute(
        "SELECT id, vehicle_count, status, created_order_ids FROM zalo_oa_order_requests WHERE id = %s",
        (request_id,),
    )
    req_row = cur.fetchone()
    if not req_row:
        return None

    existing = req_row.get("created_order_ids")
    if isinstance(existing, str):
        try:
            existing = json.loads(existing)
        except Exception:
            existing = []
    if not isinstance(existing, list):
        existing = []

    order_id_val = created_order.get("id")
    if not any(isinstance(x, dict) and x.get("id") == order_id_val for x in existing):
        existing.append(
            {
                "id": order_id_val,
                "order_code": created_order.get("order_code") or "",
                "vehicle_plate": created_order.get("assigned_vehicle_plate") or "",
                "cargo_weight_tons": created_order.get("cargo_weight_tons"),
                "created_at": datetime.now(VN_TZ).isoformat(),
            }
        )

    current_status = (req_row.get("status") or "pending").strip().lower()
    new_status = "pending" if current_status == "ignored" else current_status

    uid = (current_user or {}).get("id")
    uname = ((current_user or {}).get("full_name") or (current_user or {}).get("username") or "").strip() or None

    cur.execute(
        """UPDATE zalo_oa_order_requests
           SET created_order_ids = %s::jsonb,
               status = %s,
               handled_by_id = COALESCE(%s, handled_by_id),
               handled_by_name = COALESCE(%s, handled_by_name),
               handled_at = CURRENT_TIMESTAMP,
               updated_at = CURRENT_TIMESTAMP
           WHERE id = %s
           RETURNING *""",
        (json.dumps(existing, ensure_ascii=False), new_status, uid, uname, request_id),
    )
    return dict(cur.fetchone())


# ---------------------------------------------------------------------------
# 5. ĐĂNG KÝ REST API CHO ĐIỀU PHỐI VIÊN & QUẢN LÝ
# ---------------------------------------------------------------------------

class ZaloOrderRequestScanIn(BaseModel):
    days: int = 1
    reparse_existing: bool = False
    auto_create_orders: bool = False


class ZaloOrderRequestUpdateIn(BaseModel):
    status: Optional[str] = None  # 'pending' | 'ordered' | 'ignored'
    customer_code: Optional[str] = None
    vehicle_count: Optional[int] = None
    tonnage_per_vehicle: Optional[float] = None
    total_tonnage: Optional[float] = None
    product_hint: Optional[str] = None
    handled_note: Optional[str] = None
    link_order_id: Optional[int] = None


def _serialize_order_request_row(
    row: Dict[str, Any],
    group_customers_map: Dict[str, List[Dict[str, Any]]],
) -> Dict[str, Any]:
    sent_vn = _coerce_vn_dt(row.get("message_sent_at") or row.get("created_at"))
    handled_vn = _coerce_vn_dt(row.get("handled_at"))
    orders_list = row.get("created_order_ids")
    if isinstance(orders_list, str):
        try:
            orders_list = json.loads(orders_list)
        except Exception:
            orders_list = []
    if not isinstance(orders_list, list):
        orders_list = []

    gid = (row.get("group_id") or "").strip()
    deliv_date = row.get("delivery_date_hint")
    return {
        "id": int(row["id"]),
        "message_id": row.get("message_id"),
        "group_id": gid,
        "group_name": (row.get("group_name") or row.get("live_group_name") or "").strip() or gid,
        "customer_id": row.get("customer_id"),
        "customer_code": row.get("customer_code") or "",
        "customer_name": row.get("customer_name") or "",
        "group_customers": group_customers_map.get(gid, []),
        "sender_id": row.get("sender_id") or "",
        "sender_name": row.get("sender_name") or "Khách hàng",
        "raw_text": row.get("raw_text") or "",
        "clean_text": row.get("clean_text") or "",
        "vehicle_count": row.get("vehicle_count"),
        "code_count": row.get("code_count"),
        "tonnage_per_vehicle": row.get("tonnage_per_vehicle"),
        "total_tonnage": row.get("total_tonnage"),
        "product_hint": row.get("product_hint") or "",
        "brand_hint": row.get("brand_hint") or "",
        "matched_product_id": row.get("matched_product_id"),
        "transport_type_hint": row.get("transport_type_hint") or "INTERNAL",
        "vehicle_plate_hint": row.get("vehicle_plate_hint") or "",
        "delivery_date_hint": deliv_date.isoformat() if deliv_date else None,
        "delivery_date_vn": deliv_date.strftime("%d/%m/%Y") if deliv_date else "",
        "schedule_note": row.get("schedule_note") or "",
        "confidence": row.get("confidence") or "high",
        "status": row.get("status") or "pending",
        "created_orders": orders_list,
        "created_orders_count": len(orders_list),
        "handled_by_id": row.get("handled_by_id"),
        "handled_by_name": row.get("handled_by_name") or "",
        "handled_note": row.get("handled_note") or "",
        "handled_at": handled_vn.isoformat() if handled_vn else None,
        "handled_at_vn": handled_vn.strftime("%H:%M %d/%m/%Y") if handled_vn else "",
        "message_sent_at": sent_vn.isoformat() if sent_vn else None,
        "message_sent_at_vn": sent_vn.strftime("%H:%M %d/%m/%Y") if sent_vn else "",
    }


def register_zalo_order_requests_routes(
    app: FastAPI,
    *,
    get_db: Callable[[], Any],
    require_dispatch_staff: Callable[..., Any],
) -> None:
    @app.get("/api/v1/zalo-oa/order-requests/summary")
    def get_zalo_order_requests_summary(
        current_user: dict = Depends(require_dispatch_staff),
    ):
        conn = get_db()
        cur = conn.cursor()
        try:
            day_start, day_end = _vn_day_bounds()
            cur.execute(
                """SELECT
                       COUNT(*) FILTER (WHERE status = 'pending') AS pending_count,
                       COUNT(*) FILTER (WHERE status = 'ordered') AS ordered_count,
                       COUNT(*) FILTER (WHERE status = 'ignored') AS ignored_count,
                       COALESCE(SUM(COALESCE(vehicle_count, 1)) FILTER (WHERE status = 'pending'), 0) AS pending_vehicles,
                       COALESCE(SUM(COALESCE(total_tonnage, tonnage_per_vehicle, 0)) FILTER (WHERE status = 'pending'), 0) AS pending_tonnage
                   FROM zalo_oa_order_requests
                   WHERE COALESCE(message_sent_at, created_at) >= %s
                     AND COALESCE(message_sent_at, created_at) < %s""",
                (day_start, day_end),
            )
            r = cur.fetchone() or {}
            return {
                "pending_count": int(r.get("pending_count") or 0),
                "ordered_count": int(r.get("ordered_count") or 0),
                "ignored_count": int(r.get("ignored_count") or 0),
                "pending_vehicles": int(r.get("pending_vehicles") or 0),
                "pending_tonnage": round(float(r.get("pending_tonnage") or 0.0), 2),
            }
        finally:
            cur.close()
            conn.close()

    @app.get("/api/v1/zalo-oa/order-requests")
    def list_zalo_order_requests(
        status: str = Query("pending", description="pending | ordered | ignored | all"),
        group_id: Optional[str] = Query(None),
        date_from: Optional[str] = Query(None),
        date_to: Optional[str] = Query(None),
        search: Optional[str] = Query(None),
        limit: int = Query(20, ge=1, le=200),
        offset: int = Query(0, ge=0),
        current_user: dict = Depends(require_dispatch_staff),
    ):
        conn = get_db()
        cur = conn.cursor()
        try:
            where_parts = ["1=1"]
            params: List[Any] = []

            st = (status or "pending").strip().lower()
            if st in ("pending", "ordered", "ignored"):
                where_parts.append("r.status = %s")
                params.append(st)

            if group_id and group_id.strip():
                where_parts.append("r.group_id = %s")
                params.append(group_id.strip())

            if date_from and date_from.strip():
                where_parts.append("(r.message_sent_at AT TIME ZONE 'Asia/Ho_Chi_Minh')::date >= %s::date")
                params.append(date_from.strip())

            if date_to and date_to.strip():
                where_parts.append("(r.message_sent_at AT TIME ZONE 'Asia/Ho_Chi_Minh')::date <= %s::date")
                params.append(date_to.strip())

            if search and search.strip():
                kw = f"%{search.strip()}%"
                where_parts.append(
                    """(COALESCE(r.group_name, g.name, '') ILIKE %s
                        OR COALESCE(r.customer_code, '') ILIKE %s
                        OR COALESCE(r.customer_name, '') ILIKE %s
                        OR COALESCE(r.sender_name, '') ILIKE %s
                        OR COALESCE(r.clean_text, '') ILIKE %s
                        OR COALESCE(r.product_hint, '') ILIKE %s
                        OR COALESCE(r.vehicle_plate_hint, '') ILIKE %s)"""
                )
                params.extend([kw] * 7)

            where_sql = " AND ".join(where_parts)
            cur.execute(
                f"""SELECT COUNT(*) AS cnt
                    FROM zalo_oa_order_requests r
                    LEFT JOIN zalo_oa_chat_groups g ON g.group_id = r.group_id
                    WHERE {where_sql}""",
                tuple(params),
            )
            total = int((cur.fetchone() or {}).get("cnt") or 0)

            cur.execute(
                f"""SELECT r.*, g.name AS live_group_name
                    FROM zalo_oa_order_requests r
                    LEFT JOIN zalo_oa_chat_groups g ON g.group_id = r.group_id
                    WHERE {where_sql}
                    ORDER BY r.message_sent_at DESC NULLS LAST, r.id DESC
                    LIMIT %s OFFSET %s""",
                tuple(params + [limit, offset]),
            )
            rows = [dict(x) for x in cur.fetchall()]

            # Tải danh sách khách hàng gắn theo các group_id xuất hiện trong trang hiện tại
            gids = list({(r.get("group_id") or "").strip() for r in rows if (r.get("group_id") or "").strip()})
            group_cust_map: Dict[str, List[Dict[str, Any]]] = {}
            if gids:
                cur.execute(
                    """SELECT id, code, name, product_code, zalo_group_id
                       FROM customers
                       WHERE is_active = TRUE
                         AND COALESCE(source, 'manual') <> 'zalo_oa'
                         AND zalo_group_id = ANY(%s)
                       ORDER BY code ASC""",
                    (gids,),
                )
                for c in cur.fetchall():
                    cg = (c.get("zalo_group_id") or "").strip()
                    group_cust_map.setdefault(cg, []).append(
                        {
                            "id": c["id"],
                            "code": c["code"],
                            "name": c["name"],
                            "product_code": c.get("product_code") or "",
                        }
                    )

            day_start, day_end = _vn_day_bounds()
            cur.execute(
                """SELECT
                       COUNT(*) FILTER (
                           WHERE status = 'pending'
                             AND COALESCE(message_sent_at, created_at) >= %s
                             AND COALESCE(message_sent_at, created_at) < %s
                       ) AS pending_count,
                       COUNT(*) FILTER (WHERE status = 'ordered') AS ordered_count,
                       COUNT(*) FILTER (WHERE status = 'ignored') AS ignored_count
                   FROM zalo_oa_order_requests""",
                (day_start, day_end),
            )
            counts = cur.fetchone() or {}

            cur.execute(
                """SELECT DISTINCT r.group_id, COALESCE(NULLIF(TRIM(g.name), ''), NULLIF(TRIM(r.group_name), ''), r.group_id) AS name
                   FROM zalo_oa_order_requests r
                   LEFT JOIN zalo_oa_chat_groups g ON g.group_id = r.group_id
                   ORDER BY name ASC"""
            )
            groups_filter = [dict(gr) for gr in cur.fetchall()]

            items = [_serialize_order_request_row(r, group_cust_map) for r in rows]
            return {
                "items": items,
                "total": total,
                "limit": limit,
                "offset": offset,
                "pending_count": int(counts.get("pending_count") or 0),
                "ordered_count": int(counts.get("ordered_count") or 0),
                "ignored_count": int(counts.get("ignored_count") or 0),
                "groups": groups_filter,
            }
        finally:
            cur.close()
            conn.close()

    @app.post("/api/v1/zalo-oa/order-requests/scan")
    def scan_zalo_order_requests_endpoint(
        body: Optional[ZaloOrderRequestScanIn] = Body(default=None),
        current_user: dict = Depends(require_dispatch_staff),
    ):
        req = body if isinstance(body, ZaloOrderRequestScanIn) else ZaloOrderRequestScanIn()
        stats = scan_recent_zalo_messages_for_orders(
            get_db,
            days=1,
            reparse_existing=req.reparse_existing,
            auto_create_orders=req.auto_create_orders,
            only_today=True,
        )
        conn = get_db()
        cur = conn.cursor()
        try:
            day_start, day_end = _vn_day_bounds()
            cur.execute(
                """SELECT COUNT(*) AS cnt
                   FROM zalo_oa_order_requests
                   WHERE status = 'pending'
                     AND COALESCE(message_sent_at, created_at) >= %s
                     AND COALESCE(message_sent_at, created_at) < %s""",
                (day_start, day_end),
            )
            pending_cnt = int((cur.fetchone() or {}).get("cnt") or 0)
        finally:
            cur.close()
            conn.close()
        extra = (
            f" Tự động tạo {stats['auto_created_orders']} đơn chờ gắn xe và tài xế."
            if stats.get("auto_created_orders", 0) > 0
            else ""
        )
        return {
            "success": True,
            "scanned_messages": stats["scanned_messages"],
            "detected_requests": stats["detected_requests"],
            "auto_created_orders": stats.get("auto_created_orders", 0),
            "pending_count": pending_cnt,
            "message": f"Đã quét {stats['scanned_messages']} tin nhắn hôm nay, phát hiện {stats['detected_requests']} yêu cầu đặt chuyến mới.{extra}",
        }

    @app.patch("/api/v1/zalo-oa/order-requests/{request_id}")
    def update_zalo_order_request_endpoint(
        request_id: int,
        body: ZaloOrderRequestUpdateIn,
        current_user: dict = Depends(require_dispatch_staff),
    ):
        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute(
                "SELECT * FROM zalo_oa_order_requests WHERE id = %s",
                (request_id,),
            )
            existing = cur.fetchone()
            if not existing:
                raise HTTPException(status_code=404, detail="Không tìm thấy yêu cầu đặt chuyến Zalo OA")

            if body.link_order_id is not None:
                cur.execute(
                    "SELECT id, order_code, assigned_vehicle_plate, cargo_weight_tons FROM orders WHERE id = %s",
                    (body.link_order_id,),
                )
                ord_row = cur.fetchone()
                if ord_row:
                    record_created_order_for_zalo_request(cur, request_id, dict(ord_row), current_user)

            fields: List[str] = ["updated_at = CURRENT_TIMESTAMP"]
            params: List[Any] = []

            if body.status is not None:
                st = body.status.strip().lower()
                if st not in ("pending", "ordered", "ignored"):
                    raise HTTPException(status_code=400, detail="Trạng thái không hợp lệ (pending | ordered | ignored)")
                fields.append("status = %s")
                params.append(st)
                fields.append("handled_by_id = %s")
                params.append(current_user.get("id"))
                fields.append("handled_by_name = %s")
                params.append((current_user.get("full_name") or current_user.get("username") or "").strip() or None)
                fields.append("handled_at = CURRENT_TIMESTAMP")

            if body.customer_code is not None:
                cc = body.customer_code.strip()
                if cc:
                    cur.execute("SELECT id, code, name FROM customers WHERE code = %s LIMIT 1", (cc,))
                    crow = cur.fetchone()
                    if crow:
                        fields.extend(["customer_id = %s", "customer_code = %s", "customer_name = %s"])
                        params.extend([crow["id"], crow["code"], crow["name"]])
                    else:
                        fields.append("customer_code = %s")
                        params.append(cc)
                else:
                    fields.extend(["customer_id = NULL", "customer_code = NULL", "customer_name = NULL"])

            if body.vehicle_count is not None:
                fields.append("vehicle_count = %s")
                params.append(max(1, int(body.vehicle_count)))

            if body.tonnage_per_vehicle is not None:
                fields.append("tonnage_per_vehicle = %s")
                params.append(float(body.tonnage_per_vehicle))

            if body.total_tonnage is not None:
                fields.append("total_tonnage = %s")
                params.append(float(body.total_tonnage))

            if body.product_hint is not None:
                fields.append("product_hint = %s")
                params.append(body.product_hint.strip()[:150] or None)

            if body.handled_note is not None:
                fields.append("handled_note = %s")
                params.append(body.handled_note.strip() or None)

            params.append(request_id)
            cur.execute(
                f"UPDATE zalo_oa_order_requests SET {', '.join(fields)} WHERE id = %s RETURNING *",
                tuple(params),
            )
            updated = dict(cur.fetchone())
            conn.commit()

            gid = (updated.get("group_id") or "").strip()
            group_cust_map: Dict[str, List[Dict[str, Any]]] = {}
            if gid:
                cur.execute(
                    """SELECT id, code, name, product_code
                       FROM customers
                       WHERE is_active = TRUE
                         AND COALESCE(source, 'manual') <> 'zalo_oa'
                         AND zalo_group_id = %s
                       ORDER BY code ASC""",
                    (gid,),
                )
                group_cust_map[gid] = [dict(c) for c in cur.fetchall()]
            return {
                "success": True,
                "item": _serialize_order_request_row(updated, group_cust_map),
            }
        finally:
            cur.close()
            conn.close()
