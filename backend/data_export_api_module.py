"""
Phân hệ REST API Trích xuất Dữ liệu (JSON / Excel) theo Điều 6.3 & Phụ lục 01 Hợp đồng.

Hỗ trợ 2 cơ chế xác thực song song để phục vụ cả người dùng quản trị lẫn phần mềm bên thứ 3
(ERP, phần mềm kế toán, Power BI / Excel PowerQuery, script đồng bộ nội bộ):
1. JWT Bearer Token (`Authorization: Bearer <jwt>`) của tài khoản thuộc vai trò
   `admin`, `manager` (Trưởng BP / TGĐ), `dispatcher` (Điều phối) hoặc `mechanic` (Kỹ thuật).
2. App Token chuyên dụng (`X-App-Token: sm_live_...`, `X-API-Key: sm_live_...`
   hoặc `Authorization: Bearer sm_live_...`), quản lý qua `/api/v1/admin/app-tokens`
   (chỉ lưu băm SHA-256 trong CSDL, hỗ trợ hạn dùng, phạm vi scope, thu hồi và đếm lượt gọi).
"""

from datetime import date, datetime, timedelta, timezone
import hashlib
import hmac
from importlib import import_module
from io import BytesIO
import json
import os
import re
import secrets
from typing import Any, Callable, Dict, List, Optional, Tuple

from fastapi import Depends, FastAPI, HTTPException, Query, Request, status
from fastapi.responses import Response
from pydantic import BaseModel, Field

VN_TZ = timezone(timedelta(hours=7))
APP_TOKEN_PREFIX = "sm_live_"
ALLOWED_JWT_EXPORT_ROLES = {"admin", "manager", "dispatcher", "mechanic"}

APP_TOKENS_DDL: List[str] = [
    """CREATE TABLE IF NOT EXISTS api_app_tokens (
        id SERIAL PRIMARY KEY,
        name VARCHAR(150) NOT NULL,
        description TEXT,
        token_prefix VARCHAR(32) NOT NULL,
        token_hash VARCHAR(128) UNIQUE NOT NULL,
        scopes JSONB NOT NULL DEFAULT '["export:read"]'::jsonb,
        is_active BOOLEAN NOT NULL DEFAULT TRUE,
        expires_at TIMESTAMP WITH TIME ZONE,
        created_by_user_id INT,
        created_by_username VARCHAR(100),
        last_used_at TIMESTAMP WITH TIME ZONE,
        last_used_ip VARCHAR(64),
        usage_count BIGINT NOT NULL DEFAULT 0,
        revoked_at TIMESTAMP WITH TIME ZONE,
        revoked_by_username VARCHAR(100),
        created_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
    )""",
    "CREATE INDEX IF NOT EXISTS ix_api_app_tokens_active_hash ON api_app_tokens(token_hash) WHERE is_active = TRUE",
]


class AppTokenCreateRequest(BaseModel):
    name: str = Field(..., min_length=1, max_length=150)
    description: Optional[str] = None
    expires_in_days: Optional[int] = Field(default=None, ge=1, le=3650)
    scopes: Optional[List[str]] = Field(default_factory=lambda: ["export:read"])


class AppTokenUpdateRequest(BaseModel):
    name: Optional[str] = Field(default=None, min_length=1, max_length=150)
    description: Optional[str] = None
    is_active: Optional[bool] = None
    expires_in_days: Optional[int] = Field(default=None, ge=0, le=3650)
    scopes: Optional[List[str]] = None


def ensure_data_export_tables(get_db: Callable[[], Any]) -> None:
    conn = get_db()
    cur = conn.cursor()
    try:
        for ddl in APP_TOKENS_DDL:
            cur.execute(ddl)
        conn.commit()
    finally:
        cur.close()
        conn.close()


def _hash_app_token(raw_token: str) -> str:
    return hashlib.sha256(raw_token.encode("utf-8")).hexdigest()


def _fmt_dt(val: Any) -> Optional[str]:
    if val is None:
        return None
    if isinstance(val, datetime):
        if val.tzinfo is None:
            val = val.replace(tzinfo=VN_TZ)
        else:
            val = val.astimezone(VN_TZ)
        return val.isoformat()
    if isinstance(val, date):
        return val.isoformat()
    return str(val)


def _fmt_excel_dt(val: Any) -> str:
    if val is None or val == "":
        return ""
    if isinstance(val, datetime):
        if val.tzinfo is None:
            val = val.replace(tzinfo=VN_TZ)
        else:
            val = val.astimezone(VN_TZ)
        return val.strftime("%Y-%m-%d %H:%M:%S")
    if isinstance(val, date):
        return val.strftime("%Y-%m-%d")
    s = str(val).strip()
    if len(s) >= 19 and "T" in s:
        try:
            dt = datetime.fromisoformat(s.replace("Z", "+00:00"))
            return dt.astimezone(VN_TZ).strftime("%Y-%m-%d %H:%M:%S")
        except Exception:
            pass
    return s


def _abs_url(raw_url: Any, public_base: str) -> Optional[str]:
    if raw_url is None:
        return None
    s = str(raw_url).strip()
    if not s:
        return None
    if s.startswith("http://") or s.startswith("https://"):
        return s
    base = (public_base or "").rstrip("/")
    if not s.startswith("/"):
        s = "/" + s
    return f"{base}{s}" if base else s


def _parse_date_param(raw: Optional[str], param_name: str) -> Optional[date]:
    if raw is None or not str(raw).strip():
        return None
    txt = str(raw).strip()[:10]
    try:
        return datetime.strptime(txt, "%Y-%m-%d").date()
    except ValueError:
        raise HTTPException(
            status_code=400,
            detail=f"Tham số '{param_name}' phải có định dạng YYYY-MM-DD (nhận được: {raw})",
        )


def _resolve_date_window(
    from_date: Optional[str],
    to_date: Optional[str],
    month: Optional[str] = None,
) -> Tuple[Optional[date], Optional[date], Optional[datetime], Optional[datetime]]:
    d_from = _parse_date_param(from_date, "from_date")
    d_to = _parse_date_param(to_date, "to_date")
    if month and str(month).strip() and not (d_from or d_to):
        m_txt = str(month).strip()
        if not re.match(r"^\d{4}-\d{2}$", m_txt):
            raise HTTPException(status_code=400, detail="Tham số 'month' phải có định dạng YYYY-MM")
        y, m = int(m_txt[:4]), int(m_txt[5:7])
        if not (1 <= m <= 12):
            raise HTTPException(status_code=400, detail="Tháng không hợp lệ trong tham số 'month'")
        d_from = date(y, m, 1)
        if m == 12:
            d_to = date(y, 12, 31)
        else:
            d_to = date(y, m + 1, 1) - timedelta(days=1)
    if d_from and d_to and d_from > d_to:
        raise HTTPException(status_code=400, detail="from_date không được lớn hơn to_date")
    ts_from = datetime(d_from.year, d_from.month, d_from.day, 0, 0, 0, tzinfo=VN_TZ) if d_from else None
    ts_to_excl = (
        datetime(d_to.year, d_to.month, d_to.day, 0, 0, 0, tzinfo=VN_TZ) + timedelta(days=1)
        if d_to
        else None
    )
    return d_from, d_to, ts_from, ts_to_excl


def _serialize_row(row: Dict[str, Any], public_base: str) -> Dict[str, Any]:
    out: Dict[str, Any] = {}
    for k, v in row.items():
        if k == "password_hash":
            continue
        if isinstance(v, (datetime, date)):
            out[k] = _fmt_dt(v)
        elif isinstance(v, str) and (
            k.endswith("_url")
            or k.startswith("img_")
            or k in ("photo_url", "extra_photo_url", "avatar_url", "qr_image_url")
        ):
            out[k] = _abs_url(v, public_base)
        else:
            out[k] = v
    return out


def _build_excel_bytes(
    sheets: List[Tuple[str, str, List[Tuple[str, str]], List[Dict[str, Any]]]],
    subtitle_info: str,
) -> bytes:
    """Sinh file Excel (.xlsx) chuẩn định dạng quản trị từ danh sách các sheet:
    mỗi phần tử của `sheets`: (sheet_name, report_title, [(col_key, col_header), ...], rows).
    """
    try:
        openpyxl = import_module("openpyxl")
        styles = import_module("openpyxl.styles")
        utils = import_module("openpyxl.utils")
    except Exception:
        raise HTTPException(status_code=503, detail="Máy chủ chưa cài đặt thư viện openpyxl")

    Font = styles.Font
    PatternFill = styles.PatternFill
    Alignment = styles.Alignment
    Border = styles.Border
    Side = styles.Side
    get_column_letter = utils.get_column_letter

    wb = openpyxl.Workbook()
    default_ws = wb.active

    thin = Side(style="thin", color="CBD5E1")
    border = Border(left=thin, right=thin, top=thin, bottom=thin)
    fill_title = PatternFill(start_color="0F172A", end_color="0F172A", fill_type="solid")
    fill_sub = PatternFill(start_color="EFF6FF", end_color="EFF6FF", fill_type="solid")
    fill_hdr = PatternFill(start_color="1E3A5F", end_color="1E3A5F", fill_type="solid")
    fill_zebra = PatternFill(start_color="F8FAFC", end_color="F8FAFC", fill_type="solid")

    font_title = Font(name="Calibri", size=12, bold=True, color="FFFFFF")
    font_sub = Font(name="Calibri", size=9.5, italic=True, color="1E3A5F")
    font_hdr = Font(name="Calibri", size=10, bold=True, color="FFFFFF")
    font_cell = Font(name="Calibri", size=10, color="0F172A")

    for idx, (sheet_name, title, columns, rows) in enumerate(sheets):
        safe_title = re.sub(r"[\[\]:*?/\\]", "-", sheet_name)[:31] or f"Sheet{idx + 1}"
        ws = default_ws if idx == 0 else wb.create_sheet(title=safe_title)
        if idx == 0:
            ws.title = safe_title

        col_count = max(len(columns), 1)
        last_col = get_column_letter(col_count)

        ws.merge_cells(f"A1:{last_col}1")
        c1 = ws["A1"]
        c1.value = title
        c1.font = font_title
        c1.fill = fill_title
        c1.alignment = Alignment(horizontal="left", vertical="center")
        ws.row_dimensions[1].height = 24

        ws.merge_cells(f"A2:{last_col}2")
        c2 = ws["A2"]
        c2.value = f"{subtitle_info} | Tổng số dòng: {len(rows)}"
        c2.font = font_sub
        c2.fill = fill_sub
        c2.alignment = Alignment(horizontal="left", vertical="center")
        ws.row_dimensions[2].height = 19

        widths = [max(len(hdr), 10) for _, hdr in columns]
        for c_i, (_, hdr) in enumerate(columns, start=1):
            cell = ws.cell(row=3, column=c_i, value=hdr)
            cell.font = font_hdr
            cell.fill = fill_hdr
            cell.border = border
            cell.alignment = Alignment(horizontal="center", vertical="center", wrap_text=True)
        ws.row_dimensions[3].height = 24

        for r_i, item in enumerate(rows, start=4):
            is_even = (r_i % 2) == 1
            for c_i, (key, _) in enumerate(columns, start=1):
                val = (r_i - 3) if key == "__stt__" else item.get(key)
                if isinstance(val, (dict, list)):
                    val = json.dumps(val, ensure_ascii=False)
                elif isinstance(val, bool):
                    val = "Có" if val else "Không"
                elif isinstance(val, (datetime, date)):
                    val = _fmt_excel_dt(val)
                elif isinstance(val, str) and ("T" in val and len(val) >= 19 and val[:4].isdigit()):
                    val = _fmt_excel_dt(val)
                elif val is None:
                    val = ""

                cell = ws.cell(row=r_i, column=c_i, value=val)
                cell.font = font_cell
                cell.border = border
                if is_even:
                    cell.fill = fill_zebra
                if isinstance(val, (int, float)):
                    cell.alignment = Alignment(horizontal="right", vertical="center")
                else:
                    cell.alignment = Alignment(horizontal="left", vertical="center")
                s_len = len(str(val))
                if s_len > widths[c_i - 1]:
                    widths[c_i - 1] = min(s_len, 48)

        ws.freeze_panes = "A4"
        for c_i, w in enumerate(widths, start=1):
            ws.column_dimensions[get_column_letter(c_i)].width = min(max(w + 3, 10), 50)

    buf = BytesIO()
    wb.save(buf)
    return buf.getvalue()


def _excel_http_response(content: bytes, filename_stem: str) -> Response:
    ts = datetime.now(VN_TZ).strftime("%Y%m%d_%H%M%S")
    safe_stem = re.sub(r"[^A-Za-z0-9_\-]", "_", filename_stem)
    filename = f"{safe_stem}_{ts}.xlsx"
    return Response(
        content=content,
        media_type="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        headers={
            "Content-Disposition": f'attachment; filename="{filename}"',
            "Cache-Control": "no-store",
        },
    )


EXPORT_CATALOG: List[Dict[str, Any]] = [
    {
        "dataset": "orders",
        "aliases": ["delivery-logs"],
        "contract_ref": "Phụ lục 01 - Mục 6, 8, 10 (Đơn hàng, Nhật ký giao hàng, 4 bước chứng từ)",
        "title": "Đơn hàng & Nhật ký giao hàng",
        "json_endpoint": "/api/v1/export/orders",
        "excel_endpoint": "/api/v1/export/orders?format=excel",
        "filters": ["from_date", "to_date", "month", "status", "plate_number", "customer_code", "driver_id", "search", "limit", "offset"],
    },
    {
        "dataset": "trip-milestones",
        "aliases": ["moc-chuyen"],
        "contract_ref": "Phụ lục 01 - Mục 6 & Mục 8 (Bảng MocChuyen & Thời gian tại điểm giao)",
        "title": "Mốc giờ chuyến & Thời gian chờ tại điểm giao",
        "json_endpoint": "/api/v1/export/trip-milestones",
        "excel_endpoint": "/api/v1/export/trip-milestones?format=excel",
        "filters": ["from_date", "to_date", "month", "plate_number", "customer_code", "limit", "offset"],
    },
    {
        "dataset": "slips",
        "aliases": ["phieu-can-giao"],
        "contract_ref": "Phụ lục 01 - Mục 6 & Mục 8 (Bảng PhieuCan, PhieuGiao, OCR & Zalo OA)",
        "title": "Chứng từ Phiếu cân & Phiếu giao hàng",
        "json_endpoint": "/api/v1/export/slips",
        "excel_endpoint": "/api/v1/export/slips?format=excel",
        "filters": ["from_date", "to_date", "month", "slip_type", "plate_number", "customer_code", "limit", "offset"],
    },
    {
        "dataset": "daily-inspections",
        "aliases": ["kiem-tra-dau-ngay"],
        "contract_ref": "Phụ lục 01 - Mục 4, 5 & Mục 8 (Bảng KiemTraDauNgay - 5 ảnh đầu ngày)",
        "title": "Kiểm tra xe 5 ảnh đầu ngày",
        "json_endpoint": "/api/v1/export/daily-inspections",
        "excel_endpoint": "/api/v1/export/daily-inspections?format=excel",
        "filters": ["from_date", "to_date", "month", "plate_number", "driver_id", "flag_status", "limit", "offset"],
    },
    {
        "dataset": "breakdowns",
        "aliases": ["bao-hong"],
        "contract_ref": "Phụ lục 01 - Mục 4, 8 & Mục 10 (Bảng BaoHong & Sự cố kỹ thuật dọc đường)",
        "title": "Báo hỏng phương tiện & Sự cố dọc đường",
        "json_endpoint": "/api/v1/export/breakdowns",
        "excel_endpoint": "/api/v1/export/breakdowns?format=excel",
        "filters": ["from_date", "to_date", "month", "plate_number", "source", "limit", "offset"],
    },
    {
        "dataset": "fuel-supplies",
        "aliases": ["cap-dau"],
        "contract_ref": "Phụ lục 01 - Mục 3, 8 & Mục 10 (Bảng CapDau & Đối soát cấp phát dầu)",
        "title": "Cấp dầu & Đối soát nhiên liệu",
        "json_endpoint": "/api/v1/export/fuel-supplies",
        "excel_endpoint": "/api/v1/export/fuel-supplies?format=excel",
        "filters": ["from_date", "to_date", "month", "plate_number", "status", "gas_station_id", "limit", "offset"],
    },
    {
        "dataset": "monthly-compliance",
        "aliases": ["tuan-thu-thang"],
        "contract_ref": "Phụ lục 01 - Mục 3, 8 & Mục 10 (Bảng TuanThuThang - Phụ cấp 100/50/0%)",
        "title": "Báo cáo tuân thủ tháng & Mức phụ cấp tài xế",
        "json_endpoint": "/api/v1/export/monthly-compliance",
        "excel_endpoint": "/api/v1/export/monthly-compliance?format=excel",
        "filters": ["month", "from_date", "to_date", "driver_id"],
    },
    {
        "dataset": "odo-history",
        "aliases": [],
        "contract_ref": "Lịch sử chỉ số Km ODO & Đối chiếu định mức phương tiện",
        "title": "Lịch sử ODO phương tiện",
        "json_endpoint": "/api/v1/export/odo-history",
        "excel_endpoint": "/api/v1/export/odo-history?format=excel",
        "filters": ["from_date", "to_date", "month", "plate_number", "source_type", "limit", "offset"],
    },
    {
        "dataset": "reminders",
        "aliases": ["nhac-nho"],
        "contract_ref": "Phụ lục 01 - Mục 7 & Mục 8 (Bảng Nhac - Nhắc tự động tài xế)",
        "title": "Lịch sử nhắc nhở tài xế",
        "json_endpoint": "/api/v1/export/reminders",
        "excel_endpoint": "/api/v1/export/reminders?format=excel",
        "filters": ["from_date", "to_date", "month", "plate_number", "driver_id", "limit", "offset"],
    },
    {
        "dataset": "activity-logs",
        "aliases": ["nhat-ky-thao-tac"],
        "contract_ref": "Phụ lục 01 - Mục 8 & Mục 11 (Bảng NhatKyThaoTac)",
        "title": "Nhật ký thao tác & Hoạt động hệ thống",
        "json_endpoint": "/api/v1/export/activity-logs",
        "excel_endpoint": "/api/v1/export/activity-logs?format=excel",
        "filters": ["from_date", "to_date", "month", "plate_number", "action", "exclude_gps_ping", "limit", "offset"],
    },
    {
        "dataset": "dispatcher-shifts",
        "aliases": [],
        "contract_ref": "Nhật ký trực ca & Bàn giao ca điều phối viên",
        "title": "Nhật ký ca trực điều phối",
        "json_endpoint": "/api/v1/export/dispatcher-shifts",
        "excel_endpoint": "/api/v1/export/dispatcher-shifts?format=excel",
        "filters": ["from_date", "to_date", "month", "limit", "offset"],
    },
    {
        "dataset": "rest-requests",
        "aliases": [],
        "contract_ref": "Danh sách đề xuất báo nghỉ tài xế",
        "title": "Đề xuất báo nghỉ tài xế",
        "json_endpoint": "/api/v1/export/rest-requests",
        "excel_endpoint": "/api/v1/export/rest-requests?format=excel",
        "filters": ["from_date", "to_date", "month", "plate_number", "status", "limit", "offset"],
    },
    {
        "dataset": "vehicles",
        "aliases": [],
        "contract_ref": "Phụ lục 01 - Danh mục Phương tiện & Đội xe (DS_xe)",
        "title": "Danh mục Phương tiện & Đội xe",
        "json_endpoint": "/api/v1/export/vehicles",
        "excel_endpoint": "/api/v1/export/vehicles?format=excel",
        "filters": ["status", "include_inactive"],
    },
    {
        "dataset": "drivers",
        "aliases": ["users"],
        "contract_ref": "Phụ lục 01 - Danh mục Tài xế & Người dùng hệ thống",
        "title": "Danh mục Tài xế & Người dùng",
        "json_endpoint": "/api/v1/export/drivers",
        "excel_endpoint": "/api/v1/export/drivers?format=excel",
        "filters": ["role", "include_inactive"],
    },
    {
        "dataset": "customers",
        "aliases": [],
        "contract_ref": "Phụ lục 01 - Danh mục Khách hàng & Nhóm Zalo OA",
        "title": "Danh mục Khách hàng",
        "json_endpoint": "/api/v1/export/customers",
        "excel_endpoint": "/api/v1/export/customers?format=excel",
        "filters": ["search", "include_inactive"],
    },
    {
        "dataset": "locations",
        "aliases": [],
        "contract_ref": "Phụ lục 01 - Danh mục Điểm nhận / Điểm giao hàng",
        "title": "Danh mục Điểm nhận & Điểm giao",
        "json_endpoint": "/api/v1/export/locations",
        "excel_endpoint": "/api/v1/export/locations?format=excel",
        "filters": ["kind", "search", "include_inactive"],
    },
    {
        "dataset": "products",
        "aliases": [],
        "contract_ref": "Phụ lục 01 - Danh mục Sản phẩm vận chuyển",
        "title": "Danh mục Sản phẩm",
        "json_endpoint": "/api/v1/export/products",
        "excel_endpoint": "/api/v1/export/products?format=excel",
        "filters": ["include_inactive"],
    },
    {
        "dataset": "gas-stations",
        "aliases": [],
        "contract_ref": "Phụ lục 01 - Danh mục Cây dầu đối soát",
        "title": "Danh mục Cây dầu",
        "json_endpoint": "/api/v1/export/gas-stations",
        "excel_endpoint": "/api/v1/export/gas-stations?format=excel",
        "filters": [],
    },
]


def register_data_export_routes(
    app: FastAPI,
    *,
    get_db: Callable[[], Any],
    get_current_user: Callable[..., Dict[str, Any]],
    require_admin_or_manager: Callable[..., Dict[str, Any]],
    public_host_getter: Callable[[], str],
    build_orders_excel_fn: Optional[Callable[..., bytes]] = None,
) -> None:
    """Đăng ký toàn bộ API quản lý App Token và API xuất dữ liệu Phụ lục 01 (JSON & Excel)."""

    def _extract_raw_app_token(request: Request) -> Optional[str]:
        for header_name in ("x-app-token", "x-api-key"):
            val = (request.headers.get(header_name) or "").strip()
            if val:
                return val
        auth_hdr = (request.headers.get("authorization") or "").strip()
        if auth_hdr.lower().startswith("bearer "):
            candidate = auth_hdr[7:].strip()
            if candidate.startswith(APP_TOKEN_PREFIX):
                return candidate
        q_tok = (request.query_params.get("app_token") or "").strip()
        if q_tok:
            return q_tok
        return None

    def _verify_app_token(raw_token: str, client_ip: str) -> Dict[str, Any]:
        static_env_tok = (os.getenv("STATIC_EXPORT_APP_TOKEN") or "").strip()
        if static_env_tok and hmac.compare_digest(raw_token, static_env_tok):
            return {
                "auth_mode": "app_token_env",
                "actor": "env_app_token",
                "scopes": ["export:read"],
                "roles": ["app_token"],
            }

        tok_hash = _hash_app_token(raw_token)
        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute(
                """SELECT id, name, scopes, is_active, expires_at
                   FROM api_app_tokens
                   WHERE token_hash = %s""",
                (tok_hash,),
            )
            row = cur.fetchone()
            if not row or not row.get("is_active"):
                raise HTTPException(
                    status_code=status.HTTP_401_UNAUTHORIZED,
                    detail="App Token không hợp lệ hoặc đã bị thu hồi.",
                )
            exp = row.get("expires_at")
            now_utc = datetime.now(timezone.utc)
            if exp is not None:
                exp_cmp = exp if exp.tzinfo else exp.replace(tzinfo=timezone.utc)
                if exp_cmp <= now_utc:
                    raise HTTPException(
                        status_code=status.HTTP_401_UNAUTHORIZED,
                        detail="App Token đã hết hạn sử dụng.",
                    )
            scopes = row.get("scopes") if isinstance(row.get("scopes"), list) else ["export:read"]
            if "export:read" not in scopes and "*" not in scopes:
                raise HTTPException(
                    status_code=status.HTTP_403_FORBIDDEN,
                    detail="App Token này không được cấp quyền trích xuất dữ liệu (export:read).",
                )
            cur.execute(
                """UPDATE api_app_tokens
                   SET last_used_at = CURRENT_TIMESTAMP,
                       last_used_ip = %s,
                       usage_count = COALESCE(usage_count, 0) + 1
                   WHERE id = %s""",
                ((client_ip or "")[:64] or None, row["id"]),
            )
            conn.commit()
            return {
                "auth_mode": "app_token",
                "token_id": row["id"],
                "actor": f"app_token:{row['name']}",
                "scopes": scopes,
                "roles": ["app_token"],
            }
        finally:
            cur.close()
            conn.close()

    def require_export_auth(request: Request) -> Dict[str, Any]:
        """Xác thực linh hoạt qua App Token (phần mềm thứ 3) HOẶC JWT Bearer (quản trị/điều phối)."""
        client_ip = (
            (request.headers.get("x-forwarded-for") or "").split(",")[0].strip()
            or (request.client.host if request.client else "")
        )
        raw_app_tok = _extract_raw_app_token(request)
        if raw_app_tok:
            return _verify_app_token(raw_app_tok, client_ip)

        auth_hdr = (request.headers.get("authorization") or "").strip()
        if auth_hdr.lower().startswith("bearer "):
            jwt_tok = auth_hdr[7:].strip()
            if jwt_tok:
                user = get_current_user(token=jwt_tok)
                roles = {str(r).strip().lower() for r in (user.get("roles") or [])}
                uname = str(user.get("username") or "").strip().lower()
                if uname != "admin" and not (roles & ALLOWED_JWT_EXPORT_ROLES):
                    raise HTTPException(
                        status_code=status.HTTP_403_FORBIDDEN,
                        detail="Tài khoản không có quyền trích xuất dữ liệu quản trị qua API.",
                    )
                return {
                    "auth_mode": "jwt",
                    "user_id": user.get("id"),
                    "actor": user.get("username") or "jwt_user",
                    "roles": sorted(roles),
                    "scopes": ["export:read"],
                }

        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Thiếu thông tin xác thực. Truyền JWT qua 'Authorization: Bearer <jwt>' hoặc App Token qua 'X-App-Token: sm_live_...'.",
            headers={"WWW-Authenticate": "Bearer"},
        )

    # ===================== 1. QUẢN TRỊ APP TOKEN (CHỈ ADMIN / MANAGER QUA JWT) =====================

    @app.get("/api/v1/admin/app-tokens")
    def list_app_tokens(current_user: dict = Depends(require_admin_or_manager)):
        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute(
                """SELECT id, name, description, token_prefix, scopes, is_active,
                          expires_at, created_by_user_id, created_by_username,
                          last_used_at, last_used_ip, usage_count,
                          revoked_at, revoked_by_username, created_at
                   FROM api_app_tokens
                   ORDER BY id DESC"""
            )
            items = [_serialize_row(dict(r), "") for r in cur.fetchall()]
            return {"total": len(items), "items": items}
        finally:
            cur.close()
            conn.close()

    @app.post("/api/v1/admin/app-tokens", status_code=status.HTTP_201_CREATED)
    def create_app_token(
        payload: AppTokenCreateRequest,
        current_user: dict = Depends(require_admin_or_manager),
    ):
        raw_token = f"{APP_TOKEN_PREFIX}{secrets.token_hex(24)}"
        tok_prefix = f"{raw_token[:16]}..."
        tok_hash = _hash_app_token(raw_token)
        scopes = [s.strip() for s in (payload.scopes or ["export:read"]) if str(s).strip()] or ["export:read"]
        expires_at = (
            datetime.now(VN_TZ) + timedelta(days=int(payload.expires_in_days))
            if payload.expires_in_days
            else None
        )
        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute(
                """INSERT INTO api_app_tokens
                   (name, description, token_prefix, token_hash, scopes, is_active,
                    expires_at, created_by_user_id, created_by_username)
                   VALUES (%s, %s, %s, %s, %s::jsonb, TRUE, %s, %s, %s)
                   RETURNING id, name, description, token_prefix, scopes, is_active,
                             expires_at, created_by_user_id, created_by_username, created_at""",
                (
                    payload.name.strip(),
                    (payload.description or "").strip() or None,
                    tok_prefix,
                    tok_hash,
                    json.dumps(scopes),
                    expires_at,
                    current_user.get("id"),
                    current_user.get("username"),
                ),
            )
            created = _serialize_row(dict(cur.fetchone()), "")
            conn.commit()
            created["app_token"] = raw_token
            created["notice"] = "Lưu lại giá trị app_token ngay bây giờ. Hệ thống chỉ hiển thị chuỗi đầy đủ 01 lần duy nhất."
            return created
        finally:
            cur.close()
            conn.close()

    @app.patch("/api/v1/admin/app-tokens/{token_id}")
    def update_app_token(
        token_id: int,
        payload: AppTokenUpdateRequest,
        current_user: dict = Depends(require_admin_or_manager),
    ):
        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute("SELECT * FROM api_app_tokens WHERE id = %s", (token_id,))
            existing = cur.fetchone()
            if not existing:
                raise HTTPException(status_code=404, detail="Không tìm thấy App Token")

            sets: List[str] = []
            params: List[Any] = []
            if payload.name is not None:
                sets.append("name = %s")
                params.append(payload.name.strip())
            if payload.description is not None:
                sets.append("description = %s")
                params.append(payload.description.strip() or None)
            if payload.scopes is not None:
                sc = [s.strip() for s in payload.scopes if str(s).strip()] or ["export:read"]
                sets.append("scopes = %s::jsonb")
                params.append(json.dumps(sc))
            if payload.expires_in_days is not None:
                if payload.expires_in_days == 0:
                    sets.append("expires_at = NULL")
                else:
                    sets.append("expires_at = %s")
                    params.append(datetime.now(VN_TZ) + timedelta(days=int(payload.expires_in_days)))
            if payload.is_active is not None:
                sets.append("is_active = %s")
                params.append(bool(payload.is_active))
                if not payload.is_active:
                    sets.append("revoked_at = CURRENT_TIMESTAMP")
                    sets.append("revoked_by_username = %s")
                    params.append(current_user.get("username"))
                else:
                    sets.append("revoked_at = NULL")
                    sets.append("revoked_by_username = NULL")

            if sets:
                params.append(token_id)
                cur.execute(
                    f"""UPDATE api_app_tokens SET {', '.join(sets)}
                        WHERE id = %s
                        RETURNING id, name, description, token_prefix, scopes, is_active,
                                  expires_at, created_by_username, last_used_at, usage_count,
                                  revoked_at, revoked_by_username, created_at""",
                    tuple(params),
                )
                row = _serialize_row(dict(cur.fetchone()), "")
                conn.commit()
                return row
            return _serialize_row(dict(existing), "")
        finally:
            cur.close()
            conn.close()

    @app.delete("/api/v1/admin/app-tokens/{token_id}")
    def revoke_or_delete_app_token(
        token_id: int,
        hard_delete: bool = Query(default=False),
        current_user: dict = Depends(require_admin_or_manager),
    ):
        conn = get_db()
        cur = conn.cursor()
        try:
            if hard_delete:
                cur.execute("DELETE FROM api_app_tokens WHERE id = %s RETURNING id", (token_id,))
                deleted = cur.fetchone()
                if not deleted:
                    raise HTTPException(status_code=404, detail="Không tìm thấy App Token")
                conn.commit()
                return {"status": "deleted", "id": token_id}
            cur.execute(
                """UPDATE api_app_tokens
                   SET is_active = FALSE,
                       revoked_at = CURRENT_TIMESTAMP,
                       revoked_by_username = %s
                   WHERE id = %s
                   RETURNING id""",
                (current_user.get("username"), token_id),
            )
            revoked = cur.fetchone()
            if not revoked:
                raise HTTPException(status_code=404, detail="Không tìm thấy App Token")
            conn.commit()
            return {"status": "revoked", "id": token_id}
        finally:
            cur.close()
            conn.close()

    # ===================== 2. DANH MỤC TÀI NGUYÊN XUẤT & KIỂM TRA KẾT NỐI =====================

    @app.get("/api/v1/export/catalog")
    def get_export_catalog(caller: dict = Depends(require_export_auth)):
        return {
            "service": "Sao Mai VinTrans - Data Export REST API",
            "contract_basis": "Điều 6.3 & Phụ lục 01 Hợp đồng số TADU/02/10/26",
            "auth_mode": caller.get("auth_mode"),
            "actor": caller.get("actor"),
            "supported_formats": ["json", "excel"],
            "multi_sheet_excel_endpoint": "/api/v1/export/all/excel",
            "report_endpoints": [
                "/api/v1/export/reports/wait-time",
                "/api/v1/export/reports/technical",
                "/api/v1/export/reports/fuel-summary",
            ],
            "datasets": EXPORT_CATALOG,
        }


    # ===================== 3. TRUY VẤN DỮ LIỆU CHUẨN HÓA CHO TỪNG BẢNG PHỤ LỤC 01 =====================

    def _is_excel_fmt(fmt: Optional[str]) -> bool:
        return str(fmt or "").strip().lower() in ("excel", "xlsx", "xls")

    def _subtitle(caller: Dict[str, Any], d_from: Optional[date], d_to: Optional[date]) -> str:
        now_str = datetime.now(VN_TZ).strftime("%d/%m/%Y %H:%M:%S")
        rng = f"Từ {d_from} đến {d_to}" if (d_from or d_to) else "Toàn bộ thời gian"
        return f"Xuất lúc: {now_str} (UTC+7) | Kỳ lọc: {rng} | Nguồn gọi: {caller.get('actor')} ({caller.get('auth_mode')})"

    def _json_envelope(
        *,
        dataset: str,
        title: str,
        caller: Dict[str, Any],
        filters: Dict[str, Any],
        total: int,
        limit: int,
        offset: int,
        items: List[Dict[str, Any]],
        summary: Optional[Dict[str, Any]] = None,
    ) -> Dict[str, Any]:
        clean_filters = {k: (str(v) if isinstance(v, date) else v) for k, v in filters.items() if v is not None and v != ""}
        res = {
            "dataset": dataset,
            "title": title,
            "exported_at": datetime.now(VN_TZ).isoformat(),
            "auth_mode": caller.get("auth_mode"),
            "actor": caller.get("actor"),
            "filters": clean_filters,
            "total": total,
            "limit": limit,
            "offset": offset,
            "count": len(items),
            "items": items,
        }
        if summary is not None:
            res["summary"] = summary
        return res

    def _fetch_orders_dataset(
        cur,
        *,
        pub: str,
        ts_from: Optional[datetime],
        ts_to_excl: Optional[datetime],
        status_f: Optional[str] = None,
        plate: Optional[str] = None,
        customer_code: Optional[str] = None,
        driver_id: Optional[int] = None,
        search: Optional[str] = None,
        limit: int = 500,
        offset: int = 0,
    ) -> Tuple[int, List[Dict[str, Any]], Dict[str, Any]]:
        wheres = ["1=1"]
        params: List[Any] = []
        if ts_from:
            wheres.append("o.created_at >= %s")
            params.append(ts_from)
        if ts_to_excl:
            wheres.append("o.created_at < %s")
            params.append(ts_to_excl)
        if status_f and status_f.strip():
            wheres.append("LOWER(o.status) = LOWER(%s)")
            params.append(status_f.strip())
        if plate and plate.strip():
            wheres.append("UPPER(REPLACE(REPLACE(COALESCE(o.assigned_vehicle_plate,''),'-',''),'.','')) LIKE %s")
            norm_p = re.sub(r"[^A-Z0-9]", "", plate.upper())
            params.append(f"%{norm_p}%")
        if customer_code and customer_code.strip():
            wheres.append("(LOWER(COALESCE(o.customer_code,'')) = LOWER(%s) OR LOWER(COALESCE(c.code,'')) = LOWER(%s))")
            params.extend([customer_code.strip(), customer_code.strip()])
        if driver_id is not None:
            wheres.append("o.assigned_driver_id = %s")
            params.append(driver_id)
        if search and search.strip():
            kw = f"%{search.strip()}%"
            wheres.append(
                "(COALESCE(o.order_code,'') ILIKE %s OR COALESCE(o.assigned_vehicle_plate,'') ILIKE %s "
                "OR COALESCE(o.delivery_address,'') ILIKE %s OR COALESCE(c.name,'') ILIKE %s OR COALESCE(u.full_name,'') ILIKE %s)"
            )
            params.extend([kw, kw, kw, kw, kw])

        w_sql = " AND ".join(wheres)
        base_join = """
            FROM orders o
            LEFT JOIN products p ON p.id = o.product_id
            LEFT JOIN users u ON u.id = o.assigned_driver_id
            LEFT JOIN LATERAL (
                SELECT c1.*
                FROM customers c1
                WHERE (o.customer_code IS NOT NULL AND o.customer_code <> '' AND LOWER(c1.code) = LOWER(o.customer_code))
                   OR ((o.customer_code IS NULL OR o.customer_code = '') AND o.customer_group_id IS NOT NULL AND o.customer_group_id <> '' AND c1.zalo_group_id = o.customer_group_id)
                ORDER BY CASE WHEN LOWER(c1.code) = LOWER(COALESCE(o.customer_code,'')) THEN 0 ELSE 1 END, c1.is_active DESC, c1.id ASC
                LIMIT 1
            ) c ON TRUE
        """
        cur.execute(
            f"""SELECT COUNT(*) AS total,
                       COALESCE(SUM(COALESCE(o.cargo_weight_tons, 0)), 0) AS sum_cargo_tons,
                       COALESCE(SUM(COALESCE(o.weigh_slip_tonnage, 0)), 0) AS sum_weigh_tons,
                       COUNT(*) FILTER (WHERE o.status = 'completed') AS completed_count
                {base_join}
                WHERE {w_sql}""",
            tuple(params),
        )
        agg = cur.fetchone()
        total = int(agg["total"] or 0)
        summary = {
            "total_orders": total,
            "completed_orders": int(agg["completed_count"] or 0),
            "total_cargo_weight_tons": round(float(agg["sum_cargo_tons"] or 0), 3),
            "total_weigh_slip_tons": round(float(agg["sum_weigh_tons"] or 0), 3),
        }

        cur.execute(
            f"""SELECT o.id, o.order_code, o.factory_code, o.status, o.created_at, o.updated_at,
                       COALESCE(o.customer_code, c.code) AS customer_code,
                       c.name AS customer_name, c.tax_code AS customer_tax_code,
                       c.phone AS customer_phone,
                       COALESCE(o.customer_group_id, c.zalo_group_id) AS zalo_group_id,
                       c.zalo_group_name,
                       p.code AS product_code, p.name AS product_name, o.product_detail,
                       o.cargo_weight_tons, o.weigh_slip_tonnage, o.weigh_slip_code,
                       o.transport_type, o.carrier_name,
                       o.assigned_vehicle_plate, o.assigned_driver_id,
                       u.username AS driver_username, u.full_name AS driver_name, u.phone AS driver_phone,
                       o.pickup_address, o.pickup_lat, o.pickup_lng,
                       o.delivery_address, o.delivery_lat, o.delivery_lng,
                       o.pump_slip_before_time, o.pump_slip_before_odo_km, o.pump_slip_before_photo_url,
                       o.pump_slip_before_gps_lat, o.pump_slip_before_gps_lng, o.pump_slip_before_zalo_status,
                       o.weigh_slip_time, o.weigh_slip_photo_url,
                       o.weigh_slip_gps_lat, o.weigh_slip_gps_lng, o.weigh_slip_ocr_summary, o.weigh_slip_zalo_status,
                       o.arrival_photo_time, o.arrival_photo_odo_km, o.arrival_photo_photo_url_compat,
                       o.arrival_photo_url, o.arrival_photo_note,
                       o.arrival_photo_gps_lat, o.arrival_photo_gps_lng, o.arrival_photo_zalo_status,
                       o.delivery_slip_time, o.delivery_slip_photo_url, o.delivery_slip_note,
                       o.delivery_slip_gps_lat, o.delivery_slip_gps_lng, o.delivery_slip_ocr_summary, o.delivery_slip_zalo_status,
                       o.has_breakdown, o.breakdown_status, o.breakdown_reason, o.breakdown_time, o.breakdown_photo_url,
                       o.repair_status, o.repair_note, o.repair_time, o.repair_photo_url
                FROM (
                    SELECT o0.*, o0.arrival_photo_url AS arrival_photo_photo_url_compat
                    FROM orders o0
                ) o
                LEFT JOIN products p ON p.id = o.product_id
                LEFT JOIN users u ON u.id = o.assigned_driver_id
                LEFT JOIN LATERAL (
                    SELECT c1.*
                    FROM customers c1
                    WHERE (o.customer_code IS NOT NULL AND o.customer_code <> '' AND LOWER(c1.code) = LOWER(o.customer_code))
                       OR ((o.customer_code IS NULL OR o.customer_code = '') AND o.customer_group_id IS NOT NULL AND o.customer_group_id <> '' AND c1.zalo_group_id = o.customer_group_id)
                    ORDER BY CASE WHEN LOWER(c1.code) = LOWER(COALESCE(o.customer_code,'')) THEN 0 ELSE 1 END, c1.is_active DESC, c1.id ASC
                    LIMIT 1
                ) c ON TRUE
                WHERE {w_sql}
                ORDER BY o.created_at DESC, o.id DESC
                LIMIT %s OFFSET %s""",
            tuple(params + [limit, offset]),
        )
        items = []
        for r in cur.fetchall():
            d = dict(r)
            d.pop("arrival_photo_photo_url_compat", None)
            t_arr = r.get("arrival_photo_time")
            t_del = r.get("delivery_slip_time")
            wait_mins = None
            if isinstance(t_arr, datetime) and isinstance(t_del, datetime) and t_del >= t_arr:
                wait_mins = round((t_del - t_arr).total_seconds() / 60.0, 1)
            d["wait_at_delivery_minutes"] = wait_mins
            items.append(_serialize_row(d, pub))
        return total, items, summary


    ORDERS_EXCEL_COLS: List[Tuple[str, str]] = [
        ("__stt__", "STT"),
        ("order_code", "Mã đơn hàng"),
        ("factory_code", "Mã nhà máy"),
        ("created_at", "Ngày tạo"),
        ("status", "Trạng thái"),
        ("customer_code", "Mã khách hàng"),
        ("customer_name", "Tên khách hàng"),
        ("customer_tax_code", "Mã số thuế KH"),
        ("customer_phone", "SĐT khách hàng"),
        ("zalo_group_name", "Nhóm Zalo OA"),
        ("product_name", "Sản phẩm"),
        ("product_detail", "Chi tiết hàng hóa"),
        ("cargo_weight_tons", "KL đơn (tấn)"),
        ("weigh_slip_tonnage", "KL phiếu cân (tấn)"),
        ("weigh_slip_code", "Số phiếu cân"),
        ("transport_type", "Hình thức VC"),
        ("carrier_name", "Đơn vị VC"),
        ("assigned_vehicle_plate", "Biển số xe"),
        ("driver_name", "Tài xế"),
        ("driver_phone", "SĐT tài xế"),
        ("pickup_address", "Nơi nhận"),
        ("delivery_address", "Điểm giao"),
        ("pump_slip_before_time", "Giờ B1 (Trước bơm/Vào NM)"),
        ("pump_slip_before_odo_km", "ODO B1 (km)"),
        ("weigh_slip_time", "Giờ B2 (Phiếu cân)"),
        ("arrival_photo_time", "Giờ B3 (Đến điểm giao)"),
        ("arrival_photo_odo_km", "ODO B3 (km)"),
        ("delivery_slip_time", "Giờ B4 (Giao xong)"),
        ("wait_at_delivery_minutes", "TG chờ tại điểm giao (phút)"),
        ("pump_slip_before_photo_url", "Ảnh B1"),
        ("weigh_slip_photo_url", "Ảnh Phiếu cân"),
        ("arrival_photo_url", "Ảnh B3 Đến giao"),
        ("delivery_slip_photo_url", "Ảnh Phiếu giao"),
        ("delivery_slip_note", "Ghi chú giao hàng"),
    ]

    @app.get("/api/v1/export/orders")
    @app.get("/api/v1/export/delivery-logs")
    @app.get("/api/v1/export/orders/excel")
    def export_orders(
        request: Request,
        from_date: Optional[str] = Query(default=None),
        to_date: Optional[str] = Query(default=None),
        month: Optional[str] = Query(default=None),
        status: Optional[str] = Query(default=None),
        plate_number: Optional[str] = Query(default=None),
        customer_code: Optional[str] = Query(default=None),
        driver_id: Optional[int] = Query(default=None),
        search: Optional[str] = Query(default=None),
        limit: int = Query(default=500, ge=1, le=5000),
        offset: int = Query(default=0, ge=0),
        format: str = Query(default="json"),
        caller: dict = Depends(require_export_auth),
    ):
        want_excel = _is_excel_fmt(format) or request.url.path.endswith("/excel")
        d_from, d_to, ts_from, ts_to_excl = _resolve_date_window(from_date, to_date, month)
        eff_limit = 5000 if want_excel else limit
        eff_offset = 0 if want_excel else offset
        conn = get_db()
        cur = conn.cursor()
        try:
            total, items, summary = _fetch_orders_dataset(
                cur,
                pub=public_host_getter(),
                ts_from=ts_from,
                ts_to_excl=ts_to_excl,
                status_f=status,
                plate=plate_number,
                customer_code=customer_code,
                driver_id=driver_id,
                search=search,
                limit=eff_limit,
                offset=eff_offset,
            )
        finally:
            cur.close()
            conn.close()

        if want_excel:
            xlsx = _build_excel_bytes(
                [("Don_hang_giao_nhan", "BÁO CÁO ĐƠN HÀNG & NHẬT KÝ GIAO HÀNG (PHỤ LỤC 01)", ORDERS_EXCEL_COLS, items)],
                _subtitle(caller, d_from, d_to),
            )
            return _excel_http_response(xlsx, "don_hang_nhat_ky_giao_hang")

        return _json_envelope(
            dataset="orders",
            title="Đơn hàng & Nhật ký giao hàng",
            caller=caller,
            filters={
                "from_date": d_from,
                "to_date": d_to,
                "month": month,
                "status": status,
                "plate_number": plate_number,
                "customer_code": customer_code,
                "driver_id": driver_id,
                "search": search,
            },
            total=total,
            limit=limit,
            offset=offset,
            items=items,
            summary=summary,
        )

    @app.get("/api/v1/export/trip-milestones")
    @app.get("/api/v1/export/moc-chuyen")
    @app.get("/api/v1/export/trip-milestones/excel")
    def export_trip_milestones(
        request: Request,
        from_date: Optional[str] = Query(default=None),
        to_date: Optional[str] = Query(default=None),
        month: Optional[str] = Query(default=None),
        plate_number: Optional[str] = Query(default=None),
        customer_code: Optional[str] = Query(default=None),
        limit: int = Query(default=500, ge=1, le=5000),
        offset: int = Query(default=0, ge=0),
        format: str = Query(default="json"),
        caller: dict = Depends(require_export_auth),
    ):
        want_excel = _is_excel_fmt(format) or request.url.path.endswith("/excel")
        d_from, d_to, ts_from, ts_to_excl = _resolve_date_window(from_date, to_date, month)
        conn = get_db()
        cur = conn.cursor()
        try:
            total, raw_orders, _ = _fetch_orders_dataset(
                cur,
                pub=public_host_getter(),
                ts_from=ts_from,
                ts_to_excl=ts_to_excl,
                plate=plate_number,
                customer_code=customer_code,
                limit=5000 if want_excel else limit,
                offset=0 if want_excel else offset,
            )
            items = [
                {
                    "order_id": o["id"],
                    "order_code": o["order_code"],
                    "status": o["status"],
                    "plate_number": o["assigned_vehicle_plate"],
                    "driver_name": o["driver_name"],
                    "customer_code": o["customer_code"],
                    "customer_name": o["customer_name"],
                    "delivery_address": o["delivery_address"],
                    "step1_factory_in_time": o["pump_slip_before_time"],
                    "step1_odo_km": o["pump_slip_before_odo_km"],
                    "step1_gps_lat": o["pump_slip_before_gps_lat"],
                    "step1_gps_lng": o["pump_slip_before_gps_lng"],
                    "step2_weigh_time": o["weigh_slip_time"],
                    "step2_weigh_tons": o["weigh_slip_tonnage"],
                    "step3_arrive_time": o["arrival_photo_time"],
                    "step3_odo_km": o["arrival_photo_odo_km"],
                    "step3_gps_lat": o["arrival_photo_gps_lat"],
                    "step3_gps_lng": o["arrival_photo_gps_lng"],
                    "step4_pump_done_time": o["delivery_slip_time"],
                    "step4_gps_lat": o["delivery_slip_gps_lat"],
                    "step4_gps_lng": o["delivery_slip_gps_lng"],
                    "wait_duration_minutes": o["wait_at_delivery_minutes"],
                    "wait_note": o["arrival_photo_note"] or o["delivery_slip_note"],
                    "over_120m_flag": bool(o["wait_at_delivery_minutes"] and o["wait_at_delivery_minutes"] > 120),
                }
                for o in raw_orders
            ]
        finally:
            cur.close()
            conn.close()

        cols = [
            ("__stt__", "STT"),
            ("order_code", "Mã lấy hàng / Đơn"),
            ("plate_number", "Biển số xe"),
            ("driver_name", "Tài xế"),
            ("customer_code", "Mã KH"),
            ("customer_name", "Khách hàng"),
            ("delivery_address", "Điểm giao"),
            ("step1_factory_in_time", "Giờ vào NM (B1)"),
            ("step1_odo_km", "ODO B1 (km)"),
            ("step2_weigh_time", "Giờ cân (B2)"),
            ("step2_weigh_tons", "Số tấn cân"),
            ("step3_arrive_time", "Giờ ĐẾN điểm giao (B3)"),
            ("step3_odo_km", "ODO B3 (km)"),
            ("step4_pump_done_time", "Giờ BƠM XONG / Giao (B4)"),
            ("wait_duration_minutes", "TG tại điểm giao (phút)"),
            ("over_120m_flag", "Quá 120 phút"),
            ("wait_note", "Nguyên nhân / Ghi chú"),
        ]
        if want_excel:
            xlsx = _build_excel_bytes(
                [("Moc_gio_chuyen", "MỐC GIỜ CHUYẾN & THỜI GIAN TẠI ĐIỂM GIAO (MocChuyen)", cols, items)],
                _subtitle(caller, d_from, d_to),
            )
            return _excel_http_response(xlsx, "moc_gio_chuyen")
        return _json_envelope(
            dataset="trip-milestones",
            title="Mốc giờ chuyến & Thời gian chờ tại điểm giao",
            caller=caller,
            filters={"from_date": d_from, "to_date": d_to, "month": month, "plate_number": plate_number, "customer_code": customer_code},
            total=total,
            limit=limit,
            offset=offset,
            items=items,
        )

    @app.get("/api/v1/export/slips")
    @app.get("/api/v1/export/phieu-can-giao")
    @app.get("/api/v1/export/slips/excel")
    def export_slips(
        request: Request,
        from_date: Optional[str] = Query(default=None),
        to_date: Optional[str] = Query(default=None),
        month: Optional[str] = Query(default=None),
        slip_type: Optional[str] = Query(default=None, description="weigh_slip hoặc delivery_slip"),
        plate_number: Optional[str] = Query(default=None),
        customer_code: Optional[str] = Query(default=None),
        limit: int = Query(default=500, ge=1, le=5000),
        offset: int = Query(default=0, ge=0),
        format: str = Query(default="json"),
        caller: dict = Depends(require_export_auth),
    ):
        want_excel = _is_excel_fmt(format) or request.url.path.endswith("/excel")
        d_from, d_to, ts_from, ts_to_excl = _resolve_date_window(from_date, to_date, month)
        conn = get_db()
        cur = conn.cursor()
        try:
            _, raw_orders, _ = _fetch_orders_dataset(
                cur,
                pub=public_host_getter(),
                ts_from=ts_from,
                ts_to_excl=ts_to_excl,
                plate=plate_number,
                customer_code=customer_code,
                limit=5000,
                offset=0,
            )
            all_slips: List[Dict[str, Any]] = []
            st_norm = (slip_type or "").strip().lower()
            for o in raw_orders:
                if st_norm in ("", "weigh_slip", "weigh") and (o.get("weigh_slip_photo_url") or o.get("weigh_slip_time")):
                    all_slips.append({
                        "order_id": o["id"],
                        "order_code": o["order_code"],
                        "slip_type": "weigh_slip",
                        "slip_type_label": "Phiếu cân",
                        "plate_number": o["assigned_vehicle_plate"],
                        "driver_name": o["driver_name"],
                        "customer_code": o["customer_code"],
                        "customer_name": o["customer_name"],
                        "slip_code": o["weigh_slip_code"],
                        "tonnage": o["weigh_slip_tonnage"],
                        "captured_at": o["weigh_slip_time"],
                        "photo_url": o["weigh_slip_photo_url"],
                        "ocr_summary": o["weigh_slip_ocr_summary"],
                        "zalo_status": o["weigh_slip_zalo_status"],
                    })
                if st_norm in ("", "delivery_slip", "delivery") and (o.get("delivery_slip_photo_url") or o.get("delivery_slip_time")):
                    all_slips.append({
                        "order_id": o["id"],
                        "order_code": o["order_code"],
                        "slip_type": "delivery_slip",
                        "slip_type_label": "Phiếu giao hàng",
                        "plate_number": o["assigned_vehicle_plate"],
                        "driver_name": o["driver_name"],
                        "customer_code": o["customer_code"],
                        "customer_name": o["customer_name"],
                        "slip_code": o["weigh_slip_code"],
                        "tonnage": o["weigh_slip_tonnage"] or o["cargo_weight_tons"],
                        "captured_at": o["delivery_slip_time"],
                        "photo_url": o["delivery_slip_photo_url"],
                        "ocr_summary": o["delivery_slip_ocr_summary"],
                        "zalo_status": o["delivery_slip_zalo_status"],
                        "note": o["delivery_slip_note"],
                    })
            total = len(all_slips)
            items = all_slips if want_excel else all_slips[offset : offset + limit]
        finally:
            cur.close()
            conn.close()

        cols = [
            ("__stt__", "STT"),
            ("order_code", "Mã lấy hàng / Đơn"),
            ("slip_type_label", "Loại chứng từ"),
            ("plate_number", "Biển số xe"),
            ("driver_name", "Tài xế"),
            ("customer_code", "Mã KH"),
            ("customer_name", "Khách hàng"),
            ("slip_code", "Mã phiếu"),
            ("tonnage", "Số tấn"),
            ("captured_at", "Giờ chụp / Ghi nhận"),
            ("zalo_status", "Trạng thái gửi Zalo"),
            ("ocr_summary", "Tóm tắt OCR"),
            ("photo_url", "URL ảnh phiếu"),
        ]
        if want_excel:
            xlsx = _build_excel_bytes(
                [("Phieu_can_phieu_giao", "CHỨNG TỪ PHIẾU CÂN & PHIẾU GIAO HÀNG (PhieuCan, PhieuGiao)", cols, items)],
                _subtitle(caller, d_from, d_to),
            )
            return _excel_http_response(xlsx, "phieu_can_phieu_giao")
        return _json_envelope(
            dataset="slips",
            title="Chứng từ Phiếu cân & Phiếu giao hàng",
            caller=caller,
            filters={"from_date": d_from, "to_date": d_to, "month": month, "slip_type": slip_type, "plate_number": plate_number, "customer_code": customer_code},
            total=total,
            limit=limit,
            offset=offset,
            items=items,
        )

    def _fetch_daily_inspections(
        cur,
        *,
        pub: str,
        d_from: Optional[date],
        d_to: Optional[date],
        plate: Optional[str] = None,
        driver_id: Optional[int] = None,
        flag_status: Optional[str] = None,
        limit: int = 500,
        offset: int = 0,
    ) -> Tuple[int, List[Dict[str, Any]]]:
        wheres = ["1=1"]
        params: List[Any] = []
        if d_from:
            wheres.append("k.check_date >= %s")
            params.append(d_from)
        if d_to:
            wheres.append("k.check_date <= %s")
            params.append(d_to)
        if plate and plate.strip():
            wheres.append("UPPER(REPLACE(REPLACE(k.plate_number,'-',''),'.','')) LIKE %s")
            params.append(f"%{re.sub(r'[^A-Z0-9]', '', plate.upper())}%")
        if driver_id is not None:
            wheres.append("k.driver_id = %s")
            params.append(driver_id)
        if flag_status and flag_status.strip():
            wheres.append("LOWER(COALESCE(k.flag_status,'')) = LOWER(%s)")
            params.append(flag_status.strip())
        w_sql = " AND ".join(wheres)
        cur.execute(f"SELECT COUNT(*) AS total FROM kiem_tra_dau_ngay k WHERE {w_sql}", tuple(params))
        total = int(cur.fetchone()["total"] or 0)
        cur.execute(
            f"""SELECT k.id, k.check_date, k.plate_number, k.driver_id,
                       d.username AS driver_username, d.full_name AS driver_name,
                       k.completed_at, k.created_at,
                       k.img_front_underbody, k.img_rear_underbody,
                       k.img_left_side, k.img_right_side, k.img_dashboard,
                       k.gps_lat, k.gps_lng, k.gps_accuracy, k.device_id,
                       k.km_ocr, k.km_confirmed,
                       k.flag_deviation_km, k.has_abnormal_flag, k.flag_reason,
                       k.flag_status, k.flag_resolved_by,
                       rv.full_name AS resolved_by_name, k.flag_resolved_at
                FROM kiem_tra_dau_ngay k
                LEFT JOIN users d ON d.id = k.driver_id
                LEFT JOIN users rv ON rv.id = k.flag_resolved_by
                WHERE {w_sql}
                ORDER BY k.check_date DESC, k.id DESC
                LIMIT %s OFFSET %s""",
            tuple(params + [limit, offset]),
        )
        items = []
        for r in cur.fetchall():
            row_d = dict(r)
            if str(row_d.get("flag_status") or "").strip().lower() == "rejected":
                # Ẩn bộ 5 ảnh chưa đạt yêu cầu theo đúng nghiệp vụ chuẩn hóa
                for img_col in ("img_front_underbody", "img_rear_underbody", "img_left_side", "img_right_side", "img_dashboard"):
                    row_d[img_col] = None
            items.append(_serialize_row(row_d, pub))
        return total, items

    INSPECTIONS_EXCEL_COLS: List[Tuple[str, str]] = [
        ("__stt__", "STT"),
        ("check_date", "Ngày kiểm tra"),
        ("plate_number", "Biển số xe"),
        ("driver_name", "Tài xế"),
        ("completed_at", "Giờ hoàn tất 5 ảnh"),
        ("km_ocr", "Km OCR (km)"),
        ("km_confirmed", "Km xác nhận (km)"),
        ("flag_deviation_km", "Cờ lệch Km (>20km)"),
        ("has_abnormal_flag", "Cờ bất thường"),
        ("flag_status", "Trạng thái duyệt"),
        ("flag_reason", "Ghi chú / Lý do cờ"),
        ("resolved_by_name", "Người duyệt"),
        ("flag_resolved_at", "Thời gian duyệt"),
        ("gps_lat", "GPS Lat"),
        ("gps_lng", "GPS Lng"),
        ("img_front_underbody", "Ảnh 1 - Gầm trước"),
        ("img_rear_underbody", "Ảnh 2 - Gầm sau"),
        ("img_left_side", "Ảnh 3 - Hông trái"),
        ("img_right_side", "Ảnh 4 - Hông phải"),
        ("img_dashboard", "Ảnh 5 - Táp lô ODO"),
    ]

    @app.get("/api/v1/export/daily-inspections")
    @app.get("/api/v1/export/kiem-tra-dau-ngay")
    @app.get("/api/v1/export/daily-inspections/excel")
    def export_daily_inspections(
        request: Request,
        from_date: Optional[str] = Query(default=None),
        to_date: Optional[str] = Query(default=None),
        month: Optional[str] = Query(default=None),
        plate_number: Optional[str] = Query(default=None),
        driver_id: Optional[int] = Query(default=None),
        flag_status: Optional[str] = Query(default=None),
        limit: int = Query(default=500, ge=1, le=5000),
        offset: int = Query(default=0, ge=0),
        format: str = Query(default="json"),
        caller: dict = Depends(require_export_auth),
    ):
        want_excel = _is_excel_fmt(format) or request.url.path.endswith("/excel")
        d_from, d_to, _, _ = _resolve_date_window(from_date, to_date, month)
        conn = get_db()
        cur = conn.cursor()
        try:
            total, items = _fetch_daily_inspections(
                cur,
                pub=public_host_getter(),
                d_from=d_from,
                d_to=d_to,
                plate=plate_number,
                driver_id=driver_id,
                flag_status=flag_status,
                limit=5000 if want_excel else limit,
                offset=0 if want_excel else offset,
            )
        finally:
            cur.close()
            conn.close()

        if want_excel:
            xlsx = _build_excel_bytes(
                [("Kiem_tra_dau_ngay", "KIỂM TRA XE 5 ẢNH ĐẦU NGÀY (KiemTraDauNgay)", INSPECTIONS_EXCEL_COLS, items)],
                _subtitle(caller, d_from, d_to),
            )
            return _excel_http_response(xlsx, "kiem_tra_5_anh_dau_ngay")
        return _json_envelope(
            dataset="daily-inspections",
            title="Kiểm tra xe 5 ảnh đầu ngày",
            caller=caller,
            filters={"from_date": d_from, "to_date": d_to, "month": month, "plate_number": plate_number, "driver_id": driver_id, "flag_status": flag_status},
            total=total,
            limit=limit,
            offset=offset,
            items=items,
        )

    def _fetch_breakdowns_dataset(
        cur,
        *,
        pub: str,
        ts_from: Optional[datetime],
        ts_to_excl: Optional[datetime],
        plate: Optional[str] = None,
        source: Optional[str] = None,
        limit: int = 500,
        offset: int = 0,
    ) -> Tuple[int, List[Dict[str, Any]]]:
        union_sql = """
            SELECT
                'pre_trip' AS source,
                b.id AS record_id,
                NULL::varchar AS order_code,
                b.plate_number,
                u.full_name AS driver_name,
                b.category,
                b.description,
                b.img_url AS photo_url,
                b.decision,
                du.full_name AS decided_by_name,
                b.decided_at,
                NULL::varchar AS repair_status,
                NULL::text AS repair_note,
                NULL::text AS repair_photo_url,
                b.created_at AS reported_at
            FROM bao_hong b
            LEFT JOIN users u ON u.id = b.driver_id
            LEFT JOIN users du ON du.id = b.decided_by
            UNION ALL
            SELECT
                'on_trip' AS source,
                o.id AS record_id,
                o.order_code,
                o.assigned_vehicle_plate AS plate_number,
                COALESCE(u2.full_name, o.breakdown_reported_by) AS driver_name,
                'Sự cố trên chuyến' AS category,
                o.breakdown_reason AS description,
                o.breakdown_photo_url AS photo_url,
                o.breakdown_status AS decision,
                o.repair_by AS decided_by_name,
                o.repair_time AS decided_at,
                o.repair_status,
                o.repair_note,
                o.repair_photo_url,
                COALESCE(o.breakdown_time, o.created_at) AS reported_at
            FROM orders o
            LEFT JOIN users u2 ON u2.id = o.assigned_driver_id
            WHERE o.has_breakdown = TRUE OR (o.breakdown_photo_url IS NOT NULL AND o.breakdown_photo_url <> '')
        """
        wheres = ["1=1"]
        params: List[Any] = []
        if ts_from:
            wheres.append("t.reported_at >= %s")
            params.append(ts_from)
        if ts_to_excl:
            wheres.append("t.reported_at < %s")
            params.append(ts_to_excl)
        if plate and plate.strip():
            wheres.append("UPPER(REPLACE(REPLACE(COALESCE(t.plate_number,''),'-',''),'.','')) LIKE %s")
            params.append(f"%{re.sub(r'[^A-Z0-9]', '', plate.upper())}%")
        if source and source.strip():
            wheres.append("LOWER(t.source) = LOWER(%s)")
            params.append(source.strip())
        w_sql = " AND ".join(wheres)
        cur.execute(f"SELECT COUNT(*) AS total FROM ({union_sql}) t WHERE {w_sql}", tuple(params))
        total = int(cur.fetchone()["total"] or 0)
        cur.execute(
            f"""SELECT * FROM ({union_sql}) t
                WHERE {w_sql}
                ORDER BY t.reported_at DESC NULLS LAST, t.record_id DESC
                LIMIT %s OFFSET %s""",
            tuple(params + [limit, offset]),
        )
        return total, [_serialize_row(dict(r), pub) for r in cur.fetchall()]

    BREAKDOWNS_EXCEL_COLS: List[Tuple[str, str]] = [
        ("__stt__", "STT"),
        ("reported_at", "Thời điểm báo hỏng"),
        ("source", "Nguồn phát sinh"),
        ("plate_number", "Biển số xe"),
        ("driver_name", "Tài xế / Người báo"),
        ("order_code", "Mã đơn liên quan"),
        ("category", "Hạng mục"),
        ("description", "Mô tả hư hỏng"),
        ("decision", "Quyết định xử lý"),
        ("decided_by_name", "Người xử lý"),
        ("decided_at", "Giờ xử lý"),
        ("repair_status", "Trạng thái sửa chữa"),
        ("repair_note", "Ghi chú nghiệm thu sửa"),
        ("photo_url", "Ảnh hư hỏng"),
        ("repair_photo_url", "Ảnh sau sửa chữa"),
    ]

    @app.get("/api/v1/export/breakdowns")
    @app.get("/api/v1/export/bao-hong")
    @app.get("/api/v1/export/breakdowns/excel")
    def export_breakdowns(
        request: Request,
        from_date: Optional[str] = Query(default=None),
        to_date: Optional[str] = Query(default=None),
        month: Optional[str] = Query(default=None),
        plate_number: Optional[str] = Query(default=None),
        source: Optional[str] = Query(default=None, description="pre_trip hoặc on_trip"),
        limit: int = Query(default=500, ge=1, le=5000),
        offset: int = Query(default=0, ge=0),
        format: str = Query(default="json"),
        caller: dict = Depends(require_export_auth),
    ):
        want_excel = _is_excel_fmt(format) or request.url.path.endswith("/excel")
        d_from, d_to, ts_from, ts_to_excl = _resolve_date_window(from_date, to_date, month)
        conn = get_db()
        cur = conn.cursor()
        try:
            total, items = _fetch_breakdowns_dataset(
                cur,
                pub=public_host_getter(),
                ts_from=ts_from,
                ts_to_excl=ts_to_excl,
                plate=plate_number,
                source=source,
                limit=5000 if want_excel else limit,
                offset=0 if want_excel else offset,
            )
        finally:
            cur.close()
            conn.close()

        if want_excel:
            xlsx = _build_excel_bytes(
                [("Bao_hong_su_co", "BÁO HỎNG PHƯƠNG TIỆN & SỰ CỐ DỌC ĐƯỜNG (BaoHong)", BREAKDOWNS_EXCEL_COLS, items)],
                _subtitle(caller, d_from, d_to),
            )
            return _excel_http_response(xlsx, "bao_hong_su_co")
        return _json_envelope(
            dataset="breakdowns",
            title="Báo hỏng phương tiện & Sự cố dọc đường",
            caller=caller,
            filters={"from_date": d_from, "to_date": d_to, "month": month, "plate_number": plate_number, "source": source},
            total=total,
            limit=limit,
            offset=offset,
            items=items,
        )

    def _fetch_fuel_dataset(
        cur,
        *,
        pub: str,
        ts_from: Optional[datetime],
        ts_to_excl: Optional[datetime],
        plate: Optional[str] = None,
        status_f: Optional[str] = None,
        gas_station_id: Optional[int] = None,
        limit: int = 500,
        offset: int = 0,
    ) -> Tuple[int, List[Dict[str, Any]], Dict[str, Any]]:
        union_sql = """
            SELECT
                'fuel_request' AS record_source,
                fr.id,
                fr.requested_at AS event_time,
                fr.completed_at,
                fr.plate_number,
                fr.driver_id,
                COALESCE(fr.driver_name, u.full_name) AS driver_name,
                fr.gas_station_id,
                COALESCE(fr.gas_station_name, gs.name) AS gas_station_name,
                fr.order_id,
                fr.order_code,
                fr.status,
                fr.before_odo_km,
                fr.after_odo_km,
                fr.liters_filled AS liters_actual,
                fr.ai_liters_filled AS liters_ocr,
                fr.before_taplo_photo_url,
                fr.after_taplo_photo_url,
                fr.fuel_tank_photo_url,
                fr.fuel_receipt_photo_url,
                fr.request_gps_lat AS gps_lat,
                fr.request_gps_lng AS gps_lng,
                fr.approved_by_name,
                fr.approved_at,
                fr.ai_anomaly_flag AS anomaly_flag,
                COALESCE(fr.completion_note, fr.request_note) AS note
            FROM fuel_requests fr
            LEFT JOIN users u ON u.id = fr.driver_id
            LEFT JOIN gas_stations gs ON gs.id = fr.gas_station_id
            UNION ALL
            SELECT
                'legacy_cap_dau' AS record_source,
                cd.id,
                cd.created_at AS event_time,
                cd.created_at AS completed_at,
                cd.plate_number,
                cd.driver_id,
                u2.full_name AS driver_name,
                cd.gas_station_id,
                gs2.name AS gas_station_name,
                cd.order_id,
                o2.order_code,
                COALESCE(cd.approval_status, 'completed') AS status,
                NULL::double precision AS before_odo_km,
                NULL::double precision AS after_odo_km,
                cd.liters_actual,
                cd.liters_ocr,
                cd.img_meter AS before_taplo_photo_url,
                NULL::text AS after_taplo_photo_url,
                NULL::text AS fuel_tank_photo_url,
                cd.img_receipt AS fuel_receipt_photo_url,
                cd.gps_lat,
                cd.gps_lng,
                au.full_name AS approved_by_name,
                cd.created_at AS approved_at,
                (COALESCE(cd.flag_location_mismatch, FALSE) OR COALESCE(cd.flag_quota_exceeded, FALSE)) AS anomaly_flag,
                cd.fuel_type AS note
            FROM cap_dau cd
            LEFT JOIN users u2 ON u2.id = cd.driver_id
            LEFT JOIN gas_stations gs2 ON gs2.id = cd.gas_station_id
            LEFT JOIN orders o2 ON o2.id = cd.order_id
            LEFT JOIN users au ON au.id = cd.approved_by
        """
        wheres = ["1=1"]
        params: List[Any] = []
        if ts_from:
            wheres.append("f.event_time >= %s")
            params.append(ts_from)
        if ts_to_excl:
            wheres.append("f.event_time < %s")
            params.append(ts_to_excl)
        if plate and plate.strip():
            wheres.append("UPPER(REPLACE(REPLACE(COALESCE(f.plate_number,''),'-',''),'.','')) LIKE %s")
            params.append(f"%{re.sub(r'[^A-Z0-9]', '', plate.upper())}%")
        if status_f and status_f.strip():
            wheres.append("LOWER(COALESCE(f.status,'')) = LOWER(%s)")
            params.append(status_f.strip())
        if gas_station_id is not None:
            wheres.append("f.gas_station_id = %s")
            params.append(gas_station_id)
        w_sql = " AND ".join(wheres)
        cur.execute(
            f"""SELECT COUNT(*) AS total,
                       COALESCE(SUM(COALESCE(f.liters_actual, 0)), 0) AS total_liters
                FROM ({union_sql}) f WHERE {w_sql}""",
            tuple(params),
        )
        agg = cur.fetchone()
        total = int(agg["total"] or 0)
        summary = {"total_records": total, "total_liters_actual": round(float(agg["total_liters"] or 0), 2)}
        cur.execute(
            f"""SELECT * FROM ({union_sql}) f
                WHERE {w_sql}
                ORDER BY f.event_time DESC NULLS LAST, f.id DESC
                LIMIT %s OFFSET %s""",
            tuple(params + [limit, offset]),
        )
        return total, [_serialize_row(dict(r), pub) for r in cur.fetchall()], summary

    FUEL_EXCEL_COLS: List[Tuple[str, str]] = [
        ("__stt__", "STT"),
        ("event_time", "Thời điểm đề xuất"),
        ("completed_at", "Thời điểm hoàn tất"),
        ("plate_number", "Biển số xe"),
        ("driver_name", "Tài xế"),
        ("gas_station_name", "Cây dầu"),
        ("order_code", "Mã đơn hàng"),
        ("status", "Trạng thái"),
        ("before_odo_km", "ODO trước đổ (km)"),
        ("after_odo_km", "ODO sau đổ (km)"),
        ("liters_actual", "Số lít thực tế"),
        ("liters_ocr", "Số lít OCR"),
        ("approved_by_name", "Người duyệt"),
        ("anomaly_flag", "Cờ bất thường"),
        ("before_taplo_photo_url", "Ảnh Taplo trước đổ"),
        ("after_taplo_photo_url", "Ảnh Taplo sau đổ"),
        ("fuel_tank_photo_url", "Ảnh Miệng bình dầu đầy"),
        ("fuel_receipt_photo_url", "Ảnh Phiếu dầu"),
    ]

    @app.get("/api/v1/export/fuel-supplies")
    @app.get("/api/v1/export/cap-dau")
    @app.get("/api/v1/export/fuel-supplies/excel")
    def export_fuel_supplies(
        request: Request,
        from_date: Optional[str] = Query(default=None),
        to_date: Optional[str] = Query(default=None),
        month: Optional[str] = Query(default=None),
        plate_number: Optional[str] = Query(default=None),
        status: Optional[str] = Query(default=None),
        gas_station_id: Optional[int] = Query(default=None),
        limit: int = Query(default=500, ge=1, le=5000),
        offset: int = Query(default=0, ge=0),
        format: str = Query(default="json"),
        caller: dict = Depends(require_export_auth),
    ):
        want_excel = _is_excel_fmt(format) or request.url.path.endswith("/excel")
        d_from, d_to, ts_from, ts_to_excl = _resolve_date_window(from_date, to_date, month)
        conn = get_db()
        cur = conn.cursor()
        try:
            total, items, summary = _fetch_fuel_dataset(
                cur,
                pub=public_host_getter(),
                ts_from=ts_from,
                ts_to_excl=ts_to_excl,
                plate=plate_number,
                status_f=status,
                gas_station_id=gas_station_id,
                limit=5000 if want_excel else limit,
                offset=0 if want_excel else offset,
            )
        finally:
            cur.close()
            conn.close()

        if want_excel:
            xlsx = _build_excel_bytes(
                [("Cap_dau_doi_soat", "BÁO CÁO CẤP DẦU & ĐỐI SOÁT NHIÊN LIỆU (CapDau)", FUEL_EXCEL_COLS, items)],
                _subtitle(caller, d_from, d_to),
            )
            return _excel_http_response(xlsx, "cap_dau_doi_soat")
        return _json_envelope(
            dataset="fuel-supplies",
            title="Cấp dầu & Đối soát nhiên liệu",
            caller=caller,
            filters={"from_date": d_from, "to_date": d_to, "month": month, "plate_number": plate_number, "status": status, "gas_station_id": gas_station_id},
            total=total,
            limit=limit,
            offset=offset,
            items=items,
            summary=summary,
        )

    def _fetch_monthly_compliance(
        cur,
        *,
        d_from: date,
        d_to: date,
        driver_id: Optional[int] = None,
    ) -> List[Dict[str, Any]]:
        ts_from = datetime(d_from.year, d_from.month, d_from.day, 0, 0, 0, tzinfo=VN_TZ)
        ts_to_excl = datetime(d_to.year, d_to.month, d_to.day, 0, 0, 0, tzinfo=VN_TZ) + timedelta(days=1)
        drv_where = "AND u.id = %s" if driver_id is not None else ""
        params: List[Any] = [ts_from, ts_to_excl, d_from, d_to, d_from, d_to, ts_from, ts_to_excl]
        if driver_id is not None:
            params.append(driver_id)

        cur.execute(
            f"""
            WITH trip_days AS (
                SELECT assigned_driver_id AS driver_id,
                       COUNT(DISTINCT (created_at AT TIME ZONE 'Asia/Ho_Chi_Minh')::date) AS run_days,
                       COUNT(*) AS trip_count
                FROM orders
                WHERE assigned_driver_id IS NOT NULL
                  AND status <> 'cancelled'
                  AND created_at >= %s AND created_at < %s
                GROUP BY assigned_driver_id
            ),
            insp_days AS (
                SELECT driver_id,
                       COUNT(DISTINCT check_date) FILTER (
                           WHERE img_front_underbody IS NOT NULL AND img_front_underbody <> ''
                             AND img_rear_underbody IS NOT NULL AND img_rear_underbody <> ''
                             AND img_left_side IS NOT NULL AND img_left_side <> ''
                             AND img_right_side IS NOT NULL AND img_right_side <> ''
                             AND img_dashboard IS NOT NULL AND img_dashboard <> ''
                             AND COALESCE(flag_status, '') <> 'rejected'
                       ) AS valid_5photo_days,
                       COUNT(DISTINCT check_date) FILTER (WHERE flag_status = 'approved') AS approved_days,
                       COUNT(DISTINCT check_date) FILTER (WHERE flag_status = 'rejected') AS rejected_days
                FROM kiem_tra_dau_ngay
                WHERE driver_id IS NOT NULL
                  AND check_date >= %s AND check_date <= %s
                GROUP BY driver_id
            ),
            insp_by_plate AS (
                SELECT v.default_driver_id AS driver_id,
                       COUNT(DISTINCT k.check_date) FILTER (
                           WHERE k.img_front_underbody IS NOT NULL AND k.img_front_underbody <> ''
                             AND k.img_rear_underbody IS NOT NULL AND k.img_rear_underbody <> ''
                             AND k.img_left_side IS NOT NULL AND k.img_left_side <> ''
                             AND k.img_right_side IS NOT NULL AND k.img_right_side <> ''
                             AND k.img_dashboard IS NOT NULL AND k.img_dashboard <> ''
                             AND COALESCE(k.flag_status, '') <> 'rejected'
                       ) AS plate_valid_days
                FROM kiem_tra_dau_ngay k
                JOIN vehicles v ON UPPER(REPLACE(REPLACE(v.plate_number,'-',''),'.','')) = UPPER(REPLACE(REPLACE(k.plate_number,'-',''),'.',''))
                WHERE v.default_driver_id IS NOT NULL
                  AND k.check_date >= %s AND k.check_date <= %s
                GROUP BY v.default_driver_id
            ),
            remind_cnt AS (
                SELECT driver_id, COUNT(*) AS reminder_count
                FROM nhac_nho
                WHERE driver_id IS NOT NULL AND sent_at >= %s AND sent_at < %s
                GROUP BY driver_id
            )
            SELECT u.id AS driver_id, u.username, u.full_name, u.phone,
                   COALESCE(u.driver_type, 'INTERNAL') AS driver_type,
                   v.plate_number AS default_vehicle_plate,
                   COALESCE(td.run_days, 0) AS run_days,
                   COALESCE(td.trip_count, 0) AS trip_count,
                   GREATEST(COALESCE(id1.valid_5photo_days, 0), COALESCE(ibp.plate_valid_days, 0)) AS full_5photo_days,
                   COALESCE(id1.approved_days, 0) AS approved_days,
                   COALESCE(id1.rejected_days, 0) AS rejected_days,
                   COALESCE(rc.reminder_count, 0) AS reminder_count
            FROM users u
            LEFT JOIN vehicles v ON v.default_driver_id = u.id
            LEFT JOIN trip_days td ON td.driver_id = u.id
            LEFT JOIN insp_days id1 ON id1.driver_id = u.id
            LEFT JOIN insp_by_plate ibp ON ibp.driver_id = u.id
            LEFT JOIN remind_cnt rc ON rc.driver_id = u.id
            WHERE u.is_active = TRUE
              AND (
                  u.driver_type IS NOT NULL
                  OR EXISTS (
                      SELECT 1 FROM user_roles ur JOIN roles r ON r.id = ur.role_id
                      WHERE ur.user_id = u.id AND r.code = 'driver'
                  )
              )
              {drv_where}
            ORDER BY u.id ASC
            """,
            tuple(params),
        )
        period_str = f"{d_from.strftime('%Y-%m')} ({d_from} -> {d_to})"
        items: List[Dict[str, Any]] = []
        for r in cur.fetchall():
            run_d = int(r["run_days"] or 0)
            ok_d = int(r["full_5photo_days"] or 0)
            denom = max(run_d, ok_d)
            missing_d = max(run_d - ok_d, 0)
            rate = round((ok_d / denom) * 100.0, 2) if denom > 0 else 0.0
            dtype = str(r["driver_type"] or "INTERNAL").upper()
            eligible = dtype == "INTERNAL"
            if not eligible:
                allowance = None
                allowance_label = "Không áp dụng"
            elif denom == 0:
                allowance = 0
                allowance_label = "0% (Chưa phát sinh ngày chạy)"
            elif rate >= 90.0:
                allowance = 100
                allowance_label = "100%"
            elif rate >= 70.0:
                allowance = 50
                allowance_label = "50%"
            else:
                allowance = 0
                allowance_label = "0%"
            items.append({
                "period": period_str,
                "driver_id": r["driver_id"],
                "username": r["username"],
                "full_name": r["full_name"],
                "phone": r["phone"],
                "driver_type": dtype,
                "default_vehicle_plate": r["default_vehicle_plate"],
                "trip_count": int(r["trip_count"] or 0),
                "run_days": run_d,
                "full_5photo_days": ok_d,
                "approved_days": int(r["approved_days"] or 0),
                "rejected_days": int(r["rejected_days"] or 0),
                "missing_photo_days": missing_d,
                "reminder_count": int(r["reminder_count"] or 0),
                "compliance_rate_pct": rate,
                "allowance_eligible": eligible,
                "allowance_pct": allowance,
                "allowance_label": allowance_label,
            })
        return items

    COMPLIANCE_EXCEL_COLS: List[Tuple[str, str]] = [
        ("__stt__", "STT"),
        ("period", "Kỳ thống kê"),
        ("username", "Mã tài xế"),
        ("full_name", "Họ và tên"),
        ("phone", "Số điện thoại"),
        ("driver_type", "Phân loại TX"),
        ("default_vehicle_plate", "Xe phụ trách"),
        ("trip_count", "Tổng số chuyến"),
        ("run_days", "Số ngày chạy"),
        ("full_5photo_days", "Số ngày đủ 5 ảnh"),
        ("approved_days", "Số ngày đã duyệt"),
        ("missing_photo_days", "Số ngày thiếu ảnh"),
        ("reminder_count", "Số lần nhắc"),
        ("compliance_rate_pct", "Tỷ lệ tuân thủ (%)"),
        ("allowance_label", "Mức phụ cấp (100/50/0%)"),
    ]

    @app.get("/api/v1/export/monthly-compliance")
    @app.get("/api/v1/export/tuan-thu-thang")
    @app.get("/api/v1/export/monthly-compliance/excel")
    def export_monthly_compliance(
        request: Request,
        month: Optional[str] = Query(default=None, description="YYYY-MM (mặc định tháng hiện tại)"),
        from_date: Optional[str] = Query(default=None),
        to_date: Optional[str] = Query(default=None),
        driver_id: Optional[int] = Query(default=None),
        format: str = Query(default="json"),
        caller: dict = Depends(require_export_auth),
    ):
        want_excel = _is_excel_fmt(format) or request.url.path.endswith("/excel")
        eff_month = month
        if not (from_date or to_date or month):
            eff_month = datetime.now(VN_TZ).strftime("%Y-%m")
        d_from, d_to, _, _ = _resolve_date_window(from_date, to_date, eff_month)
        assert d_from is not None and d_to is not None
        conn = get_db()
        cur = conn.cursor()
        try:
            items = _fetch_monthly_compliance(cur, d_from=d_from, d_to=d_to, driver_id=driver_id)
        finally:
            cur.close()
            conn.close()

        if want_excel:
            xlsx = _build_excel_bytes(
                [("Tuan_thu_thang", "BÁO CÁO TUÂN THỦ THÁNG & PHỤ CẤP TÀI XẾ (TuanThuThang)", COMPLIANCE_EXCEL_COLS, items)],
                _subtitle(caller, d_from, d_to),
            )
            return _excel_http_response(xlsx, f"tuan_thu_thang_{d_from.strftime('%Y_%m')}")
        return _json_envelope(
            dataset="monthly-compliance",
            title="Báo cáo tuân thủ tháng & Mức phụ cấp tài xế",
            caller=caller,
            filters={"month": eff_month, "from_date": d_from, "to_date": d_to, "driver_id": driver_id},
            total=len(items),
            limit=len(items) or 100,
            offset=0,
            items=items,
        )


    # ===================== 4. LỊCH SỬ ODO, NHẮC NHỞ, NHẬT KÝ THAO TÁC, CA TRỰC, BÁO NGHỈ =====================

    @app.get("/api/v1/export/odo-history")
    @app.get("/api/v1/export/odo-history/excel")
    def export_odo_history(
        request: Request,
        from_date: Optional[str] = Query(default=None),
        to_date: Optional[str] = Query(default=None),
        month: Optional[str] = Query(default=None),
        plate_number: Optional[str] = Query(default=None),
        source_type: Optional[str] = Query(default=None),
        limit: int = Query(default=500, ge=1, le=5000),
        offset: int = Query(default=0, ge=0),
        format: str = Query(default="json"),
        caller: dict = Depends(require_export_auth),
    ):
        want_excel = _is_excel_fmt(format) or request.url.path.endswith("/excel")
        d_from, d_to, ts_from, ts_to_excl = _resolve_date_window(from_date, to_date, month)
        wheres = ["1=1"]
        params: List[Any] = []
        if ts_from:
            wheres.append("recorded_at >= %s")
            params.append(ts_from)
        if ts_to_excl:
            wheres.append("recorded_at < %s")
            params.append(ts_to_excl)
        if plate_number and plate_number.strip():
            wheres.append("UPPER(REPLACE(REPLACE(plate_number,'-',''),'.','')) LIKE %s")
            params.append(f"%{re.sub(r'[^A-Z0-9]', '', plate_number.upper())}%")
        if source_type and source_type.strip():
            wheres.append("LOWER(source_type) = LOWER(%s)")
            params.append(source_type.strip())
        w_sql = " AND ".join(wheres)
        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute(f"SELECT COUNT(*) AS total FROM vehicle_odo_history WHERE {w_sql}", tuple(params))
            total = int(cur.fetchone()["total"] or 0)
            cur.execute(
                f"""SELECT id, recorded_at, plate_number, source_type, source_id, order_code,
                           odo_km, km_ocr, liters_filled, anomaly_flag, anomaly_note,
                           recorded_by, note, photo_url, extra_photo_url
                    FROM vehicle_odo_history
                    WHERE {w_sql}
                    ORDER BY recorded_at DESC, id DESC
                    LIMIT %s OFFSET %s""",
                tuple(params + [5000 if want_excel else limit, 0 if want_excel else offset]),
            )
            items = [_serialize_row(dict(r), public_host_getter()) for r in cur.fetchall()]
        finally:
            cur.close()
            conn.close()

        cols = [
            ("__stt__", "STT"),
            ("recorded_at", "Thời gian ghi nhận"),
            ("plate_number", "Biển số xe"),
            ("source_type", "Loại nghiệp vụ"),
            ("order_code", "Mã đơn hàng"),
            ("odo_km", "ODO xác nhận (km)"),
            ("km_ocr", "Km OCR (km)"),
            ("liters_filled", "Số lít dầu"),
            ("anomaly_flag", "Cờ bất thường"),
            ("anomaly_note", "Chi tiết bất thường"),
            ("recorded_by", "Người ghi nhận"),
            ("note", "Ghi chú"),
            ("photo_url", "Ảnh Taplo"),
        ]
        if want_excel:
            xlsx = _build_excel_bytes(
                [("Lich_su_ODO", "LỊCH SỬ CHỈ SỐ KM ODO PHƯƠNG TIỆN", cols, items)],
                _subtitle(caller, d_from, d_to),
            )
            return _excel_http_response(xlsx, "lich_su_odo")
        return _json_envelope(
            dataset="odo-history",
            title="Lịch sử ODO phương tiện",
            caller=caller,
            filters={"from_date": d_from, "to_date": d_to, "month": month, "plate_number": plate_number, "source_type": source_type},
            total=total,
            limit=limit,
            offset=offset,
            items=items,
        )

    @app.get("/api/v1/export/reminders")
    @app.get("/api/v1/export/nhac-nho")
    @app.get("/api/v1/export/reminders/excel")
    def export_reminders(
        request: Request,
        from_date: Optional[str] = Query(default=None),
        to_date: Optional[str] = Query(default=None),
        month: Optional[str] = Query(default=None),
        plate_number: Optional[str] = Query(default=None),
        driver_id: Optional[int] = Query(default=None),
        limit: int = Query(default=500, ge=1, le=5000),
        offset: int = Query(default=0, ge=0),
        format: str = Query(default="json"),
        caller: dict = Depends(require_export_auth),
    ):
        want_excel = _is_excel_fmt(format) or request.url.path.endswith("/excel")
        d_from, d_to, ts_from, ts_to_excl = _resolve_date_window(from_date, to_date, month)
        wheres = ["1=1"]
        params: List[Any] = []
        if ts_from:
            wheres.append("n.sent_at >= %s")
            params.append(ts_from)
        if ts_to_excl:
            wheres.append("n.sent_at < %s")
            params.append(ts_to_excl)
        if plate_number and plate_number.strip():
            wheres.append("UPPER(REPLACE(REPLACE(COALESCE(n.plate_number,''),'-',''),'.','')) LIKE %s")
            params.append(f"%{re.sub(r'[^A-Z0-9]', '', plate_number.upper())}%")
        if driver_id is not None:
            wheres.append("n.driver_id = %s")
            params.append(driver_id)
        w_sql = " AND ".join(wheres)
        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute(f"SELECT COUNT(*) AS total FROM nhac_nho n WHERE {w_sql}", tuple(params))
            total = int(cur.fetchone()["total"] or 0)
            cur.execute(
                f"""SELECT n.id, n.reminder_type, n.driver_id, u.full_name AS driver_name,
                           n.plate_number, n.reminder_count, n.sent_at, n.responded_at, n.is_incident_created
                    FROM nhac_nho n
                    LEFT JOIN users u ON u.id = n.driver_id
                    WHERE {w_sql}
                    ORDER BY n.sent_at DESC, n.id DESC
                    LIMIT %s OFFSET %s""",
                tuple(params + [5000 if want_excel else limit, 0 if want_excel else offset]),
            )
            items = [_serialize_row(dict(r), public_host_getter()) for r in cur.fetchall()]
        finally:
            cur.close()
            conn.close()

        cols = [
            ("__stt__", "STT"),
            ("sent_at", "Giờ gửi nhắc"),
            ("reminder_type", "Loại nhắc nhở"),
            ("plate_number", "Biển số xe"),
            ("driver_name", "Tài xế"),
            ("reminder_count", "Lần nhắc"),
            ("responded_at", "Giờ phản hồi"),
            ("is_incident_created", "Đã sinh sự cố"),
        ]
        if want_excel:
            xlsx = _build_excel_bytes(
                [("Nhac_nho", "LỊCH SỬ NHẮC NHỞ TỰ ĐỘNG TÀI XẾ (Nhac)", cols, items)],
                _subtitle(caller, d_from, d_to),
            )
            return _excel_http_response(xlsx, "lich_su_nhac_nho")
        return _json_envelope(
            dataset="reminders",
            title="Lịch sử nhắc nhở tài xế",
            caller=caller,
            filters={"from_date": d_from, "to_date": d_to, "month": month, "plate_number": plate_number, "driver_id": driver_id},
            total=total,
            limit=limit,
            offset=offset,
            items=items,
        )

    @app.get("/api/v1/export/activity-logs")
    @app.get("/api/v1/export/nhat-ky-thao-tac")
    @app.get("/api/v1/export/activity-logs/excel")
    def export_activity_logs(
        request: Request,
        from_date: Optional[str] = Query(default=None),
        to_date: Optional[str] = Query(default=None),
        month: Optional[str] = Query(default=None),
        plate_number: Optional[str] = Query(default=None),
        action: Optional[str] = Query(default=None),
        exclude_gps_ping: bool = Query(default=True, description="Mặc định ẩn log MAT_GPS tần suất cao"),
        limit: int = Query(default=500, ge=1, le=5000),
        offset: int = Query(default=0, ge=0),
        format: str = Query(default="json"),
        caller: dict = Depends(require_export_auth),
    ):
        want_excel = _is_excel_fmt(format) or request.url.path.endswith("/excel")
        d_from, d_to, ts_from, ts_to_excl = _resolve_date_window(from_date, to_date, month)
        wheres = ["1=1"]
        params: List[Any] = []
        if ts_from:
            wheres.append("created_at >= %s")
            params.append(ts_from)
        if ts_to_excl:
            wheres.append("created_at < %s")
            params.append(ts_to_excl)
        if plate_number and plate_number.strip():
            wheres.append("UPPER(REPLACE(REPLACE(COALESCE(plate,''),'-',''),'.','')) LIKE %s")
            params.append(f"%{re.sub(r'[^A-Z0-9]', '', plate_number.upper())}%")
        if action and action.strip():
            wheres.append("LOWER(action) = LOWER(%s)")
            params.append(action.strip())
        elif exclude_gps_ping:
            wheres.append("COALESCE(action,'') <> 'MAT_GPS'")
        w_sql = " AND ".join(wheres)
        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute(f"SELECT COUNT(*) AS total FROM driver_activity_logs WHERE {w_sql}", tuple(params))
            total = int(cur.fetchone()["total"] or 0)
            cur.execute(
                f"""SELECT id, created_at, user_id, username, full_name, role_code, action, action_detail, plate
                    FROM driver_activity_logs
                    WHERE {w_sql}
                    ORDER BY created_at DESC, id DESC
                    LIMIT %s OFFSET %s""",
                tuple(params + [5000 if want_excel else limit, 0 if want_excel else offset]),
            )
            items = [_serialize_row(dict(r), public_host_getter()) for r in cur.fetchall()]
        finally:
            cur.close()
            conn.close()

        cols = [
            ("__stt__", "STT"),
            ("created_at", "Thời gian"),
            ("username", "Tài khoản"),
            ("full_name", "Họ và tên"),
            ("role_code", "Vai trò"),
            ("action", "Mã thao tác"),
            ("plate", "Biển số xe"),
            ("action_detail", "Chi tiết thao tác"),
        ]
        if want_excel:
            xlsx = _build_excel_bytes(
                [("Nhat_ky_thao_tac", "NHẬT KÝ THAO TÁC HỆ THỐNG (NhatKyThaoTac)", cols, items)],
                _subtitle(caller, d_from, d_to),
            )
            return _excel_http_response(xlsx, "nhat_ky_thao_tac")
        return _json_envelope(
            dataset="activity-logs",
            title="Nhật ký thao tác & Hoạt động hệ thống",
            caller=caller,
            filters={"from_date": d_from, "to_date": d_to, "month": month, "plate_number": plate_number, "action": action, "exclude_gps_ping": exclude_gps_ping},
            total=total,
            limit=limit,
            offset=offset,
            items=items,
        )

    @app.get("/api/v1/export/dispatcher-shifts")
    @app.get("/api/v1/export/dispatcher-shifts/excel")
    def export_dispatcher_shifts(
        request: Request,
        from_date: Optional[str] = Query(default=None),
        to_date: Optional[str] = Query(default=None),
        month: Optional[str] = Query(default=None),
        limit: int = Query(default=500, ge=1, le=5000),
        offset: int = Query(default=0, ge=0),
        format: str = Query(default="json"),
        caller: dict = Depends(require_export_auth),
    ):
        want_excel = _is_excel_fmt(format) or request.url.path.endswith("/excel")
        d_from, d_to, ts_from, ts_to_excl = _resolve_date_window(from_date, to_date, month)
        wheres = ["1=1"]
        params: List[Any] = []
        if ts_from:
            wheres.append("ds.started_at >= %s")
            params.append(ts_from)
        if ts_to_excl:
            wheres.append("ds.started_at < %s")
            params.append(ts_to_excl)
        w_sql = " AND ".join(wheres)
        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute(f"SELECT COUNT(*) AS total FROM dispatcher_shifts ds WHERE {w_sql}", tuple(params))
            total = int(cur.fetchone()["total"] or 0)
            cur.execute(
                f"""SELECT ds.id, ds.user_id, u.username, u.full_name, ds.shift_name,
                           ds.started_at, ds.ended_at, ds.status, ds.note, ds.handover_note, ds.created_at
                    FROM dispatcher_shifts ds
                    LEFT JOIN users u ON u.id = ds.user_id
                    WHERE {w_sql}
                    ORDER BY ds.started_at DESC, ds.id DESC
                    LIMIT %s OFFSET %s""",
                tuple(params + [5000 if want_excel else limit, 0 if want_excel else offset]),
            )
            items = [_serialize_row(dict(r), public_host_getter()) for r in cur.fetchall()]
        finally:
            cur.close()
            conn.close()

        cols = [
            ("__stt__", "STT"),
            ("username", "Tài khoản ĐP"),
            ("full_name", "Điều phối viên"),
            ("shift_name", "Ca trực"),
            ("started_at", "Giờ nhận ca"),
            ("ended_at", "Giờ kết thúc ca"),
            ("status", "Trạng thái"),
            ("note", "Ghi chú nhận ca"),
            ("handover_note", "Ghi chú bàn giao ca"),
        ]
        if want_excel:
            xlsx = _build_excel_bytes(
                [("Ca_truc_dieu_phoi", "NHẬT KÝ CA TRỰC ĐIỀU PHỐI VIÊN", cols, items)],
                _subtitle(caller, d_from, d_to),
            )
            return _excel_http_response(xlsx, "nhat_ky_ca_truc_dieu_phoi")
        return _json_envelope(
            dataset="dispatcher-shifts",
            title="Nhật ký ca trực điều phối",
            caller=caller,
            filters={"from_date": d_from, "to_date": d_to, "month": month},
            total=total,
            limit=limit,
            offset=offset,
            items=items,
        )

    @app.get("/api/v1/export/rest-requests")
    @app.get("/api/v1/export/rest-requests/excel")
    def export_rest_requests(
        request: Request,
        from_date: Optional[str] = Query(default=None),
        to_date: Optional[str] = Query(default=None),
        month: Optional[str] = Query(default=None),
        plate_number: Optional[str] = Query(default=None),
        status: Optional[str] = Query(default=None),
        limit: int = Query(default=500, ge=1, le=5000),
        offset: int = Query(default=0, ge=0),
        format: str = Query(default="json"),
        caller: dict = Depends(require_export_auth),
    ):
        want_excel = _is_excel_fmt(format) or request.url.path.endswith("/excel")
        d_from, d_to, ts_from, ts_to_excl = _resolve_date_window(from_date, to_date, month)
        wheres = ["1=1"]
        params: List[Any] = []
        if ts_from:
            wheres.append("created_at >= %s")
            params.append(ts_from)
        if ts_to_excl:
            wheres.append("created_at < %s")
            params.append(ts_to_excl)
        if plate_number and plate_number.strip():
            wheres.append("UPPER(REPLACE(REPLACE(COALESCE(plate_number,''),'-',''),'.','')) LIKE %s")
            params.append(f"%{re.sub(r'[^A-Z0-9]', '', plate_number.upper())}%")
        if status and status.strip():
            wheres.append("LOWER(status) = LOWER(%s)")
            params.append(status.strip())
        w_sql = " AND ".join(wheres)
        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute(f"SELECT COUNT(*) AS total FROM rest_requests WHERE {w_sql}", tuple(params))
            total = int(cur.fetchone()["total"] or 0)
            cur.execute(
                f"""SELECT id, created_at, plate_number, driver_id, driver_username, driver_name,
                           rest_start_date, return_work_date, reason, status,
                           reviewed_by_name, review_note, reviewed_at
                    FROM rest_requests
                    WHERE {w_sql}
                    ORDER BY created_at DESC, id DESC
                    LIMIT %s OFFSET %s""",
                tuple(params + [5000 if want_excel else limit, 0 if want_excel else offset]),
            )
            items = [_serialize_row(dict(r), public_host_getter()) for r in cur.fetchall()]
        finally:
            cur.close()
            conn.close()

        cols = [
            ("__stt__", "STT"),
            ("created_at", "Thời điểm gửi"),
            ("plate_number", "Biển số xe"),
            ("driver_name", "Tài xế"),
            ("rest_start_date", "Ngày bắt đầu nghỉ"),
            ("return_work_date", "Ngày đi làm lại"),
            ("reason", "Lý do xin nghỉ"),
            ("status", "Trạng thái"),
            ("reviewed_by_name", "Người duyệt"),
            ("reviewed_at", "Giờ duyệt"),
            ("review_note", "Ghi chú duyệt"),
        ]
        if want_excel:
            xlsx = _build_excel_bytes(
                [("De_xuat_bao_nghi", "DANH SÁCH ĐỀ XUẤT BÁO NGHỈ TÀI XẾ", cols, items)],
                _subtitle(caller, d_from, d_to),
            )
            return _excel_http_response(xlsx, "de_xuat_bao_nghi")
        return _json_envelope(
            dataset="rest-requests",
            title="Đề xuất báo nghỉ tài xế",
            caller=caller,
            filters={"from_date": d_from, "to_date": d_to, "month": month, "plate_number": plate_number, "status": status},
            total=total,
            limit=limit,
            offset=offset,
            items=items,
        )

    # ===================== 5. DANH MỤC HỆ THỐNG (XE, TÀI XẾ, KHÁCH HÀNG, ĐIỂM GIAO, SẢN PHẨM, CÂY DẦU) =====================

    @app.get("/api/v1/export/vehicles")
    @app.get("/api/v1/export/vehicles/excel")
    def export_vehicles(
        request: Request,
        status: Optional[str] = Query(default=None),
        include_inactive: bool = Query(default=True),
        format: str = Query(default="json"),
        caller: dict = Depends(require_export_auth),
    ):
        want_excel = _is_excel_fmt(format) or request.url.path.endswith("/excel")
        wheres = ["1=1"]
        params: List[Any] = []
        if not include_inactive:
            wheres.append("COALESCE(v.in_fleet, TRUE) = TRUE AND COALESCE(v.status,'ready') <> 'inactive'")
        if status and status.strip():
            wheres.append("LOWER(COALESCE(v.status,'')) = LOWER(%s)")
            params.append(status.strip())
        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute(
                f"""SELECT v.plate_number, v.vehicle_type, v.ownership_type, v.owner_company,
                           v.default_driver_id, u.username AS default_driver_username,
                           u.full_name AS default_driver_name, u.phone AS default_driver_phone,
                           v.status, v.in_fleet, v.gps_provider, v.last_gps_lat, v.last_gps_lng,
                           v.last_gps_time, v.updated_at
                    FROM vehicles v
                    LEFT JOIN users u ON u.id = v.default_driver_id
                    WHERE {' AND '.join(wheres)}
                    ORDER BY v.plate_number ASC""",
                tuple(params),
            )
            items = [_serialize_row(dict(r), public_host_getter()) for r in cur.fetchall()]
        finally:
            cur.close()
            conn.close()

        cols = [
            ("__stt__", "STT"),
            ("plate_number", "Biển số xe"),
            ("vehicle_type", "Loại xe"),
            ("ownership_type", "Hình thức sở hữu"),
            ("owner_company", "Đơn vị chủ quản"),
            ("default_driver_name", "Tài xế phụ trách"),
            ("default_driver_phone", "SĐT tài xế"),
            ("status", "Trạng thái"),
            ("in_fleet", "Thuộc đội xe"),
            ("gps_provider", "Nhà cung cấp GPS"),
            ("last_gps_lat", "GPS Lat cuối"),
            ("last_gps_lng", "GPS Lng cuối"),
            ("last_gps_time", "Thời điểm GPS cuối"),
        ]
        if want_excel:
            xlsx = _build_excel_bytes([("Danh_muc_xe", "DANH MỤC PHƯƠNG TIỆN & ĐỘI XE (DS_xe)", cols, items)], _subtitle(caller, None, None))
            return _excel_http_response(xlsx, "danh_muc_phuong_tien")
        return _json_envelope(dataset="vehicles", title="Danh mục Phương tiện & Đội xe", caller=caller, filters={"status": status, "include_inactive": include_inactive}, total=len(items), limit=len(items) or 100, offset=0, items=items)

    @app.get("/api/v1/export/drivers")
    @app.get("/api/v1/export/users")
    @app.get("/api/v1/export/drivers/excel")
    def export_drivers_and_users(
        request: Request,
        role: Optional[str] = Query(default=None, description="Ví dụ: driver, dispatcher, manager, admin"),
        include_inactive: bool = Query(default=False),
        format: str = Query(default="json"),
        caller: dict = Depends(require_export_auth),
    ):
        want_excel = _is_excel_fmt(format) or request.url.path.endswith("/excel")
        wheres = ["1=1"]
        params: List[Any] = []
        if not include_inactive:
            wheres.append("u.is_active = TRUE")
        if role and role.strip():
            wheres.append(
                "EXISTS (SELECT 1 FROM user_roles ur2 JOIN roles r2 ON r2.id = ur2.role_id "
                "WHERE ur2.user_id = u.id AND LOWER(r2.code) = LOWER(%s))"
            )
            params.append(role.strip())
        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute(
                f"""SELECT u.id, u.username, u.full_name, u.phone, u.email, u.address,
                           u.driver_type, u.contractor_name, u.customer_name,
                           u.is_active, u.notes, u.created_at, u.updated_at,
                           v.plate_number AS assigned_vehicle_plate,
                           COALESCE(string_agg(DISTINCT r.code, ', ' ORDER BY r.code), '') AS roles
                    FROM users u
                    LEFT JOIN user_roles ur ON ur.user_id = u.id
                    LEFT JOIN roles r ON r.id = ur.role_id
                    LEFT JOIN vehicles v ON v.default_driver_id = u.id
                    WHERE {' AND '.join(wheres)}
                    GROUP BY u.id, v.plate_number
                    ORDER BY u.id ASC""",
                tuple(params),
            )
            items = [_serialize_row(dict(r), public_host_getter()) for r in cur.fetchall()]
        finally:
            cur.close()
            conn.close()

        cols = [
            ("__stt__", "STT"),
            ("id", "ID"),
            ("username", "Tên đăng nhập"),
            ("full_name", "Họ và tên"),
            ("phone", "Số điện thoại"),
            ("roles", "Vai trò"),
            ("driver_type", "Loại tài xế"),
            ("assigned_vehicle_plate", "Xe phụ trách"),
            ("contractor_name", "Nhà thầu / ĐV thuê"),
            ("is_active", "Đang hoạt động"),
            ("created_at", "Ngày tạo"),
        ]
        if want_excel:
            xlsx = _build_excel_bytes([("Tai_xe_nguoi_dung", "DANH MỤC TÀI XẾ & NGƯỜI DÙNG HỆ THỐNG", cols, items)], _subtitle(caller, None, None))
            return _excel_http_response(xlsx, "danh_muc_tai_xe_nguoi_dung")
        return _json_envelope(dataset="drivers", title="Danh mục Tài xế & Người dùng", caller=caller, filters={"role": role, "include_inactive": include_inactive}, total=len(items), limit=len(items) or 100, offset=0, items=items)

    @app.get("/api/v1/export/customers")
    @app.get("/api/v1/export/customers/excel")
    def export_customers(
        request: Request,
        search: Optional[str] = Query(default=None),
        include_inactive: bool = Query(default=False),
        format: str = Query(default="json"),
        caller: dict = Depends(require_export_auth),
    ):
        want_excel = _is_excel_fmt(format) or request.url.path.endswith("/excel")
        wheres = ["1=1"]
        params: List[Any] = []
        if not include_inactive:
            wheres.append("is_active = TRUE")
        if search and search.strip():
            kw = f"%{search.strip()}%"
            wheres.append("(code ILIKE %s OR name ILIKE %s OR COALESCE(zalo_group_name,'') ILIKE %s)")
            params.extend([kw, kw, kw])
        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute(
                f"""SELECT id, code, name, tax_code, contact_person, phone, email, address,
                           product_code, pickup_location_name, delivery_location_name,
                           zalo_group_id, zalo_group_name, note, is_active, created_at, updated_at
                    FROM customers
                    WHERE {' AND '.join(wheres)}
                    ORDER BY code ASC, id ASC""",
                tuple(params),
            )
            items = [_serialize_row(dict(r), public_host_getter()) for r in cur.fetchall()]
        finally:
            cur.close()
            conn.close()

        cols = [
            ("__stt__", "STT"),
            ("code", "Mã khách hàng"),
            ("name", "Tên khách hàng"),
            ("tax_code", "Mã số thuế"),
            ("contact_person", "Người liên hệ"),
            ("phone", "Số điện thoại"),
            ("address", "Địa chỉ"),
            ("product_code", "Mã sản phẩm"),
            ("pickup_location_name", "Điểm nhận mặc định"),
            ("delivery_location_name", "Điểm giao mặc định"),
            ("zalo_group_id", "Group ID Zalo OA"),
            ("zalo_group_name", "Tên nhóm Zalo OA"),
            ("is_active", "Hoạt động"),
        ]
        if want_excel:
            xlsx = _build_excel_bytes([("Khach_hang", "DANH MỤC KHÁCH HÀNG & NHÓM ZALO OA", cols, items)], _subtitle(caller, None, None))
            return _excel_http_response(xlsx, "danh_muc_khach_hang")
        return _json_envelope(dataset="customers", title="Danh mục Khách hàng", caller=caller, filters={"search": search, "include_inactive": include_inactive}, total=len(items), limit=len(items) or 100, offset=0, items=items)

    @app.get("/api/v1/export/locations")
    @app.get("/api/v1/export/locations/excel")
    def export_locations(
        request: Request,
        kind: Optional[str] = Query(default=None, description="pickup, delivery hoặc both"),
        search: Optional[str] = Query(default=None),
        include_inactive: bool = Query(default=False),
        format: str = Query(default="json"),
        caller: dict = Depends(require_export_auth),
    ):
        want_excel = _is_excel_fmt(format) or request.url.path.endswith("/excel")
        wheres = ["1=1"]
        params: List[Any] = []
        if not include_inactive:
            wheres.append("is_active = TRUE")
        if kind and kind.strip():
            wheres.append("LOWER(COALESCE(kind,'')) = LOWER(%s)")
            params.append(kind.strip())
        if search and search.strip():
            kw = f"%{search.strip()}%"
            wheres.append("(name ILIKE %s OR COALESCE(address,'') ILIKE %s)")
            params.extend([kw, kw])
        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute(
                f"""SELECT id, name, address, kind, latitude, longitude, radius_m,
                           category, contact_person, phone, vietmap_id, customer_ids,
                           note, is_active, created_at, updated_at
                    FROM locations
                    WHERE {' AND '.join(wheres)}
                    ORDER BY id ASC""",
                tuple(params),
            )
            items = [_serialize_row(dict(r), public_host_getter()) for r in cur.fetchall()]
        finally:
            cur.close()
            conn.close()

        cols = [
            ("__stt__", "STT"),
            ("id", "ID"),
            ("name", "Tên điểm"),
            ("kind", "Phân loại (Nhận/Giao)"),
            ("address", "Địa chỉ"),
            ("latitude", "Vĩ độ (Lat)"),
            ("longitude", "Kinh độ (Lng)"),
            ("radius_m", "Bán kính (m)"),
            ("category", "Danh mục"),
            ("contact_person", "Người liên hệ"),
            ("phone", "Điện thoại"),
            ("is_active", "Hoạt động"),
        ]
        if want_excel:
            xlsx = _build_excel_bytes([("Diem_nhan_giao", "DANH MỤC ĐIỂM NHẬN & ĐIỂM GIAO HÀNG", cols, items)], _subtitle(caller, None, None))
            return _excel_http_response(xlsx, "danh_muc_diem_nhan_giao")
        return _json_envelope(dataset="locations", title="Danh mục Điểm nhận & Điểm giao", caller=caller, filters={"kind": kind, "search": search, "include_inactive": include_inactive}, total=len(items), limit=len(items) or 100, offset=0, items=items)

    @app.get("/api/v1/export/products")
    @app.get("/api/v1/export/products/excel")
    def export_products(
        request: Request,
        include_inactive: bool = Query(default=False),
        format: str = Query(default="json"),
        caller: dict = Depends(require_export_auth),
    ):
        want_excel = _is_excel_fmt(format) or request.url.path.endswith("/excel")
        conn = get_db()
        cur = conn.cursor()
        try:
            w_sql = "1=1" if include_inactive else "COALESCE(is_active, TRUE) = TRUE"
            cur.execute(
                f"""SELECT id, code, name, category, unit, standard_pump_time_minutes,
                           requires_air_pump, is_active, created_at, updated_at
                    FROM products WHERE {w_sql} ORDER BY id ASC"""
            )
            items = [_serialize_row(dict(r), public_host_getter()) for r in cur.fetchall()]
        finally:
            cur.close()
            conn.close()

        cols = [
            ("__stt__", "STT"),
            ("code", "Mã sản phẩm"),
            ("name", "Tên sản phẩm"),
            ("category", "Nhóm hàng"),
            ("unit", "Đơn vị tính"),
            ("standard_pump_time_minutes", "TG bơm chuẩn (phút)"),
            ("requires_air_pump", "Dùng hơi bơm"),
            ("is_active", "Hoạt động"),
        ]
        if want_excel:
            xlsx = _build_excel_bytes([("San_pham", "DANH MỤC SẢN PHẨM VẬN CHUYỂN", cols, items)], _subtitle(caller, None, None))
            return _excel_http_response(xlsx, "danh_muc_san_pham")
        return _json_envelope(dataset="products", title="Danh mục Sản phẩm", caller=caller, filters={"include_inactive": include_inactive}, total=len(items), limit=len(items) or 100, offset=0, items=items)

    @app.get("/api/v1/export/gas-stations")
    @app.get("/api/v1/export/gas-stations/excel")
    def export_gas_stations(
        request: Request,
        format: str = Query(default="json"),
        caller: dict = Depends(require_export_auth),
    ):
        want_excel = _is_excel_fmt(format) or request.url.path.endswith("/excel")
        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute(
                """SELECT gs.id, gs.name, gs.address, gs.lat, gs.lng, gs.allowed_radius_meters,
                          gs.created_at, COUNT(qr.id) AS qr_vehicle_count
                   FROM gas_stations gs
                   LEFT JOIN gas_station_vehicle_qr_codes qr ON qr.gas_station_id = gs.id
                   GROUP BY gs.id
                   ORDER BY gs.id ASC"""
            )
            items = [_serialize_row(dict(r), public_host_getter()) for r in cur.fetchall()]
        finally:
            cur.close()
            conn.close()

        cols = [
            ("__stt__", "STT"),
            ("id", "ID"),
            ("name", "Tên cây dầu"),
            ("address", "Địa chỉ"),
            ("lat", "Vĩ độ"),
            ("lng", "Kinh độ"),
            ("allowed_radius_meters", "Bán kính cho phép (m)"),
            ("qr_vehicle_count", "Số mã QR xe đã gắn"),
        ]
        if want_excel:
            xlsx = _build_excel_bytes([("Cay_dau", "DANH MỤC CÂY DẦU ĐỐI SOÁT", cols, items)], _subtitle(caller, None, None))
            return _excel_http_response(xlsx, "danh_muc_cay_dau")
        return _json_envelope(dataset="gas-stations", title="Danh mục Cây dầu", caller=caller, filters={}, total=len(items), limit=len(items) or 100, offset=0, items=items)

    # ===================== 6. BÁO CÁO TỔNG HỢP MỤC 10 PHỤ LỤC 01 & XUẤT TRỌN GÓI ĐA SHEET =====================

    @app.get("/api/v1/export/reports/wait-time")
    def export_report_wait_time(
        from_date: Optional[str] = Query(default=None),
        to_date: Optional[str] = Query(default=None),
        month: Optional[str] = Query(default=None),
        format: str = Query(default="json"),
        caller: dict = Depends(require_export_auth),
    ):
        """Mục 10 Phụ lục 01: Thời gian tại điểm giao theo khách hàng, theo xe, theo nguyên nhân."""
        want_excel = _is_excel_fmt(format)
        d_from, d_to, ts_from, ts_to_excl = _resolve_date_window(from_date, to_date, month)
        wheres = ["o.arrival_photo_time IS NOT NULL", "o.delivery_slip_time IS NOT NULL", "o.delivery_slip_time >= o.arrival_photo_time"]
        params: List[Any] = []
        if ts_from:
            wheres.append("o.created_at >= %s")
            params.append(ts_from)
        if ts_to_excl:
            wheres.append("o.created_at < %s")
            params.append(ts_to_excl)
        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute(
                f"""SELECT COALESCE(o.customer_code, 'CHUA_GAN_KH') AS customer_code,
                           COALESCE(o.delivery_address, '') AS delivery_address,
                           COALESCE(o.assigned_vehicle_plate, 'CHUA_GAN_XE') AS plate_number,
                           COUNT(*) AS trip_count,
                           ROUND(AVG(EXTRACT(EPOCH FROM (o.delivery_slip_time - o.arrival_photo_time)) / 60.0)::numeric, 1)::float AS avg_wait_minutes,
                           ROUND(MAX(EXTRACT(EPOCH FROM (o.delivery_slip_time - o.arrival_photo_time)) / 60.0)::numeric, 1)::float AS max_wait_minutes,
                           COUNT(*) FILTER (WHERE EXTRACT(EPOCH FROM (o.delivery_slip_time - o.arrival_photo_time)) / 60.0 > 120) AS over_120m_trips
                    FROM orders o
                    WHERE {' AND '.join(wheres)}
                    GROUP BY 1, 2, 3
                    ORDER BY avg_wait_minutes DESC, trip_count DESC""",
                tuple(params),
            )
            items = [dict(r) for r in cur.fetchall()]
        finally:
            cur.close()
            conn.close()

        cols = [
            ("__stt__", "STT"),
            ("customer_code", "Mã khách hàng"),
            ("delivery_address", "Điểm giao"),
            ("plate_number", "Biển số xe"),
            ("trip_count", "Số chuyến đủ mốc"),
            ("avg_wait_minutes", "TG chờ trung bình (phút)"),
            ("max_wait_minutes", "TG chờ lớn nhất (phút)"),
            ("over_120m_trips", "Số chuyến chờ > 120 phút"),
        ]
        if want_excel:
            xlsx = _build_excel_bytes([("Bao_cao_TG_cho", "BÁO CÁO THỜI GIAN TẠI ĐIỂM GIAO (MỤC 10 PHỤ LỤC 01)", cols, items)], _subtitle(caller, d_from, d_to))
            return _excel_http_response(xlsx, "bao_cao_thoi_gian_tai_diem_giao")
        return _json_envelope(dataset="report_wait_time", title="Báo cáo thời gian tại điểm giao", caller=caller, filters={"from_date": d_from, "to_date": d_to, "month": month}, total=len(items), limit=len(items) or 100, offset=0, items=items)

    @app.get("/api/v1/export/reports/technical")
    def export_report_technical(
        from_date: Optional[str] = Query(default=None),
        to_date: Optional[str] = Query(default=None),
        month: Optional[str] = Query(default=None),
        format: str = Query(default="json"),
        caller: dict = Depends(require_export_auth),
    ):
        """Mục 10 Phụ lục 01: Số hư hỏng phát hiện trước khi chạy và số ca sửa dọc đường theo tháng, theo xe."""
        want_excel = _is_excel_fmt(format)
        d_from, d_to, ts_from, ts_to_excl = _resolve_date_window(from_date, to_date, month)
        conn = get_db()
        cur = conn.cursor()
        try:
            _, b_items = _fetch_breakdowns_dataset(cur, pub=public_host_getter(), ts_from=ts_from, ts_to_excl=ts_to_excl, limit=5000, offset=0)
        finally:
            cur.close()
            conn.close()

        grouped: Dict[Tuple[str, str], Dict[str, Any]] = {}
        for b in b_items:
            rep = str(b.get("reported_at") or "")[:7] or "N/A"
            plate = str(b.get("plate_number") or "CHUA_RO")
            key = (rep, plate)
            entry = grouped.setdefault(
                key,
                {"month": rep, "plate_number": plate, "pre_trip_breakdowns": 0, "on_trip_repairs": 0, "workshop_count": 0, "total_incidents": 0},
            )
            entry["total_incidents"] += 1
            if b.get("source") == "pre_trip":
                entry["pre_trip_breakdowns"] += 1
            else:
                entry["on_trip_repairs"] += 1
            if str(b.get("decision") or "").lower() in ("workshop", "dua_vao_xuong"):
                entry["workshop_count"] += 1

        items = sorted(grouped.values(), key=lambda x: (x["month"], x["total_incidents"]), reverse=True)
        cols = [
            ("__stt__", "STT"),
            ("month", "Tháng"),
            ("plate_number", "Biển số xe"),
            ("pre_trip_breakdowns", "Hư hỏng phát hiện đầu ngày"),
            ("on_trip_repairs", "Ca sự cố / sửa dọc đường"),
            ("workshop_count", "Số lần đưa vào xưởng"),
            ("total_incidents", "Tổng sự cố kỹ thuật"),
        ]
        if want_excel:
            xlsx = _build_excel_bytes([("Bao_cao_ky_thuat", "BÁO CÁO KỸ THUẬT & SỰ CỐ PHƯƠNG TIỆN (MỤC 10 PHỤ LỤC 01)", cols, items)], _subtitle(caller, d_from, d_to))
            return _excel_http_response(xlsx, "bao_cao_ky_thuat_phuong_tien")
        return _json_envelope(dataset="report_technical", title="Báo cáo kỹ thuật & sự cố phương tiện", caller=caller, filters={"from_date": d_from, "to_date": d_to, "month": month}, total=len(items), limit=len(items) or 100, offset=0, items=items)

    @app.get("/api/v1/export/reports/fuel-summary")
    def export_report_fuel_summary(
        from_date: Optional[str] = Query(default=None),
        to_date: Optional[str] = Query(default=None),
        month: Optional[str] = Query(default=None),
        format: str = Query(default="json"),
        caller: dict = Depends(require_export_auth),
    ):
        """Mục 10 Phụ lục 01: Báo cáo tổng hợp cấp dầu - số lít theo xe, theo cây dầu."""
        want_excel = _is_excel_fmt(format)
        d_from, d_to, ts_from, ts_to_excl = _resolve_date_window(from_date, to_date, month)
        conn = get_db()
        cur = conn.cursor()
        try:
            _, f_items, _ = _fetch_fuel_dataset(cur, pub=public_host_getter(), ts_from=ts_from, ts_to_excl=ts_to_excl, limit=5000, offset=0)
        finally:
            cur.close()
            conn.close()

        grouped: Dict[Tuple[str, str], Dict[str, Any]] = {}
        for f in f_items:
            plate = str(f.get("plate_number") or "CHUA_RO")
            station = str(f.get("gas_station_name") or "Chưa gán cây dầu")
            key = (plate, station)
            g = grouped.setdefault(
                key,
                {"plate_number": plate, "gas_station_name": station, "fill_count": 0, "completed_count": 0, "total_liters_actual": 0.0, "total_liters_ocr": 0.0},
            )
            g["fill_count"] += 1
            if str(f.get("status") or "").lower() == "completed":
                g["completed_count"] += 1
            g["total_liters_actual"] = round(g["total_liters_actual"] + float(f.get("liters_actual") or 0), 2)
            g["total_liters_ocr"] = round(g["total_liters_ocr"] + float(f.get("liters_ocr") or 0), 2)

        items = sorted(grouped.values(), key=lambda x: x["total_liters_actual"], reverse=True)
        cols = [
            ("__stt__", "STT"),
            ("plate_number", "Biển số xe"),
            ("gas_station_name", "Cây dầu"),
            ("fill_count", "Tổng lượt đề xuất"),
            ("completed_count", "Số lượt hoàn tất"),
            ("total_liters_actual", "Tổng số lít thực tế"),
            ("total_liters_ocr", "Tổng số lít OCR"),
        ]
        if want_excel:
            xlsx = _build_excel_bytes([("Tong_hop_cap_dau", "BÁO CÁO TỔNG HỢP CẤP DẦU THEO XE & CÂY DẦU (MỤC 10 PHỤ LỤC 01)", cols, items)], _subtitle(caller, d_from, d_to))
            return _excel_http_response(xlsx, "bao_cao_tong_hop_cap_dau")
        return _json_envelope(dataset="report_fuel_summary", title="Báo cáo tổng hợp cấp dầu theo xe & cây dầu", caller=caller, filters={"from_date": d_from, "to_date": d_to, "month": month}, total=len(items), limit=len(items) or 100, offset=0, items=items)

    @app.get("/api/v1/export/all/excel")
    def export_all_appendix01_workbook(
        from_date: Optional[str] = Query(default=None),
        to_date: Optional[str] = Query(default=None),
        month: Optional[str] = Query(default=None),
        caller: dict = Depends(require_export_auth),
    ):
        """Xuất trọn bộ các bảng nghiệp vụ Phụ lục 01 ra 01 file Excel (.xlsx) đa Sheet."""
        eff_month = month
        if not (from_date or to_date or month):
            eff_month = datetime.now(VN_TZ).strftime("%Y-%m")
        d_from, d_to, ts_from, ts_to_excl = _resolve_date_window(from_date, to_date, eff_month)
        assert d_from is not None and d_to is not None
        pub = public_host_getter()
        conn = get_db()
        cur = conn.cursor()
        try:
            _, orders_items, _ = _fetch_orders_dataset(cur, pub=pub, ts_from=ts_from, ts_to_excl=ts_to_excl, limit=5000, offset=0)
            _, insp_items = _fetch_daily_inspections(cur, pub=pub, d_from=d_from, d_to=d_to, limit=5000, offset=0)
            _, b_items = _fetch_breakdowns_dataset(cur, pub=pub, ts_from=ts_from, ts_to_excl=ts_to_excl, limit=5000, offset=0)
            _, fuel_items, _ = _fetch_fuel_dataset(cur, pub=pub, ts_from=ts_from, ts_to_excl=ts_to_excl, limit=5000, offset=0)
            comp_items = _fetch_monthly_compliance(cur, d_from=d_from, d_to=d_to)
        finally:
            cur.close()
            conn.close()

        sheets = [
            ("1_Don_hang_Giao_nhan", "ĐƠN HÀNG & NHẬT KÝ GIAO HÀNG", ORDERS_EXCEL_COLS, orders_items),
            ("2_Kiem_tra_5_anh", "KIỂM TRA XE 5 ẢNH ĐẦU NGÀY (KiemTraDauNgay)", INSPECTIONS_EXCEL_COLS, insp_items),
            ("3_Cap_dau", "CẤP DẦU & ĐỐI SOÁT NHIÊN LIỆU (CapDau)", FUEL_EXCEL_COLS, fuel_items),
            ("4_Bao_hong_Su_co", "BÁO HỎNG & SỰ CỐ PHƯƠNG TIỆN (BaoHong)", BREAKDOWNS_EXCEL_COLS, b_items),
            ("5_Tuan_thu_thang", "TUÂN THỦ THÁNG & PHỤ CẤP (TuanThuThang)", COMPLIANCE_EXCEL_COLS, comp_items),
        ]
        xlsx = _build_excel_bytes(sheets, _subtitle(caller, d_from, d_to))
        return _excel_http_response(xlsx, f"sao_mai_du_lieu_phu_luc_01_{d_from.strftime('%Y_%m')}")
