import base64
import os
import re
import math
import uuid
import shutil
import hashlib
import hmac
import html
import json
import asyncio
import secrets
import threading
import time
from concurrent.futures import ThreadPoolExecutor, as_completed
import unicodedata
from urllib.parse import urlencode, urlsplit
import requests
from datetime import date, datetime, timedelta, timezone
from typing import Optional, List, Any
import psycopg2
from psycopg2 import extensions as pg_extensions
from psycopg2 import pool as pg_pool
from psycopg2.extras import RealDictCursor
from fastapi import FastAPI, HTTPException, Depends, status, UploadFile, File, WebSocket, WebSocketDisconnect, Body, Query, Request
from fastapi.staticfiles import StaticFiles
from importlib import import_module
from io import BytesIO
from fastapi.responses import HTMLResponse, PlainTextResponse, Response
from fastapi.security import OAuth2PasswordBearer, OAuth2PasswordRequestForm
from pydantic import BaseModel, ConfigDict, Field, model_validator
from jose import JWTError, jwt
import bcrypt
from vehicle_ai_module import (
    ensure_vehicle_ai_tables,
    trigger_fuel_ocr_background,
    register_vehicle_ai_routes,
    resolve_or_run_verified_taplo_odo,
    run_taplo_photo_ocr,
    run_order_slip_ocr,
    format_slip_ocr_for_zalo,
    _plates_match,
    _normalize_plate,
)
from odo_history_module import (
    ensure_odo_history_tables,
    register_odo_history_routes,
)
from gas_station_qr_import_module import (
    register_gas_station_qr_import_routes,
)
from data_export_api_module import (
    ensure_data_export_tables,
    register_data_export_routes,
)
from zalo_order_requests_module import (
    attach_order_requests_to_messages,
    ensure_zalo_order_requests_tables,
    ingest_zalo_message_for_order_request,
    record_created_order_for_zalo_request,
    register_zalo_order_requests_routes,
)
from driver_photos_export_module import (
    register_driver_photos_export_routes,
)
from carriers_module import (
    ensure_carriers_tables,
    register_carriers_routes,
)
from slip_reconciliation_module import (
    apply_slip_ocr_to_order,
    extract_ocr_net_tons,
    normalize_tonnage_to_tons,
)
from slip_watermark_module import (
    resolve_delivery_slip_tonnage_tons,
    resolve_local_upload_file,
    watermark_delivery_slip_image,
)

SECRET_KEY = os.getenv("JWT_SECRET_KEY", "super-secret-taxi-logistics-key-2026")
ALGORITHM = "HS256"
ACCESS_TOKEN_EXPIRE_MINUTES = 60 * 24 * 7 # Token có thời hạn 7 ngày

oauth2_scheme = OAuth2PasswordBearer(tokenUrl="/api/v1/auth/token")

def verify_password(plain_password: str, hashed_password: str) -> bool:
    try:
        return bcrypt.checkpw(plain_password.encode('utf-8'), hashed_password.encode('utf-8'))
    except Exception:
        return False

def get_password_hash(password: str) -> str:
    salt = bcrypt.gensalt()
    return bcrypt.hashpw(password.encode('utf-8'), salt).decode('utf-8')

def create_access_token(data: dict, expires_delta: Optional[timedelta] = None):
    to_encode = data.copy()
    if expires_delta:
        expire = datetime.now(timezone.utc) + expires_delta
    else:
        expire = datetime.now(timezone.utc) + timedelta(minutes=ACCESS_TOKEN_EXPIRE_MINUTES)
    to_encode.update({"exp": expire})
    encoded_jwt = jwt.encode(to_encode, SECRET_KEY, algorithm=ALGORITHM)
    return encoded_jwt

from fastapi.middleware.cors import CORSMiddleware
from fastapi.middleware.gzip import GZipMiddleware
from microcache_module import (
    cached_json_response,
    invalidate_for_mutation_path,
    invalidate_microcache,
)

# ----------------- FASTAPI INIT -----------------
_ENABLE_API_DOCS = os.getenv("ENABLE_API_DOCS", "false").strip().lower() in ("1", "true", "yes")

app = FastAPI(
    title="Hệ thống Quản lý Vận tải & App Tài xế (Taxi Logistics API)",
    description="API nghiệp vụ: Xác thực JWT cho mọi phiên đăng nhập, Kiểm tra xe 5 ảnh, Cây dầu đối soát nhiên liệu, Mốc giờ chuyến, Sản phẩm & RBAC động",
    version="2.1.0",
    docs_url="/docs" if _ENABLE_API_DOCS else None,
    redoc_url="/redoc" if _ENABLE_API_DOCS else None,
    openapi_url="/openapi.json" if _ENABLE_API_DOCS else None,
)

app.add_middleware(GZipMiddleware, minimum_size=1000, compresslevel=5)
app.add_middleware(
    CORSMiddleware,
    allow_origins=["*"],
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

@app.middleware("http")
async def _security_headers_middleware(request: Request, call_next):
    response = await call_next(request)
    response.headers["X-Content-Type-Options"] = "nosniff"
    response.headers["X-Frame-Options"] = "DENY"
    response.headers["Referrer-Policy"] = "strict-origin-when-cross-origin"
    return response


@app.middleware("http")
async def _microcache_invalidation_middleware(request: Request, call_next):
    response = await call_next(request)
    if request.method in ("POST", "PUT", "PATCH", "DELETE") and response.status_code < 400:
        invalidate_for_mutation_path(request.url.path)
    return response

UPLOAD_DIR = os.getenv("UPLOAD_DIR", "/app/uploads")
os.makedirs(UPLOAD_DIR, exist_ok=True)
app.mount("/uploads", StaticFiles(directory=UPLOAD_DIR), name="uploads")

DB_URL = os.getenv("DATABASE_URL", "postgres://taxi_user:taxi_password_2026@postgres:5432/taxi_logistics")

_DB_POOL_MIN = max(1, int(os.getenv("DB_POOL_MIN", "2")))
_DB_POOL_MAX = max(_DB_POOL_MIN, int(os.getenv("DB_POOL_MAX", "20")))
_DB_POOL = None
_DB_POOL_LOCK = threading.Lock()


class _PooledConnection:
    """Wrapper nhẹ quanh connection từ ThreadedConnectionPool để .close() trả về pool an toàn."""

    def __init__(self, pool_obj, raw_conn):
        self._pool = pool_obj
        self._conn = raw_conn
        self._released = False

    def __getattr__(self, name):
        return getattr(self._conn, name)

    @property
    def closed(self):
        return 1 if self._released else self._conn.closed

    @property
    def autocommit(self):
        return self._conn.autocommit

    @autocommit.setter
    def autocommit(self, value):
        self._conn.autocommit = value

    def close(self):
        if self._released:
            return
        self._released = True
        conn = self._conn
        pool_obj = self._pool
        discard = bool(getattr(conn, "closed", 1))
        if not discard:
            try:
                if getattr(conn, "status", None) not in (None, pg_extensions.STATUS_READY):
                    conn.rollback()
                if getattr(conn, "autocommit", False):
                    conn.autocommit = False
            except Exception:
                discard = True
        try:
            pool_obj.putconn(conn, close=discard)
        except Exception:
            try:
                conn.close()
            except Exception:
                pass

    def __enter__(self):
        return self

    def __exit__(self, exc_type, exc_val, exc_tb):
        try:
            if exc_type is not None and not self._conn.closed:
                self._conn.rollback()
        finally:
            self.close()
        return False


def _get_db_pool():
    global _DB_POOL
    if _DB_POOL is not None:
        return _DB_POOL
    with _DB_POOL_LOCK:
        if _DB_POOL is None:
            _DB_POOL = pg_pool.ThreadedConnectionPool(
                _DB_POOL_MIN,
                _DB_POOL_MAX,
                DB_URL,
                cursor_factory=RealDictCursor,
            )
    return _DB_POOL


def get_db():
    try:
        pool_obj = _get_db_pool()
        raw_conn = pool_obj.getconn()
        if getattr(raw_conn, "closed", 1):
            try:
                pool_obj.putconn(raw_conn, close=True)
            except Exception:
                pass
            raw_conn = pool_obj.getconn()
        return _PooledConnection(pool_obj, raw_conn)
    except Exception:
        return psycopg2.connect(DB_URL, cursor_factory=RealDictCursor)

# Helper tính khoảng cách Haversine (mét) giữa 2 tọa độ
def haversine_distance(lat1, lon1, lat2, lon2):
    R = 6371000
    phi1 = math.radians(lat1)
    phi2 = math.radians(lat2)
    delta_phi = math.radians(lat2 - lat1)
    delta_lambda = math.radians(lon2 - lon1)
    a = math.sin(delta_phi / 2.0) ** 2 + math.cos(phi1) * math.cos(phi2) * math.sin(delta_lambda / 2.0) ** 2
    c = 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a))
    return R * c

# ----------------- PYDANTIC SCHEMAS -----------------
class Token(BaseModel):
    access_token: str
    token_type: str
    user_id: int
    username: str
    full_name: str
    roles: List[str]
    driver_type: Optional[str] = None

class LoginRequest(BaseModel):
    model_config = ConfigDict(extra="allow")

    username: str
    password: str
    device_token: Optional[str] = None
    platform: Optional[str] = "android"
    device_name: Optional[str] = None
    app_version: Optional[str] = None

    @model_validator(mode="before")
    @classmethod
    def extract_aliases(cls, data: Any) -> Any:
        if isinstance(data, dict):
            # Tự động nhận diện device_token từ mọi kiểu đặt tên phổ biến
            if not data.get("device_token"):
                for key in ["deviceToken", "fcm_token", "fcmToken", "push_token", "pushToken", "registration_token", "registrationToken", "token"]:
                    val = data.get(key)
                    if val and isinstance(val, str) and val.strip():
                        data["device_token"] = val.strip()
                        break
            # Tự động nhận diện platform
            if not data.get("platform"):
                for key in ["os", "os_name", "osName", "device_os"]:
                    val = data.get(key)
                    if val and isinstance(val, str) and val.strip():
                        data["platform"] = val.strip().lower()
                        break
            # Tự động nhận diện device_name
            if not data.get("device_name"):
                for key in ["deviceName", "device_model", "deviceModel", "model"]:
                    val = data.get(key)
                    if val and isinstance(val, str) and val.strip():
                        data["device_name"] = val.strip()
                        break
            # Tự động nhận diện app_version
            if not data.get("app_version"):
                for key in ["appVersion", "version", "buildNumber"]:
                    val = data.get(key)
                    if val and isinstance(val, str) and val.strip():
                        data["app_version"] = val.strip()
                        break
        return data

class UserCreate(BaseModel):
    username: str
    password: str
    full_name: str
    phone: str
    driver_type: Optional[str] = None # INTERNAL, RENTAL, CUSTOMER_SELF (Chỉ dành cho tài xế)
    contractor_name: Optional[str] = None
    customer_name: Optional[str] = None
    role_codes: Optional[List[str]] = ["driver"]
    avatar_url: Optional[str] = None
    id_card_front_url: Optional[str] = None
    id_card_back_url: Optional[str] = None
    address: Optional[str] = None
    email: Optional[str] = None
    age: Optional[int] = None
    gender: Optional[str] = None
    notes: Optional[str] = None

class RoleCreate(BaseModel):
    code: str
    name: str
    description: Optional[str] = None
    permission_codes: Optional[List[str]] = []

class RoleUpdate(BaseModel):
    name: Optional[str] = None
    description: Optional[str] = None
    permission_codes: Optional[List[str]] = None

class UserRoleAssign(BaseModel):
    user_id: int
    role_id: int

class ProductCreate(BaseModel):
    code: str
    name: str
    category: Optional[str] = "vat_lieu_xay_dung"
    unit: Optional[str] = "tan"
    standard_pump_time_minutes: Optional[int] = 90
    requires_air_pump: Optional[bool] = True

class ProductUpdate(BaseModel):
    code: Optional[str] = None
    name: Optional[str] = None
    category: Optional[str] = None
    unit: Optional[str] = None
    standard_pump_time_minutes: Optional[int] = None
    requires_air_pump: Optional[bool] = None

class CustomerCreate(BaseModel):
    code: str
    name: str
    tax_code: Optional[str] = None
    contact_person: Optional[str] = None
    phone: Optional[str] = None
    email: Optional[str] = None
    address: Optional[str] = None
    note: Optional[str] = None
    zalo_group_id: Optional[str] = None
    zalo_group_name: Optional[str] = None
    pickup_location_name: Optional[str] = None
    delivery_location_name: Optional[str] = None
    product_code: Optional[str] = None
    pickup_location_ids: Optional[List[int]] = None
    delivery_location_ids: Optional[List[int]] = None

class CustomerUpdate(BaseModel):
    code: Optional[str] = None
    name: Optional[str] = None
    tax_code: Optional[str] = None
    contact_person: Optional[str] = None
    phone: Optional[str] = None
    email: Optional[str] = None
    address: Optional[str] = None
    note: Optional[str] = None
    zalo_group_id: Optional[str] = None
    zalo_group_name: Optional[str] = None
    pickup_location_name: Optional[str] = None
    delivery_location_name: Optional[str] = None
    product_code: Optional[str] = None
    pickup_location_ids: Optional[List[int]] = None
    delivery_location_ids: Optional[List[int]] = None

CUSTOMER_FIELDS = [
    "code", "name", "tax_code", "contact_person", "phone",
    "email", "address", "note", "zalo_group_id", "zalo_group_name",
    "pickup_location_name", "delivery_location_name", "product_code",
]

class LocationCreate(BaseModel):
    stt: Optional[int] = None
    vietmap_id: Optional[str] = None
    category: Optional[str] = None
    name: str
    address: Optional[str] = None
    kind: Optional[str] = "BOTH"  # PICKUP | DELIVERY | BOTH
    latitude: Optional[float] = None
    longitude: Optional[float] = None
    phone: Optional[str] = None
    radius_m: Optional[int] = None
    contact_person: Optional[str] = None
    mobile: Optional[str] = None
    email: Optional[str] = None
    allow_stop: Optional[bool] = False
    note: Optional[str] = None
    # Danh sách khách hàng liên kết (multiselect): rỗng / bỏ trống = điểm dùng chung cho mọi khách hàng
    customer_ids: Optional[List[int]] = None

class LocationUpdate(BaseModel):
    stt: Optional[int] = None
    vietmap_id: Optional[str] = None
    category: Optional[str] = None
    name: Optional[str] = None
    address: Optional[str] = None
    kind: Optional[str] = None
    latitude: Optional[float] = None
    longitude: Optional[float] = None
    phone: Optional[str] = None
    radius_m: Optional[int] = None
    contact_person: Optional[str] = None
    mobile: Optional[str] = None
    email: Optional[str] = None
    allow_stop: Optional[bool] = None
    note: Optional[str] = None
    customer_ids: Optional[List[int]] = None

class LocationSuggestionApprove(BaseModel):
    name: Optional[str] = None
    address: Optional[str] = None
    customer_ids: Optional[List[int]] = None
    kind: Optional[str] = "BOTH"
    note: Optional[str] = None

class LocationSuggestionBulkApprove(BaseModel):
    ids: List[int]
    kind: Optional[str] = "BOTH"

class LocationScanRequest(BaseModel):
    vietmap_days: Optional[int] = 30
    binhanh_days: Optional[int] = 7
    min_stop_minutes: Optional[int] = 15
    min_visits: Optional[int] = 1  # Không còn dùng: mọi chỗ dừng đều thành gợi ý


def _clean(value) -> Optional[str]:
    """Bỏ khoảng trắng thừa; chuỗi rỗng coi như không có (None)."""
    if value is None:
        return None
    text = str(value).strip()
    return text or None

class VehicleCreate(BaseModel):
    plate_number: str
    vehicle_type: str
    ownership_type: Optional[str] = "INTERNAL"
    default_driver_id: Optional[int] = None
    owner_company: Optional[str] = "Sao Mai Logistics"
    status: Optional[str] = "ready"

class VehicleUpdate(BaseModel):
    vehicle_type: Optional[str] = None
    ownership_type: Optional[str] = None
    default_driver_id: Optional[int] = None
    owner_company: Optional[str] = None
    status: Optional[str] = None

class GasStationCreate(BaseModel):
    name: str
    address: str
    lat: float
    lng: float
    allowed_radius_meters: Optional[int] = 500
    user_id: Optional[int] = None

class GasStationUpdate(BaseModel):
    name: Optional[str] = None
    address: Optional[str] = None
    lat: Optional[float] = None
    lng: Optional[float] = None
    allowed_radius_meters: Optional[int] = None
    user_id: Optional[int] = None

class OrderCreate(BaseModel):
    order_code: str
    customer_code: Optional[str] = None
    factory_code: str
    product_id: int
    product_detail: Optional[str] = None
    transport_type: Optional[str] = "INTERNAL"
    carrier_name: Optional[str] = None
    customer_group_id: Optional[str] = None
    pickup_address: str
    pickup_lat: Optional[float] = None
    pickup_lng: Optional[float] = None
    delivery_address: str
    delivery_lat: Optional[float] = None
    delivery_lng: Optional[float] = None
    pickup_radius_m: Optional[int] = None
    delivery_radius_m: Optional[int] = None
    assigned_vehicle_plate: str
    # Không còn chọn tay: tài xế lấy theo tài xế phụ trách của xe (vehicles.default_driver_id)
    assigned_driver_id: Optional[int] = None
    cargo_weight_tons: float
    zalo_order_request_id: Optional[int] = None

class OrderUpdate(BaseModel):
    order_code: Optional[str] = None
    customer_code: Optional[str] = None
    factory_code: Optional[str] = None
    product_id: Optional[int] = None
    product_detail: Optional[str] = None
    transport_type: Optional[str] = None
    carrier_name: Optional[str] = None
    customer_group_id: Optional[str] = None
    pickup_address: Optional[str] = None
    pickup_lat: Optional[float] = None
    pickup_lng: Optional[float] = None
    delivery_address: Optional[str] = None
    delivery_lat: Optional[float] = None
    delivery_lng: Optional[float] = None
    pickup_radius_m: Optional[int] = None
    delivery_radius_m: Optional[int] = None
    assigned_vehicle_plate: Optional[str] = None
    assigned_driver_id: Optional[int] = None
    cargo_weight_tons: Optional[float] = None
    note: Optional[str] = None
    status: Optional[str] = None

class InspectionSubmit(BaseModel):
    check_date: str
    plate_number: str
    img_front_underbody: str
    img_rear_underbody: str
    img_left_side: str
    img_right_side: str
    img_dashboard: str
    gps_lat: float
    gps_lng: float
    gps_accuracy: float
    device_id: str
    km_ocr: Optional[float] = None
    km_confirmed: Optional[float] = None
    # GPS riêng của từng ảnh: [{"step": 1, "lat":..., "lng":..., "accuracy":..., "captured_at": "..."}]
    photo_gps: Optional[List[dict]] = None

class InspectionReview(BaseModel):
    flag_status: str # 'approved', 'rejected', 'monitored', 'unmonitored' (bo theo doi -> tra ve 'none')
    flag_reason: Optional[str] = None

class ShiftCheckin(BaseModel):
    shift_name: Optional[str] = "Ca ngày"
    note: Optional[str] = None

class ShiftCheckout(BaseModel):
    note: Optional[str] = None
    # Đóng ca giúp điều phối viên khác: CHỈ tài khoản Quản trị viên (admin) mới được phép dùng
    user_id: Optional[int] = None

class FuelConfirm(BaseModel):
    order_id: int
    plate_number: str
    gas_station_id: int
    fuel_type: Optional[str] = "diesel"
    liters_ocr: Optional[float] = None
    liters_actual: float
    img_meter: str
    img_receipt: Optional[str] = None
    gps_lat: float
    gps_lng: float

class MilestoneArrive(BaseModel):
    order_id: int
    plate_number: str
    arrive_lat: float
    arrive_lng: float

class MilestonePumpDone(BaseModel):
    order_id: int
    plate_number: str
    pump_done_lat: float
    pump_done_lng: float
    wait_reason_code: Optional[str] = None
    wait_reason_note: Optional[str] = None

class OrderAttachmentSubmit(BaseModel):
    # Hình chụp chứng từ / sự cố gắn vào đơn hàng (POST /api/v1/orders/{order_id}/attachment)
    # 4 bước giao hàng bắt buộc theo trình tự:
    #   B1. pump_slip_before : Vào nhà máy (chụp Đồng hồ taplo, có thể kèm odo_km)
    #   B2. weigh_slip       : Ra nhà máy (chụp Phiếu cân)
    #   B3. arrival_photo    : Đến công trình (chụp Đồng hồ taplo, có thể kèm odo_km)
    #   B4. delivery_slip    : Giao hàng xong (chụp Biên bản giao hàng)
    # Ngoài lề: breakdown (Báo hỏng), repair (Sửa chữa)
    photo_type: str
    photo_base64: str
    note: Optional[str] = None
    tonnage: Optional[float] = None
    slip_code: Optional[str] = None
    odo_km: Optional[float] = None
    location: Optional[str] = None
    repair_status: Optional[str] = None  # fixed | repairing
    # Tọa độ GPS thực tế của thiết bị lúc chụp ảnh
    gps_lat: Optional[float] = None
    gps_lng: Optional[float] = None
    gps_accuracy: Optional[float] = None
    gps_captured_at: Optional[str] = None

# ----------------- XÁC THỰC PHIÊN ĐĂNG NHẬP VỚI JWT -----------------
def get_current_user(token: str = Depends(oauth2_scheme)):
    credentials_exception = HTTPException(
        status_code=status.HTTP_401_UNAUTHORIZED,
        detail="Phiên đăng nhập không hợp lệ hoặc đã hết hạn. Vui lòng đăng nhập lại.",
        headers={"WWW-Authenticate": "Bearer"},
    )
    try:
        payload = jwt.decode(token, SECRET_KEY, algorithms=[ALGORITHM])
        username: str = payload.get("sub")
        if username is None:
            raise credentials_exception
    except JWTError:
        raise credentials_exception

    conn = get_db()
    cur = conn.cursor()
    cur.execute("SELECT * FROM users WHERE username = %s AND is_active = TRUE", (username,))
    user = cur.fetchone()
    if user is None:
        cur.close()
        conn.close()
        raise credentials_exception

    # Lấy danh sách Roles động của User
    cur.execute("""
        SELECT r.code 
        FROM roles r 
        JOIN user_roles ur ON r.id = ur.role_id 
        WHERE ur.user_id = %s
    """, (user["id"],))
    roles = [r["code"] for r in cur.fetchall()]
    user["roles"] = roles

    # Lấy danh sách Permissions động của User
    cur.execute("""
        SELECT DISTINCT p.code
        FROM permissions p
        JOIN role_permissions rp ON p.id = rp.permission_id
        JOIN user_roles ur ON rp.role_id = ur.role_id
        WHERE ur.user_id = %s
    """, (user["id"],))
    perms = [p["code"] for p in cur.fetchall()]
    user["permissions"] = perms
    cur.close()
    conn.close()
    return user

def require_admin(current_user: dict = Depends(get_current_user)):
    # Chỉ tài khoản admin tối cao mới có quyền thực hiện
    user_roles = [str(r).strip().lower() for r in current_user.get("roles", [])]
    if str(current_user.get("username") or "").strip().lower() != "admin" and "admin" not in user_roles:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Chỉ Quản trị viên (admin) tối cao mới có quyền thực hiện thao tác này"
        )
    return current_user

def require_admin_or_manager(current_user: dict = Depends(get_current_user)):
    # Chỉ tài khoản Admin và Giám đốc (manager) mới có quyền quản lý người dùng
    user_roles = [r.lower() for r in current_user.get("roles", [])]
    if current_user["username"] != "admin" and not any(r in ("admin", "manager") for r in user_roles):
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Chỉ Quản trị viên (admin) và Giám đốc (manager) mới có quyền quản lý người dùng"
        )
    return current_user

def require_dispatch_staff(current_user: dict = Depends(get_current_user)):
    # Điều phối viên (dispatcher), Quản lý / Giám đốc (manager) và Admin
    user_roles = [r.lower() for r in current_user.get("roles", [])]
    if current_user["username"] != "admin" and not any(r in ("admin", "manager", "dispatcher") for r in user_roles):
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Chỉ Điều phối viên, Quản lý và Quản trị viên mới có quyền thực hiện thao tác này"
        )
    return current_user

CUSTOMERS_DDL = """
CREATE TABLE IF NOT EXISTS customers (
    id SERIAL PRIMARY KEY,
    code VARCHAR(50) UNIQUE NOT NULL,
    name VARCHAR(255) NOT NULL,
    tax_code VARCHAR(50),
    contact_person VARCHAR(150),
    phone VARCHAR(30),
    email VARCHAR(150),
    address TEXT,
    note TEXT,
    is_active BOOLEAN DEFAULT TRUE,
    created_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
)
"""

ZALO_OA_DDL = [
    # Mỗi khách hàng đồng bộ từ Zalo OA giữ 1 ID riêng (user_id của Zalo), không trùng
    "ALTER TABLE customers ADD COLUMN IF NOT EXISTS zalo_user_id VARCHAR(64)",
    "ALTER TABLE customers ADD COLUMN IF NOT EXISTS zalo_display_name VARCHAR(255)",
    "ALTER TABLE customers ADD COLUMN IF NOT EXISTS zalo_avatar TEXT",
    "ALTER TABLE customers ADD COLUMN IF NOT EXISTS zalo_synced_at TIMESTAMP WITH TIME ZONE",
    "ALTER TABLE customers ADD COLUMN IF NOT EXISTS source VARCHAR(20) DEFAULT 'manual'",
    "ALTER TABLE customers ADD COLUMN IF NOT EXISTS zalo_group_id VARCHAR(100)",
    "ALTER TABLE customers ADD COLUMN IF NOT EXISTS zalo_group_name VARCHAR(255)",
    "ALTER TABLE customers ADD COLUMN IF NOT EXISTS pickup_location_name VARCHAR(255)",
    "ALTER TABLE customers ADD COLUMN IF NOT EXISTS delivery_location_name VARCHAR(255)",
    "ALTER TABLE customers ADD COLUMN IF NOT EXISTS product_code VARCHAR(150)",
    "CREATE UNIQUE INDEX IF NOT EXISTS ux_customers_zalo_user_id ON customers(zalo_user_id) WHERE zalo_user_id IS NOT NULL",
    """CREATE TABLE IF NOT EXISTS zalo_oa_tokens (
        id INT PRIMARY KEY DEFAULT 1,
        oa_id VARCHAR(64),
        access_token TEXT NOT NULL,
        refresh_token TEXT NOT NULL,
        access_expires_at TIMESTAMP WITH TIME ZONE NOT NULL,
        refresh_expires_at TIMESTAMP WITH TIME ZONE,
        authorized_by VARCHAR(100),
        updated_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP,
        CHECK (id = 1)
    )""",
    """CREATE TABLE IF NOT EXISTS zalo_oa_oauth_states (
        state VARCHAR(100) PRIMARY KEY,
        code_verifier VARCHAR(200) NOT NULL,
        created_by VARCHAR(100),
        created_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
    )""",
    # Cache danh sách nhóm (tag) phân loại người quan tâm của Zalo OA
    """CREATE TABLE IF NOT EXISTS zalo_oa_groups (
        id SERIAL PRIMARY KEY,
        tag_id VARCHAR(64) NOT NULL UNIQUE,
        name VARCHAR(255) NOT NULL,
        synced_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
    )""",
    # Ma trận khách hàng - nhóm Zalo OA (mỗi dòng = 1 khách thuộc 1 nhóm)
    """CREATE TABLE IF NOT EXISTS zalo_oa_user_groups (
        customer_id INT NOT NULL,
        tag_name VARCHAR(255) NOT NULL,
        PRIMARY KEY (customer_id, tag_name),
        FOREIGN KEY (customer_id) REFERENCES customers(id) ON DELETE CASCADE
    )""",
    # Nhóm chat GMF mà OA là thành viên (đồng bộ trực tiếp từ API /v3.0/oa/group/getgroupsofoa + webhook)
    """CREATE TABLE IF NOT EXISTS zalo_oa_chat_groups (
        group_id VARCHAR(64) PRIMARY KEY,
        name VARCHAR(255),
        type VARCHAR(32),
        member_count INT,
        avatar TEXT,
        group_link TEXT,
        description TEXT,
        status VARCHAR(32),
        updated_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
    )""",
    "ALTER TABLE zalo_oa_chat_groups ADD COLUMN IF NOT EXISTS avatar TEXT",
    "ALTER TABLE zalo_oa_chat_groups ADD COLUMN IF NOT EXISTS group_link TEXT",
    "ALTER TABLE zalo_oa_chat_groups ADD COLUMN IF NOT EXISTS description TEXT",
    "ALTER TABLE zalo_oa_chat_groups ADD COLUMN IF NOT EXISTS status VARCHAR(32)",
    # Thành viên của từng nhóm hội thoại (học qua webhook: sender của event nhóm)
    """CREATE TABLE IF NOT EXISTS zalo_oa_chat_group_members (
        group_id VARCHAR(64) NOT NULL,
        zalo_user_id VARCHAR(64) NOT NULL,
        display_name VARCHAR(255),
        updated_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP,
        PRIMARY KEY (group_id, zalo_user_id)
    )""",
    # Nhật ký tin nhắn trên các nhóm chat Zalo OA (thu nhận realtime qua webhook + tin OA gửi ra)
    """CREATE TABLE IF NOT EXISTS zalo_oa_group_messages (
        id SERIAL PRIMARY KEY,
        group_id VARCHAR(64) NOT NULL,
        zalo_msg_id VARCHAR(128),
        event_name VARCHAR(64) NOT NULL,
        direction VARCHAR(16) NOT NULL DEFAULT 'incoming',
        sender_id VARCHAR(64),
        sender_name VARCHAR(255),
        sender_avatar TEXT,
        msg_type VARCHAR(32) NOT NULL DEFAULT 'text',
        text_content TEXT,
        attachments JSONB DEFAULT '[]'::jsonb,
        quote_msg_id VARCHAR(128),
        sent_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP,
        received_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP,
        raw_payload JSONB
    )""",
    "CREATE INDEX IF NOT EXISTS ix_zalo_group_messages_group_time ON zalo_oa_group_messages (group_id, sent_at DESC, id DESC)",
    "CREATE UNIQUE INDEX IF NOT EXISTS ux_zalo_group_messages_group_msgid ON zalo_oa_group_messages (group_id, zalo_msg_id) WHERE zalo_msg_id IS NOT NULL AND TRIM(zalo_msg_id) <> ''",
    # Kết quả AI kiểm tra phiếu cân / phiếu giao gửi lên nhóm Zalo OA để tự động hoàn thành đơn hàng
    "ALTER TABLE zalo_oa_group_messages ADD COLUMN IF NOT EXISTS slip_check_status VARCHAR(32)",
    "ALTER TABLE zalo_oa_group_messages ADD COLUMN IF NOT EXISTS slip_check_order_id INT",
    "ALTER TABLE zalo_oa_group_messages ADD COLUMN IF NOT EXISTS slip_check_order_code VARCHAR(64)",
    "ALTER TABLE zalo_oa_group_messages ADD COLUMN IF NOT EXISTS slip_check_summary TEXT",
    "ALTER TABLE zalo_oa_group_messages ADD COLUMN IF NOT EXISTS slip_check_json JSONB",
    "ALTER TABLE zalo_oa_group_messages ADD COLUMN IF NOT EXISTS slip_checked_at TIMESTAMP WITH TIME ZONE",
    # Bảng cấu hình hệ thống (vd: bật/tắt kết nối Zalo OA)
    """CREATE TABLE IF NOT EXISTS system_settings (
        key VARCHAR(100) PRIMARY KEY,
        value TEXT NOT NULL,
        updated_by VARCHAR(150),
        updated_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
    )""",
]

# Loại ảnh gắn vào đơn hàng -> tiền tố cột trong bảng orders
# Chuẩn hóa 4 bước giao hàng bắt buộc theo đúng trình tự chuyến:
#   B1. Vào nhà máy      (pump_slip_before) -> chụp Đồng hồ taplo, so GPS với Nơi nhận hàng
#   B2. Ra nhà máy       (weigh_slip)       -> chụp Phiếu cân, so GPS với Nơi nhận / Điểm giao
#   B3. Đến công trình   (arrival_photo)    -> chụp Đồng hồ taplo, so GPS với Điểm giao hàng
#   B4. Giao hàng xong   (delivery_slip)    -> chụp Biên bản giao hàng, so GPS với Điểm giao hàng
ORDER_PHOTO_PREFIX = {
    "pump_slip_before": "pump_slip_before",  # B1. Vào nhà máy (Đồng hồ taplo)
    "weigh_slip": "weigh_slip",              # B2. Ra nhà máy (Phiếu cân)
    "arrival_photo": "arrival_photo",        # B3. Đến công trình (Đồng hồ taplo)
    "delivery_slip": "delivery_slip",        # B4. Giao hàng xong (Biên bản giao hàng)
    # Ngoài 4 bước giao hàng, vẫn giữ loại báo cáo sự cố của tài xế / kỹ thuật:
    "breakdown": "breakdown",
    "repair": "repair",
}

DELIVERY_STEP_SEQUENCE = (
    "pump_slip_before",
    "weigh_slip",
    "arrival_photo",
    "delivery_slip",
)

DELIVERY_STEP_META = {
    "pump_slip_before": {
        "step_no": 1,
        "short_label": "B1. Vào nhà máy",
        "title": "B1. Vào nhà máy",
        "doc_label": "Đồng hồ taplo",
        "photo_col": "pump_slip_before_photo_url",
        "time_col": "pump_slip_before_time",
        "odo_col": "pump_slip_before_odo_km",
        "note_col": "pump_slip_before_note",
    },
    "weigh_slip": {
        "step_no": 2,
        "short_label": "B2. Ra nhà máy",
        "title": "B2. Ra nhà máy",
        "doc_label": "Phiếu cân",
        "photo_col": "weigh_slip_photo_url",
        "time_col": "weigh_slip_time",
        "odo_col": None,
        "note_col": None,
    },
    "arrival_photo": {
        "step_no": 3,
        "short_label": "B3. Đến công trình",
        "title": "B3. Đến công trình",
        "doc_label": "Đồng hồ taplo",
        "photo_col": "arrival_photo_url",
        "time_col": "arrival_photo_time",
        "odo_col": "arrival_photo_odo_km",
        "note_col": "arrival_photo_note",
    },
    "delivery_slip": {
        "step_no": 4,
        "short_label": "B4. Giao hàng xong",
        "title": "B4. Giao hàng xong",
        "doc_label": "Biên bản giao hàng",
        "photo_col": "delivery_slip_photo_url",
        "time_col": "delivery_slip_time",
        "odo_col": None,
        "note_col": "delivery_slip_note",
    },
}

ORDER_ATTACHMENT_DDL = [
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS updated_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP",
    # Mã khách hàng (liên kết mềm với customers.code, cho phép nhập tự do ngoài danh mục), không bắt buộc
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS customer_code VARCHAR(255)",
    "ALTER TABLE orders ALTER COLUMN customer_code TYPE VARCHAR(255)",
    # Sản phẩm do điều phối nhập tay (bên cạnh Hàng hóa chọn từ danh mục products)
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS product_detail VARCHAR(255)",
    # Bán kính (mét) cho phép khi đối chiếu GPS ảnh với Nơi nhận hàng / Điểm giao hàng
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS pickup_radius_m INTEGER",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS delivery_radius_m INTEGER",
    # Đơn vị vận chuyển do điều phối nhập tay khi chọn Xe thuê ngoài (RENTAL)
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS carrier_name VARCHAR(255)",
    # Ghi chú chung cho đơn hàng (Điều phối / Quản lý nhập khi sửa đơn)
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS note TEXT",
    # B1. Vào nhà máy (Đồng hồ taplo)
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS pump_slip_before_photo_url TEXT",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS pump_slip_before_time TIMESTAMP WITH TIME ZONE",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS pump_slip_before_by VARCHAR(150)",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS pump_slip_before_note TEXT",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS pump_slip_before_odo_km DOUBLE PRECISION",
    # B2. Ra nhà máy (Phiếu cân)
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS weigh_slip_photo_url TEXT",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS weigh_slip_time TIMESTAMP WITH TIME ZONE",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS weigh_slip_tonnage DOUBLE PRECISION",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS weigh_slip_code VARCHAR(100)",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS weigh_slip_ocr_json JSONB",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS weigh_slip_ocr_summary TEXT",
    # B3. Đến công trình (Đồng hồ taplo)
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS arrival_photo_url TEXT",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS arrival_photo_time TIMESTAMP WITH TIME ZONE",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS arrival_photo_note TEXT",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS arrival_photo_odo_km DOUBLE PRECISION",
    # B4. Giao hàng xong (Biên bản giao hàng / Phiếu cân bước cuối)
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS delivery_slip_photo_url TEXT",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS delivery_slip_time TIMESTAMP WITH TIME ZONE",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS delivery_slip_note TEXT",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS delivery_slip_ocr_json JSONB",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS delivery_slip_ocr_summary TEXT",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS waiting_reason TEXT",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS waiting_recorded_at TIMESTAMP WITH TIME ZONE",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS waiting_voice_url TEXT",
    # Báo hỏng xe
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS has_breakdown BOOLEAN DEFAULT FALSE",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS breakdown_status VARCHAR(30)",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS breakdown_photo_url TEXT",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS breakdown_reason TEXT",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS breakdown_location TEXT",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS breakdown_time TIMESTAMP WITH TIME ZONE",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS breakdown_reported_by VARCHAR(150)",
    # Sửa chữa
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS repair_photo_url TEXT",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS repair_status VARCHAR(30)",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS repair_note TEXT",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS repair_time TIMESTAMP WITH TIME ZONE",
    "ALTER TABLE orders ADD COLUMN IF NOT EXISTS repair_by VARCHAR(150)",
    # Nâng cấp các cột thời gian chứng từ cũ từ TIMESTAMP WITHOUT TIME ZONE sang TIMESTAMPTZ
    # (tránh PostgreSQL trả về naive datetime theo giờ máy chủ dẫn tới lệch +7 giờ khi format GMT+7)
    """DO $$
    DECLARE
        col_name TEXT;
    BEGIN
        FOREACH col_name IN ARRAY ARRAY[
            'pump_slip_before_time',
            'weigh_slip_time',
            'arrival_photo_time',
            'delivery_slip_time',
            'breakdown_time',
            'repair_time'
        ] LOOP
            IF EXISTS (
                SELECT 1
                FROM information_schema.columns
                WHERE table_schema = 'public'
                  AND table_name = 'orders'
                  AND column_name = col_name
                  AND data_type = 'timestamp without time zone'
            ) THEN
                EXECUTE format(
                    'ALTER TABLE orders ALTER COLUMN %I TYPE TIMESTAMP WITH TIME ZONE USING %I AT TIME ZONE current_setting(''TIMEZONE'')',
                    col_name,
                    col_name
                );
            END IF;
        END LOOP;
    END $$;""",
    # Lịch sử chỉ số Km ODO theo từng sự kiện chụp Taplo của xe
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
]
# Tọa độ GPS thực tế lúc chụp cho từng loại ảnh
for _prefix in ORDER_PHOTO_PREFIX.values():
    ORDER_ATTACHMENT_DDL += [
        f"ALTER TABLE orders ADD COLUMN IF NOT EXISTS {_prefix}_gps_lat DOUBLE PRECISION",
        f"ALTER TABLE orders ADD COLUMN IF NOT EXISTS {_prefix}_gps_lng DOUBLE PRECISION",
        f"ALTER TABLE orders ADD COLUMN IF NOT EXISTS {_prefix}_gps_accuracy DOUBLE PRECISION",
        f"ALTER TABLE orders ADD COLUMN IF NOT EXISTS {_prefix}_gps_captured_at TIMESTAMP WITH TIME ZONE",
    ]
# Trạng thái tự động đẩy thông báo kèm ảnh về nhóm Zalo OA ở cả 4 bước giao hàng
for _step_prefix in DELIVERY_STEP_SEQUENCE:
    ORDER_ATTACHMENT_DDL += [
        f"ALTER TABLE orders ADD COLUMN IF NOT EXISTS {_step_prefix}_zalo_status VARCHAR(30)",
        f"ALTER TABLE orders ADD COLUMN IF NOT EXISTS {_step_prefix}_zalo_sent_at TIMESTAMP WITH TIME ZONE",
        f"ALTER TABLE orders ADD COLUMN IF NOT EXISTS {_step_prefix}_zalo_error TEXT",
    ]
# GPS riêng của từng ảnh trong 5 ảnh kiểm tra xe
ORDER_ATTACHMENT_DDL.append(
    "ALTER TABLE kiem_tra_dau_ngay ADD COLUMN IF NOT EXISTS photo_gps JSONB"
)

def ensure_order_attachment_columns():
    # Bổ sung các cột ảnh chứng từ & GPS cho DB cũ. Mỗi lệnh chạy riêng để
    # một lệnh lỗi (VD bảng chưa tồn tại) không chặn các lệnh khác.
    try:
        conn = get_db()
    except Exception as e:
        print(f"[orders] Không kết nối được DB để bổ sung cột: {e}")
        return
    cur = conn.cursor()
    for ddl in ORDER_ATTACHMENT_DDL:
        try:
            cur.execute(ddl)
            conn.commit()
        except Exception as e:
            conn.rollback()
            print(f"[orders] Lỗi bổ sung cột ({ddl}): {e}")
    cur.close()
    conn.close()

def _validate_gps(lat, lng, label: str = "Ảnh"):
    # Mọi ảnh của tài xế bắt buộc phải có tọa độ GPS thật
    if lat is None or lng is None:
        raise HTTPException(
            status_code=400,
            detail=f"{label} thiếu tọa độ GPS. Vui lòng bật định vị và chụp lại.",
        )
    if not (-90 <= lat <= 90 and -180 <= lng <= 180) or (lat == 0 and lng == 0):
        raise HTTPException(status_code=400, detail=f"{label} có tọa độ GPS không hợp lệ.")

def _parse_gps_time(value: Optional[str]):
    if not value:
        return None
    try:
        return datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None

DEFAULT_ORDER_POINT_RADIUS_M = 1500

# Loại ảnh -> nhãn hiển thị, dùng khi đối chiếu GPS ảnh với Nơi nhận / Điểm giao
ORDER_PHOTO_GEO_LABELS = {
    "pump_slip_before": "B1. Vào nhà máy (Đồng hồ taplo)",
    "weigh_slip": "B2. Ra nhà máy (Phiếu cân)",
    "arrival_photo": "B3. Đến công trình (Đồng hồ taplo)",
    "delivery_slip": "B4. Giao hàng xong (Biên bản giao hàng)",
    "breakdown": "Báo hỏng xe",
    "repair": "Sửa chữa xe",
}

def _validate_order_point(lat, lng, label: str):
    # Tọa độ điểm của đơn không bắt buộc, nhưng đã nhập thì phải nhập đủ cặp và hợp lệ
    if lat is None and lng is None:
        return
    if lat is None or lng is None:
        raise HTTPException(status_code=400, detail=f"{label}: phải nhập đủ cả Vĩ độ và Kinh độ")
    if not (-90 <= lat <= 90 and -180 <= lng <= 180) or (lat == 0 and lng == 0):
        raise HTTPException(status_code=400, detail=f"{label}: tọa độ không hợp lệ")

def _as_float(v):
    try:
        return None if v is None else float(v)
    except (TypeError, ValueError):
        return None

def _attach_photo_geo_check(order):
    """Gắn photo_geo_check vào đơn: với mỗi ảnh đã có GPS, tính khoảng cách tới
    Nơi nhận hàng và Điểm giao hàng (mét) và cho biết ảnh có nằm trong bán kính không."""
    if not order:
        return order
    o = dict(order)
    points = {}
    for key in ("pickup", "delivery"):
        lat = _as_float(o.get(f"{key}_lat"))
        lng = _as_float(o.get(f"{key}_lng"))
        if lat is None or lng is None:
            continue
        radius = o.get(f"{key}_radius_m") or DEFAULT_ORDER_POINT_RADIUS_M
        points[key] = (lat, lng, max(int(radius), 1000))

    checks = {}
    for ptype, label in ORDER_PHOTO_GEO_LABELS.items():
        plat = _as_float(o.get(f"{ptype}_gps_lat"))
        plng = _as_float(o.get(f"{ptype}_gps_lng"))
        if plat is None or plng is None:
            continue
        item = {"label": label, "gps_lat": plat, "gps_lng": plng,
                "gps_accuracy": _as_float(o.get(f"{ptype}_gps_accuracy"))}
        nearest = None

        # 1. Trước bơm -> Nơi nhận hàng
        # 2. Phiếu cân -> Nơi nhận hàng HOẶC Điểm giao hàng (phiếu cân xuất hoặc nhập)
        # 3&4. Đến điểm giao / Phiếu giao -> Điểm giao hàng
        if ptype in ("pump_slip_before",):
            target_keys = [k for k in ("pickup",) if k in points]
        elif ptype in ("weigh_slip",):
            target_keys = [k for k in ("pickup", "delivery") if k in points]
        elif ptype in ("arrival_photo", "delivery_slip"):
            target_keys = [k for k in ("delivery",) if k in points]
        else:
            target_keys = list(points.keys())

        for key in target_keys:
            lat, lng, radius = points[key]
            dist = round(haversine_distance(plat, plng, lat, lng))
            item[f"{key}_distance_m"] = dist
            item[f"{key}_radius_m"] = radius
            item[f"at_{key}"] = dist <= radius
            if dist <= radius and (nearest is None or dist < nearest[1]):
                nearest = (key, dist)

        if nearest:
            item["matched"] = nearest[0].upper()
        elif target_keys:
            item["matched"] = "NONE"
        else:
            item["matched"] = "UNKNOWN"

        checks[ptype] = item
    o["photo_geo_check"] = checks
    return o

def ensure_customers_table():
    # Tự tạo bảng customers khi server khởi động (DB cũ chưa có bảng này)
    try:
        conn = get_db()
        cur = conn.cursor()
        cur.execute(CUSTOMERS_DDL)
        cur.execute(
            """SELECT 1 FROM information_schema.columns
               WHERE table_name = 'customers' AND column_name = 'zalo_group_id'"""
        )
        first_zalo_group_col = cur.fetchone() is None
        for ddl in ZALO_OA_DDL:
            cur.execute(ddl)
        if first_zalo_group_col:
            # Gắn đúng nguồn 'excel' cho các dòng khách hàng đã được import từ Excel trước đó
            cur.execute(
                """UPDATE customers
                   SET source = 'excel'
                   WHERE COALESCE(source, 'manual') = 'manual'
                     AND zalo_user_id IS NULL
                     AND (LOWER(COALESCE(note, '')) IN ('xi măng', 'tro bay', 'xỉ tro', 'phụ gia')
                          OR code LIKE '%(%')"""
            )
            # Ẩn các bản ghi người quan tâm cá nhân từng đồng bộ từ Zalo OA trước đây
            cur.execute(
                "UPDATE customers SET is_active = FALSE WHERE source = 'zalo_oa' AND is_active = TRUE"
            )
        conn.commit()
        cur.close()
        conn.close()
    except Exception as e:
        print(f"[customers] Không tạo được bảng customers: {e}")

VEHICLE_GPS_DDL = [
    "ALTER TABLE vehicles ADD COLUMN IF NOT EXISTS gps_provider VARCHAR(30)",
    "ALTER TABLE vehicles ADD COLUMN IF NOT EXISTS gps_vehicle_id VARCHAR(50)",
    "ALTER TABLE vehicles ADD COLUMN IF NOT EXISTS gps_driver_name VARCHAR(150)",
    "ALTER TABLE vehicles ADD COLUMN IF NOT EXISTS vehicle_status_updated TIMESTAMP WITH TIME ZONE",
    # TRUE = xe đang có trên Vietmap hoặc Bình Anh; FALSE = đã ẩn (giữ lại vì có lịch sử)
    "ALTER TABLE vehicles ADD COLUMN IF NOT EXISTS in_fleet BOOLEAN DEFAULT TRUE",
    # Mỗi phương tiện đi kèm đúng 1 tài khoản Tài xế: một tài xế không được gắn với 2 xe
    "CREATE UNIQUE INDEX IF NOT EXISTS uq_vehicles_default_driver ON vehicles(default_driver_id) WHERE default_driver_id IS NOT NULL",
]

def ensure_vehicle_gps_columns():
    try:
        conn = get_db()
        cur = conn.cursor()
        for ddl in VEHICLE_GPS_DDL:
            cur.execute(ddl)
        conn.commit()
        cur.close()
        conn.close()
    except Exception as e:
        print(f"[vehicles] Không thêm được cột GPS cho bảng vehicles: {e}")

LOCATIONS_DDL = [
    """
    CREATE TABLE IF NOT EXISTS locations (
        id SERIAL PRIMARY KEY,
        name VARCHAR(255) NOT NULL,
        address TEXT,
        kind VARCHAR(20) DEFAULT 'BOTH',
        latitude DOUBLE PRECISION,
        longitude DOUBLE PRECISION,
        radius_m INTEGER DEFAULT 100,
        note TEXT,
        source VARCHAR(30) DEFAULT 'MANUAL',
        is_active BOOLEAN DEFAULT TRUE,
        created_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP,
        updated_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
    )
    """,
    """
    CREATE TABLE IF NOT EXISTS location_suggestions (
        id SERIAL PRIMARY KEY,
        providers VARCHAR(50),
        address TEXT,
        station_name VARCHAR(255),
        latitude DOUBLE PRECISION NOT NULL,
        longitude DOUBLE PRECISION NOT NULL,
        visit_count INTEGER DEFAULT 0,
        total_minutes INTEGER DEFAULT 0,
        vehicle_count INTEGER DEFAULT 0,
        vehicles TEXT,
        first_seen TIMESTAMP,
        last_seen TIMESTAMP,
        status VARCHAR(20) DEFAULT 'PENDING',
        location_id INTEGER REFERENCES locations(id) ON DELETE SET NULL,
        created_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP,
        updated_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
    )
    """,
    "CREATE INDEX IF NOT EXISTS ix_location_suggestions_status ON location_suggestions(status)",
    # Bán kính nhận diện mặc định của điểm nhận / giao: 100 m
    "ALTER TABLE locations ALTER COLUMN radius_m SET DEFAULT 100",
    # Khách hàng liên kết với điểm nhận / giao (multiselect): INT[] rỗng = dùng chung cho mọi khách hàng
    "ALTER TABLE locations ADD COLUMN IF NOT EXISTS customer_ids INTEGER[] DEFAULT '{}' NOT NULL",
    # Đầy đủ các cột theo file mẫu DS DIEM VIETMAP.xlsx:
    # #, Id, Danh Mục, Tên, Vĩ Độ, Kinh Độ, Địa Chỉ, Số ĐT, Bán Kính, Người Liên Hệ, Di Động, Email, Cho Phép Dừng Xe, Ghi Chú
    "ALTER TABLE locations ADD COLUMN IF NOT EXISTS stt INTEGER",
    "ALTER TABLE locations ADD COLUMN IF NOT EXISTS vietmap_id VARCHAR(64)",
    "ALTER TABLE locations ADD COLUMN IF NOT EXISTS category VARCHAR(150)",
    "ALTER TABLE locations ADD COLUMN IF NOT EXISTS phone VARCHAR(50)",
    "ALTER TABLE locations ADD COLUMN IF NOT EXISTS contact_person VARCHAR(150)",
    "ALTER TABLE locations ADD COLUMN IF NOT EXISTS mobile VARCHAR(50)",
    "ALTER TABLE locations ADD COLUMN IF NOT EXISTS email VARCHAR(150)",
    "ALTER TABLE locations ADD COLUMN IF NOT EXISTS allow_stop BOOLEAN DEFAULT FALSE",
]

def ensure_order_vehicle_free_text():
    """Cho phép ô 'Chọn xe vận chuyển' nhập biển số tự do: bỏ ràng buộc FK
    orders.assigned_vehicle_plate -> vehicles(plate_number) nếu đang tồn tại."""
    try:
        conn = get_db()
        cur = conn.cursor()
        cur.execute("""
            SELECT conname
            FROM pg_constraint
            WHERE conrelid = 'orders'::regclass
              AND contype = 'f'
              AND confrelid = 'vehicles'::regclass
        """)
        for row in cur.fetchall():
            try:
                cur.execute(f'ALTER TABLE orders DROP CONSTRAINT IF EXISTS "{row["conname"]}"')
            except Exception:
                pass
        conn.commit()
        cur.close()
        conn.close()
    except Exception as e:
        print(f"[orders] Không bỏ được FK assigned_vehicle_plate -> vehicles: {e}")

def ensure_locations_tables():
    try:
        conn = get_db()
        cur = conn.cursor()
        for ddl in LOCATIONS_DDL:
            cur.execute(ddl)
        conn.commit()
        cur.close()
        conn.close()
    except Exception as e:
        print(f"[locations] Không tạo được bảng locations: {e}")

GAS_STATION_QR_DDL = [
    """
    CREATE TABLE IF NOT EXISTS gas_station_vehicle_qr_codes (
        id SERIAL PRIMARY KEY,
        gas_station_id INT NOT NULL REFERENCES gas_stations(id) ON DELETE CASCADE,
        plate_number VARCHAR(50) NOT NULL,
        qr_image_url TEXT NOT NULL,
        qr_code_label VARCHAR(150),
        note TEXT,
        is_active BOOLEAN DEFAULT TRUE,
        updated_by VARCHAR(100),
        created_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP,
        updated_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP,
        UNIQUE (gas_station_id, plate_number)
    )
    """,
    "CREATE INDEX IF NOT EXISTS ix_gas_station_qr_plate ON gas_station_vehicle_qr_codes(plate_number)",
    "CREATE INDEX IF NOT EXISTS ix_gas_station_qr_station ON gas_station_vehicle_qr_codes(gas_station_id)",
    "ALTER TABLE gas_station_vehicle_qr_codes ADD COLUMN IF NOT EXISTS trailer_number VARCHAR(50)",
    "ALTER TABLE gas_station_vehicle_qr_codes ADD COLUMN IF NOT EXISTS excel_driver_name VARCHAR(150)",
    "ALTER TABLE gas_station_vehicle_qr_codes ADD COLUMN IF NOT EXISTS excel_driver_phone VARCHAR(50)",
]

def ensure_gas_station_qr_codes_table():
    try:
        conn = get_db()
        cur = conn.cursor()
        for ddl in GAS_STATION_QR_DDL:
            cur.execute(ddl)
        conn.commit()
        cur.close()
        conn.close()
    except Exception as e:
        print(f"[gas_station_qr] Không tạo được bảng gas_station_vehicle_qr_codes: {e}")

FUEL_REQUESTS_DDL = [
    """
    CREATE TABLE IF NOT EXISTS fuel_requests (
        id SERIAL PRIMARY KEY,
        plate_number VARCHAR(50) NOT NULL,
        driver_id INT REFERENCES users(id) ON DELETE SET NULL,
        driver_name VARCHAR(150),
        gas_station_id INT REFERENCES gas_stations(id) ON DELETE SET NULL,
        gas_station_name VARCHAR(150),
        order_id INT REFERENCES orders(id) ON DELETE SET NULL,
        order_code VARCHAR(80),
        before_taplo_photo_url TEXT NOT NULL,
        before_odo_km DOUBLE PRECISION,
        request_note TEXT,
        request_gps_lat DOUBLE PRECISION,
        request_gps_lng DOUBLE PRECISION,
        status VARCHAR(30) DEFAULT 'pending',
        qr_code_id INT REFERENCES gas_station_vehicle_qr_codes(id) ON DELETE SET NULL,
        qr_image_url TEXT,
        qr_code_label VARCHAR(150),
        approved_by_id INT REFERENCES users(id) ON DELETE SET NULL,
        approved_by_name VARCHAR(150),
        approved_note TEXT,
        approved_at TIMESTAMP WITH TIME ZONE,
        after_taplo_photo_url TEXT,
        after_odo_km DOUBLE PRECISION,
        fuel_tank_photo_url TEXT,
        fuel_receipt_photo_url TEXT,
        liters_filled DOUBLE PRECISION,
        completion_note TEXT,
        completion_gps_lat DOUBLE PRECISION,
        completion_gps_lng DOUBLE PRECISION,
        requested_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP,
        completed_at TIMESTAMP WITH TIME ZONE,
        updated_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
    )
    """,
    "ALTER TABLE fuel_requests ADD COLUMN IF NOT EXISTS fuel_tank_photo_url TEXT",
    "ALTER TABLE fuel_requests ADD COLUMN IF NOT EXISTS cancel_reason TEXT",
    "ALTER TABLE fuel_requests ADD COLUMN IF NOT EXISTS cancelled_at TIMESTAMP WITH TIME ZONE",
    "ALTER TABLE fuel_requests ADD COLUMN IF NOT EXISTS cancelled_by_name VARCHAR(150)",
    "CREATE INDEX IF NOT EXISTS ix_fuel_requests_plate ON fuel_requests(plate_number)",
    "CREATE INDEX IF NOT EXISTS ix_fuel_requests_status ON fuel_requests(status)",
    "CREATE INDEX IF NOT EXISTS ix_fuel_requests_requested_at ON fuel_requests(requested_at DESC)",
]

def ensure_fuel_requests_table():
    try:
        conn = get_db()
        cur = conn.cursor()
        for ddl in FUEL_REQUESTS_DDL:
            cur.execute(ddl)
        conn.commit()
        cur.close()
        conn.close()
    except Exception as e:
        print(f"[fuel_requests] Không tạo được bảng fuel_requests: {e}")


REST_REQUESTS_DDL = [
    """
    CREATE TABLE IF NOT EXISTS rest_requests (
        id SERIAL PRIMARY KEY,
        plate_number VARCHAR(20) NOT NULL,
        driver_id INT REFERENCES users(id) ON DELETE SET NULL,
        driver_name VARCHAR(150),
        driver_username VARCHAR(100),
        rest_start_date DATE NOT NULL,
        return_work_date DATE NOT NULL,
        reason TEXT,
        status VARCHAR(30) NOT NULL DEFAULT 'pending',
        reviewed_by_id INT REFERENCES users(id) ON DELETE SET NULL,
        reviewed_by_name VARCHAR(150),
        review_note TEXT,
        reviewed_at TIMESTAMP WITH TIME ZONE,
        created_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP,
        updated_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
    )
    """,
    "CREATE INDEX IF NOT EXISTS ix_rest_requests_plate ON rest_requests(plate_number)",
    "CREATE INDEX IF NOT EXISTS ix_rest_requests_status ON rest_requests(status)",
    "CREATE INDEX IF NOT EXISTS ix_rest_requests_created_at ON rest_requests(created_at DESC)",
]


def ensure_rest_requests_table():
    try:
        conn = get_db()
        cur = conn.cursor()
        for ddl in REST_REQUESTS_DDL:
            cur.execute(ddl)
        conn.commit()
        cur.close()
        conn.close()
    except Exception as e:
        print(f"[rest_requests] Không tạo được bảng rest_requests: {e}")


@app.on_event("startup")
def _startup_ensure_customers():
    ensure_customers_table()
    ensure_order_attachment_columns()
    ensure_vehicle_gps_columns()
    ensure_locations_tables()
    ensure_driver_activity_logs_table()
    ensure_order_vehicle_free_text()
    ensure_gas_station_qr_codes_table()
    ensure_fuel_requests_table()
    ensure_rest_requests_table()
    ensure_vehicle_ai_tables(get_db)
    ensure_odo_history_tables(get_db)
    ensure_data_export_tables(get_db)
    ensure_zalo_order_requests_tables(get_db)
    ensure_carriers_tables(get_db)

# ----------------- REALTIME WEBSOCKET & DEVICE TOKEN (PUSH NOTIFICATION) -----------------

class ConnectionManager:
    # Quan ly ket noi WebSocket theo user_id de day su kien realtime
    def __init__(self):
        self.active = {}

    async def connect(self, user_id, ws):
        global main_loop
        if main_loop is None or not main_loop.is_running():
            try:
                main_loop = asyncio.get_running_loop()
            except RuntimeError:
                pass
        await ws.accept()
        self.active.setdefault(user_id, set()).add(ws)

    def disconnect(self, user_id, ws):
        try:
            self.active.get(user_id, set()).discard(ws)
            if user_id in self.active and not self.active[user_id]:
                self.active.pop(user_id, None)
        except Exception:
            pass

    async def send_to_user(self, user_id, payload):
        for ws in list(self.active.get(user_id, set())):
            try:
                await ws.send_text(json.dumps(payload, ensure_ascii=False, default=str))
            except Exception:
                self.disconnect(user_id, ws)

    async def broadcast(self, payload):
        for uid in list(self.active.keys()):
            await self.send_to_user(uid, payload)

manager = ConnectionManager()

main_loop = None

REST_SCHEDULER_INTERVAL_SECONDS = 300
_rest_scheduler_thread_started = False



WAITING_ORDERS_CHECK_INTERVAL_SECONDS = 120
_waiting_orders_scheduler_thread_started = False
_notified_waiting_orders = {}  # order_id: last_alert_tier (1: 60m, 2: 120m)


def _ensure_waiting_orders_scheduler_started():
    global _waiting_orders_scheduler_thread_started
    if _waiting_orders_scheduler_thread_started:
        return
    _waiting_orders_scheduler_thread_started = True
    threading.Thread(
        target=_waiting_orders_scheduler_loop,
        name="waiting-orders-scheduler",
        daemon=True,
    ).start()


def _waiting_orders_scheduler_loop():
    while True:
        try:
            _check_overdue_waiting_orders_tick()
        except Exception:
            pass
        time.sleep(WAITING_ORDERS_CHECK_INTERVAL_SECONDS)


def _check_overdue_waiting_orders_tick():
    global _notified_waiting_orders
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("""
            SELECT o.id, o.order_code, o.assigned_vehicle_plate, o.driver_name,
                   o.delivery_address, o.arrival_photo_time, o.waiting_reason,
                   o.waiting_recorded_at, u.phone AS driver_phone,
                   COALESCE(NULLIF(o.receiver_phone, ''), NULLIF(l.phone, ''), NULLIF(l.mobile, '')) AS receiver_phone,
                   COALESCE(NULLIF(o.receiver_name, ''), NULLIF(l.contact_person, '')) AS receiver_name,
                   ROUND(EXTRACT(EPOCH FROM (CURRENT_TIMESTAMP - o.arrival_photo_time)) / 60) AS waiting_minutes
            FROM orders o
            LEFT JOIN users u ON o.assigned_driver_id = u.id
            LEFT JOIN locations l ON (o.delivery_address = l.name OR o.delivery_address = l.address)
            WHERE o.arrival_photo_time IS NOT NULL
              AND o.delivery_slip_time IS NULL
              AND o.status NOT IN ('completed', 'delivered', 'cancelled')
              AND EXTRACT(EPOCH FROM (CURRENT_TIMESTAMP - o.arrival_photo_time)) >= 3600
        """)
        rows = cur.fetchall()
        for r in rows:
            order_id = r.get("id")
            minutes = int(r.get("waiting_minutes") or 0)
            reason = (r.get("waiting_reason") or "").strip()
            tier = 2 if minutes >= 120 else 1

            if _notified_waiting_orders.get(order_id) != tier:
                _notified_waiting_orders[order_id] = tier
                alert_payload = {
                    "order_id": order_id,
                    "order_code": r.get("order_code"),
                    "plate": r.get("assigned_vehicle_plate"),
                    "driver_name": r.get("driver_name"),
                    "driver_phone": r.get("driver_phone"),
                    "delivery_address": r.get("delivery_address"),
                    "receiver_name": r.get("receiver_name"),
                    "receiver_phone": r.get("receiver_phone"),
                    "waiting_minutes": minutes,
                    "waiting_reason": reason if reason else "Tài xế chưa báo lý do",
                    "tier": tier,
                    "title": f"Cảnh báo xe chờ quá {2 if tier == 2 else 1} giờ" if tier == 2 else "Xe chờ lâu tại điểm giao (> 1 giờ)",
                }
                _emit_event("order_waiting_alert", alert_payload)
    finally:
        cur.close()
        conn.close()

def _ensure_rest_scheduler_started():
    """Khởi động (một lần duy nhất) luồng nền tự bật/tắt Báo nghỉ theo ngày hiệu lực."""
    global _rest_scheduler_thread_started
    if _rest_scheduler_thread_started:
        return
    _rest_scheduler_thread_started = True
    threading.Thread(
        target=_rest_request_scheduler_loop,
        name="rest-request-scheduler",
        daemon=True,
    ).start()


def _rest_request_scheduler_tick(conn=None) -> dict:
    """Chạy 1 nhịp dọn dẹp yêu cầu Báo nghỉ theo ngày (giờ Việt Nam):
    - KHÔNG tự động đổi trạng thái xe (Admin/Quản lý tự chọn trạng thái xe thủ công).
    - Yêu cầu đã duyệt mà HẾT nghỉ (return_work_date <= hôm nay) -> đóng yêu cầu thành
      'completed' để không còn treo ở trạng thái đã duyệt, giữ nguyên trạng thái xe hiện tại.
    """
    own_conn = conn is None
    if own_conn:
        conn = get_db()
    cur = conn.cursor()
    today = datetime.now(timezone(timedelta(hours=7))).date()
    activated: list = []
    completed: list = []
    try:
        cur.execute(
            """SELECT DISTINCT ON (r.plate_number)
                       r.plate_number, r.return_work_date, r.driver_id
                FROM rest_requests r
                WHERE r.status = 'approved'
                  AND r.return_work_date <= %s
                ORDER BY r.plate_number,
                         COALESCE(r.reviewed_at, r.updated_at, r.created_at) DESC NULLS LAST,
                         r.id DESC""",
            (today,),
        )
        for row in cur.fetchall() or []:
            plate = (row.get("plate_number") or "").strip()
            if not plate:
                continue
            return_d = row.get("return_work_date")
            return_vn = (
                return_d.strftime("%d/%m/%Y")
                if isinstance(return_d, date)
                else str(return_d or "")
            )
            # Đóng mọi yêu cầu approved đã hết hạn nghỉ của xe, KHÔNG đổi trạng thái xe
            cur.execute(
                """UPDATE rest_requests
                   SET status = 'completed', updated_at = CURRENT_TIMESTAMP
                   WHERE plate_number = %s AND status = 'approved'""",
                (plate,),
            )
            completed.append(plate)
            log_driver_activity(
                cur,
                user_id=row.get("driver_id"),
                username=None,
                full_name=None,
                role_code="driver",
                action="KET_THUC_BAO_NGHI",
                action_detail=(
                    f"Hệ thống tự động đóng yêu cầu Báo nghỉ đã hết hạn của xe {plate} "
                    f"(ngày làm việc lại {return_vn}; giữ nguyên trạng thái xe để Admin/Quản lý tự chọn)"
                ),
                plate=plate,
            )
        conn.commit()
        if activated or completed:
            invalidate_microcache("rest_requests", "orders", "inspections", "reports_summary")
    except Exception:
        try:
            conn.rollback()
        except Exception:
            pass
        raise
    finally:
        try:
            cur.close()
        except Exception:
            pass
        if own_conn:
            conn.close()
    return {"activated": activated, "completed": completed}


def _rest_request_scheduler_loop():
    while True:
        try:
            _rest_request_scheduler_tick()
        except Exception:
            pass
        time.sleep(REST_SCHEDULER_INTERVAL_SECONDS)

@app.on_event("startup")
async def startup_event():
    global main_loop
    main_loop = asyncio.get_running_loop()
    _ensure_rest_scheduler_started()
    _ensure_waiting_orders_scheduler_started()

def _emit_event(event, data, target_user_id=None):
    payload = {"event": event, "data": data, "sent_at": datetime.now(timezone.utc).isoformat()}
    global main_loop
    coro = manager.broadcast(payload) if target_user_id is None else manager.send_to_user(target_user_id, payload)
    try:
        loop = asyncio.get_running_loop()
        loop.create_task(coro)
    except RuntimeError:
        if main_loop and main_loop.is_running():
            asyncio.run_coroutine_threadsafe(coro, main_loop)

class DeviceRegister(BaseModel):
    model_config = ConfigDict(extra="allow")

    device_token: str
    platform: Optional[str] = "android"
    device_name: Optional[str] = None
    app_version: Optional[str] = None

    @model_validator(mode="before")
    @classmethod
    def extract_aliases(cls, data: Any) -> Any:
        if isinstance(data, dict):
            if not data.get("device_token"):
                for key in ["deviceToken", "fcm_token", "fcmToken", "push_token", "pushToken", "registration_token", "registrationToken", "token"]:
                    val = data.get(key)
                    if val and isinstance(val, str) and val.strip():
                        data["device_token"] = val.strip()
                        break
            if not data.get("platform"):
                for key in ["os", "os_name", "osName", "device_os"]:
                    val = data.get(key)
                    if val and isinstance(val, str) and val.strip():
                        data["platform"] = val.strip().lower()
                        break
            if not data.get("device_name"):
                for key in ["deviceName", "device_model", "deviceModel", "model"]:
                    val = data.get(key)
                    if val and isinstance(val, str) and val.strip():
                        data["device_name"] = val.strip()
                        break
            if not data.get("app_version"):
                for key in ["appVersion", "version", "buildNumber"]:
                    val = data.get(key)
                    if val and isinstance(val, str) and val.strip():
                        data["app_version"] = val.strip()
                        break
        return data

_DEVICE_UPSERT_SQL = (
    "INSERT INTO device_tokens (user_id, device_token, platform, device_name, app_version, last_seen_at, is_active) "
    "VALUES (%s, %s, %s, %s, %s, CURRENT_TIMESTAMP, TRUE) "
    "ON CONFLICT (device_token) DO UPDATE "
    "SET user_id = EXCLUDED.user_id, platform = EXCLUDED.platform, device_name = EXCLUDED.device_name, "
    "app_version = EXCLUDED.app_version, last_seen_at = CURRENT_TIMESTAMP, is_active = TRUE "
    "RETURNING id, user_id, device_token, platform, last_seen_at"
)

@app.post("/api/v1/devices/register")
def register_device(dev: DeviceRegister, current_user: dict = Depends(get_current_user)):
    # Dang ky device token cua thiet bi de push notification (goi khi mo app)
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute(_DEVICE_UPSERT_SQL, (current_user["id"], dev.device_token, dev.platform, dev.device_name, dev.app_version))
        conn.commit()
        row = cur.fetchone()
        cur.close()
        conn.close()
        print(f"[DEVICE_REGISTER] User {current_user['id']} ('{current_user.get('username')}') successfully registered device_token='{dev.device_token[:15]}...', platform='{dev.platform}', device_name='{dev.device_name}'", flush=True)
        return {"status": "success", "device": row}
    except Exception as e:
        conn.rollback()
        cur.close()
        conn.close()
        print(f"[DEVICE_REGISTER] Error registering device for user {current_user['id']}: {e}", flush=True)
        raise HTTPException(status_code=400, detail=str(e))

@app.websocket("/api/v1/ws/{user_id}")
async def ws_endpoint(ws: WebSocket, user_id: int, token: Optional[str] = None):
    # Xac thuc JWT va doi chieu chu so huu user_id truoc khi chap nhan ket noi
    try:
        if not token:
            raise JWTError()
        payload_jwt = jwt.decode(token, SECRET_KEY, algorithms=[ALGORITHM])
        if payload_jwt.get("sub") is None:
            raise JWTError()
        token_uid = payload_jwt.get("user_id")
        token_roles = [str(r).lower() for r in (payload_jwt.get("roles") or [])]
        is_privileged = payload_jwt.get("sub") == "admin" or any(
            r in ("admin", "manager", "dispatcher") for r in token_roles
        )
        if token_uid is not None and int(token_uid) != int(user_id) and not is_privileged:
            await ws.close(code=4403)
            return
    except JWTError:
        await ws.close(code=4401)
        return
    bound_uid = int(token_uid) if token_uid is not None else int(user_id)
    await manager.connect(user_id, ws)
    try:
        while True:
            raw = await ws.receive_text()
            try:
                msg = json.loads(raw)
            except Exception:
                continue
            if msg.get("type") == "register_device":
                try:
                    conn = get_db()
                    cur = conn.cursor()
                    cur.execute(_DEVICE_UPSERT_SQL, (bound_uid, msg.get("device_token"), msg.get("platform"), msg.get("device_name"), msg.get("app_version")))
                    conn.commit()
                    cur.close()
                    conn.close()
                    await ws.send_text(json.dumps({"event": "register_device_ok", "data": {"device_token": msg.get("device_token")}}, ensure_ascii=False))
                except Exception as e:
                    try:
                        await ws.send_text(json.dumps({"event": "register_device_error", "data": {"detail": str(e)}}, ensure_ascii=False))
                    except Exception:
                        pass
            elif msg.get("type") == "ping":
                await ws.send_text(json.dumps({"event": "pong"}))
    except WebSocketDisconnect:
        manager.disconnect(user_id, ws)
    except Exception:
        manager.disconnect(user_id, ws)

# ----------------- API ENDPOINTS -----------------

MAX_UPLOAD_IMAGE_BYTES = 10 * 1024 * 1024  # Giới hạn tối đa 10MB mỗi ảnh
_UPLOAD_RATE_LOCK = threading.Lock()
_UPLOAD_RATE_BUCKETS: dict[str, list[float]] = {}
_LOGIN_FAIL_LOCK = threading.Lock()
_LOGIN_FAIL_BUCKETS: dict[str, list[float]] = {}
_LOGIN_MAX_ATTEMPTS = 8
_LOGIN_WINDOW_SECONDS = 300


def _get_client_ip(request: Optional[Request]) -> str:
    if request is None:
        return "unknown"
    cf_ip = request.headers.get("cf-connecting-ip")
    if cf_ip:
        return cf_ip.strip()
    xff = request.headers.get("x-forwarded-for")
    if xff:
        return xff.split(",")[0].strip()
    return request.client.host if request.client else "unknown"


def _detect_image_extension(header_bytes: bytes) -> Optional[str]:
    if len(header_bytes) < 12:
        return None
    if header_bytes.startswith(b"\xff\xd8\xff"):
        return ".jpg"
    if header_bytes.startswith(b"\x89PNG\r\n\x1a\n"):
        return ".png"
    if header_bytes[:4] == b"RIFF" and header_bytes[8:12] == b"WEBP":
        return ".webp"
    if header_bytes[:6] in (b"GIF87a", b"GIF89a"):
        return ".gif"
    if header_bytes[4:8] == b"ftyp" and header_bytes[8:12] in (
        b"heic", b"heix", b"hevc", b"hevx", b"mif1", b"msf1"
    ):
        return ".heic"
    return None


@app.get("/")
def health_check():
    return {
        "status": "online",
        "service": "Taxi Logistics Backend API",
        "auth": "JWT Bearer Token Enabled",
        "database": "PostgreSQL with PostGIS",
        "message": "Hệ thống sẵn sàng phục vụ các vai trò với phiên đăng nhập an toàn"
    }

# Endpoint Upload hình ảnh lưu trữ trên server
@app.get("/health")
def health_check():
    return {
        "status": "online",
        "service": "Taxi Logistics Backend API",
        "auth": "JWT Bearer Token Enabled",
        "database": "PostgreSQL with PostGIS",
        "message": "Hệ thống sẵn sàng phục vụ các vai trò với phiên đăng nhập an toàn"
    }

@app.post("/api/v1/upload/image")
async def upload_image(request: Request, file: UploadFile = File(...)):
    client_ip = _get_client_ip(request)
    now_ts = time.time()
    with _UPLOAD_RATE_LOCK:
        bucket = [t for t in _UPLOAD_RATE_BUCKETS.get(client_ip, []) if now_ts - t < 60.0]
        if len(bucket) >= 40:
            raise HTTPException(
                status_code=429,
                detail="Bạn đang tải ảnh lên quá nhanh. Vui lòng thử lại sau ít giây.",
            )
        bucket.append(now_ts)
        _UPLOAD_RATE_BUCKETS[client_ip] = bucket

    auth_header = (request.headers.get("Authorization") or "").strip()
    require_upload_auth = os.getenv("REQUIRE_UPLOAD_AUTH", "false").strip().lower() in ("1", "true", "yes")
    if auth_header.lower().startswith("bearer "):
        raw_tok = auth_header[7:].strip()
        try:
            jwt.decode(raw_tok, SECRET_KEY, algorithms=[ALGORITHM])
        except JWTError:
            raise HTTPException(status_code=401, detail="Token tải ảnh không hợp lệ hoặc đã hết hạn")
    elif require_upload_auth:
        raise HTTPException(status_code=401, detail="Yêu cầu đăng nhập để tải ảnh lên hệ thống")

    try:
        first_chunk = await file.read(65536)
        if not first_chunk:
            raise HTTPException(status_code=400, detail="Tệp ảnh trống hoặc không hợp lệ")

        detected_ext = _detect_image_extension(first_chunk[:16])
        if not detected_ext:
            raise HTTPException(
                status_code=400,
                detail="Định dạng tệp không hợp lệ. Hệ thống chỉ chấp nhận tệp hình ảnh (JPG, PNG, WEBP, HEIC).",
            )

        unique_name = f"{uuid.uuid4().hex}{detected_ext}"
        target_path = os.path.join(UPLOAD_DIR, unique_name)
        total_bytes = len(first_chunk)
        if total_bytes > MAX_UPLOAD_IMAGE_BYTES:
            raise HTTPException(status_code=413, detail="Kích thước ảnh vượt quá giới hạn 10MB")

        with open(target_path, "wb") as buffer:
            buffer.write(first_chunk)
            while True:
                chunk = await file.read(65536)
                if not chunk:
                    break
                total_bytes += len(chunk)
                if total_bytes > MAX_UPLOAD_IMAGE_BYTES:
                    buffer.close()
                    try:
                        os.remove(target_path)
                    except OSError:
                        pass
                    raise HTTPException(status_code=413, detail="Kích thước ảnh vượt quá giới hạn 10MB")
                buffer.write(chunk)

        # Trả về đường dẫn truy cập ảnh qua static files
        url = f"/uploads/{unique_name}"
        return {
            "status": "success",
            "filename": unique_name,
            "url": url,
            "message": "Tải ảnh lên máy chủ thành công"
        }
    except HTTPException:
        raise
    except Exception as e:
        raise HTTPException(status_code=400, detail=f"Lỗi tải ảnh: {str(e)}")

# 1. API Đăng nhập cấp Token cho mỗi phiên
@app.post("/api/v1/auth/login", response_model=Token)
def login(creds: LoginRequest, request: Request = None):
    client_ip = _get_client_ip(request)
    rate_key = f"{client_ip}:{(creds.username or '').strip().lower()}"
    now_ts = time.time()
    with _LOGIN_FAIL_LOCK:
        attempts = [t for t in _LOGIN_FAIL_BUCKETS.get(rate_key, []) if now_ts - t < _LOGIN_WINDOW_SECONDS]
        _LOGIN_FAIL_BUCKETS[rate_key] = attempts
        if len(attempts) >= _LOGIN_MAX_ATTEMPTS:
            raise HTTPException(
                status_code=429,
                detail="Tài khoản tạm thời bị khóa đăng nhập 5 phút do nhập sai mật khẩu quá nhiều lần.",
            )

    extra_info = creds.__pydantic_extra__ if creds.__pydantic_extra__ else {}
    print(
        f"[AUTH_LOGIN] Attempt login for username='{creds.username}' | ip='{client_ip}' | "
        f"device_token={'YES (' + creds.device_token[:15] + '...)' if creds.device_token else 'NONE'} | "
        f"platform='{creds.platform}' | device_name='{creds.device_name}' | app_version='{creds.app_version}' | "
        f"extra_keys={list(extra_info.keys())}",
        flush=True
    )

    conn = get_db()
    cur = conn.cursor()
    cur.execute("SELECT * FROM users WHERE username = %s AND is_active = TRUE", (creds.username,))
    user = cur.fetchone()
    if not user or not verify_password(creds.password, user["password_hash"]):
        cur.close()
        conn.close()
        with _LOGIN_FAIL_LOCK:
            attempts = [t for t in _LOGIN_FAIL_BUCKETS.get(rate_key, []) if now_ts - t < _LOGIN_WINDOW_SECONDS]
            attempts.append(now_ts)
            _LOGIN_FAIL_BUCKETS[rate_key] = attempts
        print(f"[AUTH_LOGIN] FAILED login for username='{creds.username}' ip='{client_ip}' (invalid credentials)", flush=True)
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Tên đăng nhập hoặc mật khẩu không chính xác"
        )

    with _LOGIN_FAIL_LOCK:
        _LOGIN_FAIL_BUCKETS.pop(rate_key, None)

    # Lấy danh sách roles
    cur.execute("""
        SELECT r.code 
        FROM roles r 
        JOIN user_roles ur ON r.id = ur.role_id 
        WHERE ur.user_id = %s
    """, (user["id"],))
    roles = [r["code"] for r in cur.fetchall()]

    # Tự động lưu / cập nhật device token nếu client gửi kèm khi đăng nhập
    if creds.device_token:
        try:
            cur.execute(
                _DEVICE_UPSERT_SQL,
                (user["id"], creds.device_token, creds.platform or "android", creds.device_name, creds.app_version)
            )
            conn.commit()
            print(f"[AUTH_LOGIN] SUCCESS: Upserted device token for user_id={user['id']} ('{user['username']}').", flush=True)
        except Exception as e:
            conn.rollback()
            print(f"[AUTH_LOGIN] ERROR: Failed to upsert device token for user_id={user['id']}: {e}", flush=True)
    else:
        print(f"[AUTH_LOGIN] NOTICE: No device token provided for user_id={user['id']} ('{user['username']}').", flush=True)

    cur.close()
    conn.close()

    access_token = create_access_token(data={
        "sub": user["username"],
        "user_id": user["id"],
        "roles": roles,
        "driver_type": user["driver_type"]
    })

    return {
        "access_token": access_token,
        "token_type": "bearer",
        "user_id": user["id"],
        "username": user["username"],
        "full_name": user["full_name"],
        "roles": roles,
        "driver_type": user["driver_type"]
    }

# Endpoint tương thích với Swagger UI OAuth2
@app.post("/api/v1/auth/token", response_model=Token)
def login_for_access_token(form_data: OAuth2PasswordRequestForm = Depends()):
    return login(LoginRequest(username=form_data.username, password=form_data.password))

@app.get("/api/v1/auth/me")
def get_my_profile(current_user: dict = Depends(get_current_user)):
    return {
        "id": current_user["id"],
        "username": current_user["username"],
        "full_name": current_user["full_name"],
        "phone": current_user["phone"],
        "driver_type": current_user["driver_type"],
        "contractor_name": current_user["contractor_name"],
        "customer_name": current_user["customer_name"],
        "email": current_user.get("email"),
        "address": current_user.get("address"),
        "avatar_url": current_user.get("avatar_url"),
        "roles": current_user["roles"]
    }

# ===== HỒ SƠ CÁ NHÂN (SELF-SERVICE) =====
# Mọi tài khoản đang đăng nhập được tự xem/sửa hồ sơ CỦA CHÍNH MÌNH.
# Không tái dùng /users/{id} vì endpoint đó yêu cầu quyền admin/manager
# và cho phép đổi cả roles (bảo mật: người dùng thường không được tự gán quyền).

class SelfProfileUpdate(BaseModel):
    full_name: Optional[str] = Field(default=None, max_length=100)
    phone: Optional[str] = Field(default=None, max_length=20)
    email: Optional[str] = Field(default=None, max_length=150)
    address: Optional[str] = Field(default=None, max_length=500)
    avatar_url: Optional[str] = Field(default=None, max_length=500)

class SelfPasswordChange(BaseModel):
    current_password: str
    new_password: str

@app.put("/api/v1/me/profile")
def update_my_profile(req: SelfProfileUpdate, current_user: dict = Depends(get_current_user)):
    fields = req.model_dump(exclude_unset=True)

    if "full_name" in fields and (not fields["full_name"] or not str(fields["full_name"]).strip()):
        raise HTTPException(status_code=400, detail="Họ và tên không được để trống")
    if "phone" in fields and (not fields["phone"] or not str(fields["phone"]).strip()):
        raise HTTPException(status_code=400, detail="Số điện thoại không được để trống")
    if "email" in fields and str(fields["email"]).strip():
        email_val = str(fields["email"]).strip()
        if "@" not in email_val or "." not in email_val.split("@")[-1]:
            raise HTTPException(status_code=400, detail="Địa chỉ email không hợp lệ")
        fields["email"] = email_val

    if not fields:
        return {
            "status": "success",
            "message": "Không có trường nào thay đổi",
            "profile": {
                "id": current_user["id"],
                "username": current_user["username"],
                "full_name": current_user["full_name"],
                "phone": current_user["phone"],
                "email": current_user.get("email"),
                "address": current_user.get("address"),
                "avatar_url": current_user.get("avatar_url"),
            },
        }

    conn = get_db()
    cur = conn.cursor()
    try:
        # Tên cột đến từ whitelist Pydantic model (an toàn SQL injection),
        # chỉ ghép phần SET cho các trường thực sự được gửi lên.
        set_parts = [f"{k} = %s" for k in fields.keys()]
        values = list(fields.values()) + [current_user["id"]]
        cur.execute(
            f"UPDATE users SET {', '.join(set_parts)}, updated_at = CURRENT_TIMESTAMP WHERE id = %s "
            "RETURNING id, username, full_name, phone, email, address, avatar_url",
            tuple(values),
        )
        updated = cur.fetchone()
        conn.commit()
        cur.close()
        conn.close()
        return {
            "status": "success",
            "message": "Cập nhật hồ sơ cá nhân thành công",
            "profile": updated,
        }
    except Exception as e:
        conn.rollback()
        cur.close()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))

@app.put("/api/v1/me/password")
def change_my_password(req: SelfPasswordChange, current_user: dict = Depends(get_current_user)):
    # Người dùng phải xác minh đúng mật khẩu hiện tại trước khi được đổi
    new_password = (req.new_password or "").strip()
    if len(new_password) < 6:
        raise HTTPException(status_code=400, detail="Mật khẩu mới phải có ít nhất 6 ký tự")

    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT password_hash FROM users WHERE id = %s", (current_user["id"],))
        user = cur.fetchone()
        if not user or not verify_password(req.current_password or "", user["password_hash"]):
            raise HTTPException(status_code=400, detail="Mật khẩu hiện tại không chính xác")

        hashed_pwd = get_password_hash(new_password)
        cur.execute(
            "UPDATE users SET password_hash = %s, updated_at = CURRENT_TIMESTAMP WHERE id = %s",
            (hashed_pwd, current_user["id"]),
        )
        conn.commit()
        cur.close()
        conn.close()
        return {"status": "success", "message": "Đổi mật khẩu thành công"}
    except HTTPException:
        conn.rollback()
        cur.close()
        conn.close()
        raise
    except Exception as e:
        conn.rollback()
        cur.close()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))

# 2. Quản lý Người dùng & Tạo tài khoản mới (Chỉ admin tối cao mới có quyền Quản lý Tài khoản & Phân quyền)
@app.post("/api/v1/users", status_code=status.HTTP_201_CREATED)
def create_user(user: UserCreate, current_user: dict = Depends(require_admin_or_manager)):
    conn = get_db()
    cur = conn.cursor()
    hashed_pwd = get_password_hash(user.password)
    try:
        cur.execute(
            """INSERT INTO users (username, password_hash, full_name, phone, driver_type, contractor_name, customer_name,
                                  avatar_url, id_card_front_url, id_card_back_url, address, email, age, gender, notes)
               VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
               RETURNING id, username, full_name, phone, driver_type""",
            (user.username, hashed_pwd, user.full_name, user.phone, user.driver_type, user.contractor_name, user.customer_name,
             user.avatar_url, user.id_card_front_url, user.id_card_back_url, user.address, user.email, user.age, user.gender, user.notes)
        )
        created_user = cur.fetchone()

        # Gán roles mặc định
        if user.role_codes:
            for r_code in user.role_codes:
                cur.execute("SELECT id FROM roles WHERE code = %s", (r_code,))
                r_row = cur.fetchone()
                if r_row:
                    cur.execute(
                        "INSERT INTO user_roles (user_id, role_id) VALUES (%s, %s) ON CONFLICT DO NOTHING",
                        (created_user["id"], r_row["id"])
                    )

        conn.commit()
        cur.close()
        conn.close()
        return created_user
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))

class UserUpdate(BaseModel):
    full_name: Optional[str] = None
    phone: Optional[str] = None
    driver_type: Optional[str] = None
    contractor_name: Optional[str] = None
    customer_name: Optional[str] = None
    role_codes: Optional[List[str]] = None
    is_active: Optional[bool] = None
    avatar_url: Optional[str] = None
    id_card_front_url: Optional[str] = None
    id_card_back_url: Optional[str] = None
    address: Optional[str] = None
    email: Optional[str] = None
    age: Optional[int] = None
    gender: Optional[str] = None
    notes: Optional[str] = None

class PasswordChangeRequest(BaseModel):
    new_password: str

@app.put("/api/v1/users/{user_id}")
def update_user(user_id: int, req: UserUpdate, current_user: dict = Depends(require_admin_or_manager)):
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT id FROM users WHERE id = %s", (user_id,))
        if not cur.fetchone():
            raise HTTPException(status_code=404, detail="Không tìm thấy người dùng")

        fields = []
        values = []
        if req.full_name is not None:
            fields.append("full_name = %s")
            values.append(req.full_name)
        if req.phone is not None:
            fields.append("phone = %s")
            values.append(req.phone)
        if req.driver_type is not None:
            fields.append("driver_type = %s")
            values.append(req.driver_type)
        if req.contractor_name is not None:
            fields.append("contractor_name = %s")
            values.append(req.contractor_name)
        if req.customer_name is not None:
            fields.append("customer_name = %s")
            values.append(req.customer_name)
        if req.is_active is not None:
            fields.append("is_active = %s")
            values.append(req.is_active)
        if req.avatar_url is not None:
            fields.append("avatar_url = %s")
            values.append(req.avatar_url)
        if req.id_card_front_url is not None:
            fields.append("id_card_front_url = %s")
            values.append(req.id_card_front_url)
        if req.id_card_back_url is not None:
            fields.append("id_card_back_url = %s")
            values.append(req.id_card_back_url)
        if req.address is not None:
            fields.append("address = %s")
            values.append(req.address)
        if req.email is not None:
            fields.append("email = %s")
            values.append(req.email)
        if req.age is not None:
            fields.append("age = %s")
            values.append(req.age)
        if req.gender is not None:
            fields.append("gender = %s")
            values.append(req.gender)
        if req.notes is not None:
            fields.append("notes = %s")
            values.append(req.notes)

        if fields:
            values.append(user_id)
            query = f"UPDATE users SET {', '.join(fields)} WHERE id = %s"
            cur.execute(query, tuple(values))

        if req.role_codes is not None:
            cur.execute("DELETE FROM user_roles WHERE user_id = %s", (user_id,))
            for r_code in req.role_codes:
                cur.execute("SELECT id FROM roles WHERE code = %s", (r_code,))
                r_row = cur.fetchone()
                if r_row:
                    cur.execute(
                        "INSERT INTO user_roles (user_id, role_id) VALUES (%s, %s) ON CONFLICT DO NOTHING",
                        (user_id, r_row["id"])
                    )

        conn.commit()
        cur.close()
        conn.close()
        return {"status": "success", "message": "Cập nhật tài khoản thành công"}
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))

@app.put("/api/v1/users/{user_id}/password")
def change_user_password(user_id: int, req: PasswordChangeRequest, current_user: dict = Depends(require_admin_or_manager)):
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT id FROM users WHERE id = %s", (user_id,))
        if not cur.fetchone():
            raise HTTPException(status_code=404, detail="Không tìm thấy người dùng")

        hashed_pwd = get_password_hash(req.new_password)
        cur.execute("UPDATE users SET password_hash = %s WHERE id = %s", (hashed_pwd, user_id))
        conn.commit()
        cur.close()
        conn.close()
        return {"status": "success", "message": "Đổi mật khẩu thành công"}
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))

@app.delete("/api/v1/users/{user_id}")
def delete_user(user_id: int, current_user: dict = Depends(require_admin_or_manager)):
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT id, username FROM users WHERE id = %s", (user_id,))
        target_user = cur.fetchone()
        if not target_user:
            raise HTTPException(status_code=404, detail="Không tìm thấy người dùng")
        if target_user["username"] == "admin":
            raise HTTPException(status_code=400, detail="Không thể xóa tài khoản Quản Trị Viên hệ thống")

        cur.execute("DELETE FROM user_roles WHERE user_id = %s", (user_id,))
        cur.execute("DELETE FROM users WHERE id = %s", (user_id,))
        conn.commit()
        cur.close()
        conn.close()
        return {"status": "success", "message": "Đã xóa tài khoản thành công"}
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))

@app.get("/api/v1/users")
def get_all_users(current_user: dict = Depends(require_admin_or_manager)):
    conn = get_db()
    cur = conn.cursor()
    cur.execute("""
        SELECT u.id, u.username, u.full_name, u.phone, u.driver_type, u.contractor_name, u.customer_name, u.is_active,
               u.avatar_url, u.id_card_front_url, u.id_card_back_url, u.address, u.email, u.age, u.gender, u.notes,
               COALESCE(ARRAY_AGG(r.name) FILTER (WHERE r.name IS NOT NULL), '{}') as role_names,
               COALESCE(ARRAY_AGG(r.code) FILTER (WHERE r.code IS NOT NULL), '{}') as role_codes
        FROM users u
        LEFT JOIN user_roles ur ON u.id = ur.user_id
        LEFT JOIN roles r ON ur.role_id = r.id
        GROUP BY u.id
        ORDER BY u.id ASC
    """)
    users = cur.fetchall()
    cur.close()
    conn.close()
    return users

@app.get("/api/v1/drivers")
def get_drivers(driver_type: Optional[str] = None, current_user: dict = Depends(get_current_user)):
    conn = get_db()
    cur = conn.cursor()
    if driver_type:
        cur.execute("SELECT id, username, full_name, phone, driver_type, contractor_name, customer_name FROM users WHERE driver_type = %s", (driver_type,))
    else:
        cur.execute("SELECT id, username, full_name, phone, driver_type, contractor_name, customer_name FROM users")
    drivers = cur.fetchall()
    cur.close()
    conn.close()
    return drivers

# 3. Quản lý Sản phẩm (Tro bay, Xi măng rời...)
@app.get("/api/v1/products")
def get_products(current_user: dict = Depends(get_current_user)):
    conn = get_db()
    cur = conn.cursor()
    cur.execute("SELECT * FROM products WHERE is_active = TRUE ORDER BY id ASC")
    products = cur.fetchall()
    cur.close()
    conn.close()
    return products

@app.post("/api/v1/products", status_code=status.HTTP_201_CREATED)
def create_product(product: ProductCreate, current_user: dict = Depends(get_current_user)):
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute(
            """INSERT INTO products (code, name, category, unit, standard_pump_time_minutes, requires_air_pump)
               VALUES (%s, %s, %s, %s, %s, %s) RETURNING *""",
            (product.code, product.name, product.category, product.unit, product.standard_pump_time_minutes, product.requires_air_pump)
        )
        conn.commit()
        created = cur.fetchone()
        cur.close()
        conn.close()
        return created
    except HTTPException:
        conn.rollback()
        conn.close()
        raise
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))

@app.put("/api/v1/products/{product_id}")
def update_product(product_id: int, product: ProductUpdate, current_user: dict = Depends(get_current_user)):
    roles = current_user.get("roles", [])
    username = current_user.get("username", "")
    allowed = (username == "admin" or any(r in ["admin", "manager", "dispatcher"] for r in roles))
    if not allowed:
        raise HTTPException(status_code=403, detail="Chi Quan ly va Dieu phoi vi moi co quyen cap nhat san pham")

    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT * FROM products WHERE id = %s", (product_id,))
        existing = cur.fetchone()
        if not existing:
            raise HTTPException(status_code=404, detail="Khong tim thay san pham")

        fields = []
        values = []
        if product.code is not None:
            fields.append("code = %s"); values.append(product.code.strip())
        if product.name is not None:
            fields.append("name = %s"); values.append(product.name.strip())
        if product.category is not None:
            fields.append("category = %s"); values.append(product.category)
        if product.unit is not None:
            fields.append("unit = %s"); values.append(product.unit)
        if product.standard_pump_time_minutes is not None:
            fields.append("standard_pump_time_minutes = %s"); values.append(product.standard_pump_time_minutes)
        if product.requires_air_pump is not None:
            fields.append("requires_air_pump = %s"); values.append(product.requires_air_pump)

        if not fields:
            raise HTTPException(status_code=400, detail="Khong co du lieu cap nhat")
        fields.append("updated_at = NOW()")
        values.append(product_id)

        cur.execute(f"UPDATE products SET {', '.join(fields)} WHERE id = %s RETURNING *", values)
        conn.commit()
        updated = cur.fetchone()
        cur.close()
        conn.close()
        return updated
    except HTTPException:
        conn.rollback(); conn.close(); raise
    except Exception as e:
        conn.rollback(); conn.close()
        raise HTTPException(status_code=400, detail=str(e))

@app.delete("/api/v1/products/{product_id}")
def delete_product(product_id: int, current_user: dict = Depends(get_current_user)):
    roles = current_user.get("roles", [])
    username = current_user.get("username", "")
    allowed = (username == "admin" or any(r in ["admin", "manager", "dispatcher"] for r in roles))
    if not allowed:
        raise HTTPException(status_code=403, detail="Chi Quan ly va Dieu phoi vi moi co quyen xoa san pham")

    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT COUNT(*) AS cnt FROM orders WHERE product_id = %s", (product_id,))
        order_count = cur.fetchone()["cnt"]
        if order_count > 0:
            raise HTTPException(status_code=400, detail=f"Khong the xoa: san pham dang co {order_count} don hang lien quan. Hay su dung trang thai 'Ngung hoat dong' thay vi xoa.")

        cur.execute("SELECT name FROM products WHERE id = %s", (product_id,))
        existing = cur.fetchone()
        if not existing:
            raise HTTPException(status_code=404, detail="Khong tim thay san pham")

        cur.execute("DELETE FROM products WHERE id = %s", (product_id,))
        conn.commit()
        cur.close()
        conn.close()
        return {"success": True, "message": f"Da xoa san pham '{existing['name']}'", "deleted_id": product_id}
    except HTTPException:
        conn.rollback(); conn.close(); raise
    except Exception as e:
        conn.rollback(); conn.close()
        raise HTTPException(status_code=400, detail=str(e))


# ==================== IMPORT KHÁCH HÀNG TỪ EXCEL ====================
# File mẫu: "cấu trúc khách hàng.xlsx" (8 cột):
#   A MÃ KH CHI TIẾT | B Mảng | C Tên KH | D Điểm giao | E Điểm đi
#   F Sản phẩm | G Group ID | H Tên nhóm Zalo thực tế
# Quy tắc dữ liệu: tìm tiêu đề "MÃ KH CHI TIẾT" động (bỏ qua các dòng ghi chú đầu file)
IMPORT_EXCEL_HEADERS = ["MÃ KH CHI TIẾT", "Mảng", "Tên KH", "Điểm giao", "Điểm đi", "Sản phẩm", "Group ID", "Tên nhóm Zalo thực tế"]


def _import_excel_normalize_header(value) -> str:
    """Chuẩn hóa tiêu đề cột: bỏ dấu (kể cả đ/Đ), bỏ khoảng trắng thừa để đối chiếu linh hoạt."""
    if value is None:
        return ""
    text = unicodedata.normalize("NFD", str(value).replace("đ", "d").replace("Đ", "D"))
    text = "".join(c for c in text if unicodedata.category(c) != "Mn")
    return " ".join(text.lower().split())


# Tên cột (đã bỏ dấu, chữ thường) -> khóa dữ liệu. Thứ tự trong file mẫu: A..H
IMPORT_EXCEL_COLUMN_ALIASES = {
    "code": ("ma kh chi tiet", "ma kh", "ma khach hang"),
    "mang": ("mang",),
    "ten_kh": ("ten kh", "ten khach hang"),
    "diem_giao": ("diem giao",),
    "diem_di": ("diem di", "diem nhan"),
    "san_pham": ("san pham",),
    "group_id": ("group id", "groupid", "id nhom", "id nhom zalo", "ma nhom zalo"),
    "group_name": ("ten nhom zalo thuc te", "ten nhom zalo", "ten nhom"),
}
IMPORT_EXCEL_KEYS = ["code", "mang", "ten_kh", "diem_giao", "diem_di", "san_pham", "group_id", "group_name"]
IMPORT_EXCEL_MAX_COL = 30


def _import_excel_header_key(text: str) -> Optional[str]:
    if not text:
        return None
    for key, aliases in IMPORT_EXCEL_COLUMN_ALIASES.items():
        for a in aliases:
            # "ma kh chi tiet" có thể kèm hậu tố (vd. "MÃ KH CHI TIẾT — BỘ MÃ CHỐT ...") ở dòng ghi chú,
            # nên dòng tiêu đề thật phải khớp chính xác tên cột
            if text == a:
                return key
    return None


def _import_excel_find_header_row(ws):
    """Tìm dòng tiêu đề trong 15 dòng đầu (file mẫu ghi chú quy tắc ở dòng 1-4, tiêu đề ở dòng 6).

    Trả về (số dòng tiêu đề, {khóa dữ liệu: chỉ số cột 0-based}) hoặc (None, None).
    Cột được nhận theo TÊN tiêu đề, nên file có chèn thêm / đổi thứ tự cột vẫn đọc đúng
    Group ID và Tên nhóm Zalo thực tế.
    """
    for i, row in enumerate(ws.iter_rows(min_row=1, max_row=15, max_col=IMPORT_EXCEL_MAX_COL, values_only=True), 1):
        if not row:
            continue
        mapping = {}
        for idx, cell in enumerate(row):
            key = _import_excel_header_key(_import_excel_normalize_header(cell))
            if key and key not in mapping:
                mapping[key] = idx
        if "code" in mapping and "ten_kh" in mapping:
            return i, mapping
    return None, None


def _import_excel_parse_date(value):
    """Excel ghi ngày dạng dd/mm/yyyy (tách từ chuỗi mã, ví dụ BỘ MÃ CHỐT 12/09/2026)."""
    if value is None:
        return None
    return str(value).strip()


def _import_excel_upsert_customer(cur, code, name, extra):
    """Upsert khách hàng theo mã từ file Excel (gắn source = 'excel'). Trả về ('inserted'|'updated')."""
    cur.execute("SELECT id, is_active, name FROM customers WHERE LOWER(code) = LOWER(%s)", (code,))
    dup = cur.fetchone()
    values = [code, name] + [extra.get(f) for f in CUSTOMER_FIELDS[2:]]
    if dup and dup["is_active"]:
        # Đã tồn tại: cập nhật source = 'excel' và các trường có dữ liệu mới trong file Excel
        sets = ["source = 'excel'"]
        params = []
        for f in CUSTOMER_FIELDS[1:]:
            v = extra.get(f) if f != "name" else name
            if v:
                sets.append(f"{f} = %s")
                params.append(v)
        cur.execute(
            f"UPDATE customers SET {', '.join(sets)}, updated_at = CURRENT_TIMESTAMP WHERE id = %s",
            params + [dup["id"]],
        )
        return "updated"
    if dup:
        cur.execute(
            f"""UPDATE customers SET {', '.join(f + ' = %s' for f in CUSTOMER_FIELDS)},
                source = 'excel', is_active = TRUE, updated_at = CURRENT_TIMESTAMP WHERE id = %s""",
            values + [dup["id"]],
        )
        return "updated"
    cur.execute(
        f"""INSERT INTO customers ({', '.join(CUSTOMER_FIELDS)}, source)
            VALUES ({', '.join(['%s'] * len(CUSTOMER_FIELDS))}, 'excel')""",
        values,
    )
    return "inserted"


def _import_excel_cell_text(value) -> Optional[str]:
    """Đọc ô Excel thành chuỗi: số nguyên lưu dạng số (12345.0) đổi về '12345', tránh mất Group ID."""
    if value is None:
        return None
    if isinstance(value, bool):
        return _clean(str(value))
    if isinstance(value, float) and value.is_integer():
        return str(int(value))
    if isinstance(value, int):
        return str(value)
    return _clean(value)


def _import_excel_resolve_and_learn_group(cur, group_id, group_name):
    """Chuẩn hóa cột G (Group ID) và cột H (Tên nhóm Zalo thực tế) của file Excel.

    - Luôn giữ nguyên giá trị người dùng ghi trong file để lưu vào khách hàng
      (customers.zalo_group_id / customers.zalo_group_name).
    - Chỉ có Tên nhóm (thiếu Group ID): tra Group ID theo tên trong danh sách nhóm Zalo OA.
    - Chỉ có Group ID (thiếu tên): lấy tên nhóm đã có trong danh sách nhóm Zalo OA.
    - Group ID chưa có trong danh sách nhóm: thêm vào danh sách (type = 'import') để
      hiển thị và đối chiếu khi bấm "Nhóm Zalo OA".
    Trả về (group_id, group_name, learned).
    """
    gid = _clean(group_id)
    gname = _clean(group_name)
    learned = False
    if gid:
        gid = gid[:64]  # khớp độ dài cột zalo_oa_chat_groups.group_id
    if gname:
        gname = gname[:255]

    if not gid and gname:
        cur.execute(
            "SELECT group_id, name FROM zalo_oa_chat_groups WHERE LOWER(TRIM(name)) = LOWER(TRIM(%s)) LIMIT 1",
            (gname,),
        )
        matched = cur.fetchone()
        if matched:
            gid = matched["group_id"]

    if gid:
        cur.execute("SELECT name FROM zalo_oa_chat_groups WHERE group_id = %s", (gid,))
        row = cur.fetchone()
        if row:
            existing_name = (row["name"] or "").strip()
            if not existing_name and gname:
                cur.execute("UPDATE zalo_oa_chat_groups SET name = %s WHERE group_id = %s", (gname, gid))
            elif existing_name and not gname:
                gname = existing_name
        else:
            cur.execute(
                """INSERT INTO zalo_oa_chat_groups (group_id, name, type, member_count, updated_at)
                   VALUES (%s, %s, 'import', 0, CURRENT_TIMESTAMP)""",
                (gid, gname or ""),
            )
            learned = True

    return gid, gname, learned


def _sync_customer_location_links(
    cur,
    customer_id: int,
    pickup_location_ids: Optional[List[int]] = None,
    delivery_location_ids: Optional[List[int]] = None,
):
    """Đồng bộ hai chiều giữa Khách hàng và Điểm nhận/giao (locations.customer_ids)."""
    cid = int(customer_id)
    if pickup_location_ids is not None:
        pids = sorted({int(x) for x in pickup_location_ids if int(x) > 0})
        cur.execute(
            """UPDATE locations
               SET customer_ids = array_remove(customer_ids, %s),
                   updated_at = CURRENT_TIMESTAMP
               WHERE is_active = TRUE AND kind IN ('PICKUP', 'BOTH')
                 AND %s = ANY(customer_ids) AND NOT (id = ANY(%s))""",
            (cid, cid, pids),
        )
        if pids:
            cur.execute(
                """UPDATE locations
                   SET customer_ids = ARRAY(SELECT DISTINCT unnest(customer_ids || ARRAY[%s]::INTEGER[]) ORDER BY 1),
                       updated_at = CURRENT_TIMESTAMP
                   WHERE is_active = TRUE AND id = ANY(%s) AND NOT (%s = ANY(customer_ids))""",
                (cid, pids, cid),
            )
            cur.execute(
                "SELECT name FROM locations WHERE is_active = TRUE AND id = ANY(%s) ORDER BY COALESCE(stt, 999999) ASC, id ASC LIMIT 1",
                (pids,),
            )
            prow = cur.fetchone()
            if prow and prow.get("name"):
                cur.execute(
                    "UPDATE customers SET pickup_location_name = %s WHERE id = %s AND (pickup_location_name IS NULL OR pickup_location_name = '')",
                    (prow["name"], cid),
                )
    if delivery_location_ids is not None:
        dids = sorted({int(x) for x in delivery_location_ids if int(x) > 0})
        cur.execute(
            """UPDATE locations
               SET customer_ids = array_remove(customer_ids, %s),
                   updated_at = CURRENT_TIMESTAMP
               WHERE is_active = TRUE AND kind IN ('DELIVERY', 'BOTH')
                 AND %s = ANY(customer_ids) AND NOT (id = ANY(%s))""",
            (cid, cid, dids),
        )
        if dids:
            cur.execute(
                """UPDATE locations
                   SET customer_ids = ARRAY(SELECT DISTINCT unnest(customer_ids || ARRAY[%s]::INTEGER[]) ORDER BY 1),
                       updated_at = CURRENT_TIMESTAMP
                   WHERE is_active = TRUE AND id = ANY(%s) AND NOT (%s = ANY(customer_ids))""",
                (cid, dids, cid),
            )
            cur.execute(
                "SELECT name FROM locations WHERE is_active = TRUE AND id = ANY(%s) ORDER BY COALESCE(stt, 999999) ASC, id ASC LIMIT 1",
                (dids,),
            )
            drow = cur.fetchone()
            if drow and drow.get("name"):
                cur.execute(
                    "UPDATE customers SET delivery_location_name = %s WHERE id = %s AND (delivery_location_name IS NULL OR delivery_location_name = '')",
                    (drow["name"], cid),
                )


def _strip_vn_accents(s: str) -> str:
    if not s:
        return ""
    text = unicodedata.normalize("NFC", str(s)).lower().strip()
    text = text.replace("đ", "d")
    return "".join(ch for ch in unicodedata.normalize("NFD", text) if unicodedata.category(ch) != "Mn")


def _norm_match_token(s: str) -> str:
    return re.sub(r"[^a-z0-9]+", " ", _strip_vn_accents(s)).strip()


def _code_prefix_and_site(code_str: str):
    s = (code_str or "").strip()
    if "(" in s:
        p1, rest = s.split("(", 1)
        site = rest.split("/")[0].rstrip(")")
        p1_clean = re.sub(r"^m[\s_]+", "", _norm_match_token(p1)).strip()
        return p1_clean, _norm_match_token(site)
    return re.sub(r"^m[\s_]+", "", _norm_match_token(s)).strip(), ""


def _extract_customer_site_and_product(code_str: str, addr_str: str = ""):
    s = (code_str or "").strip()
    site = ""
    prod = ""
    if "(" in s:
        p1, rest = s.split("(", 1)
        if "/" in rest:
            site_part, prod_part = rest.split("/", 1)
            site = site_part.rstrip(")").strip()
            prod = prod_part.rstrip(")").strip()
            prod = re.sub(r"^[A-Za-z]+[.\-]", "", prod).strip()
        else:
            site = rest.rstrip(")").strip()
            if site.upper() == "M":
                site = re.sub(r"^[TVM]+_", "", p1).strip()
    elif "/" in s:
        p1, prod_part = s.split("/", 1)
        site = re.sub(r"^M_", "", p1).strip()
        prod = re.sub(r"^[A-Za-z]+[.\-]", "", prod_part).strip()
    if not prod and addr_str and addr_str.strip().lower() not in ("tro bay", "xi măng", "xi mang", "xỉ tro", "xỉ"):
        prod = addr_str.strip()
    return site, prod


def _infer_pickup_names_for_customer(c: dict, pickup_names_available: set) -> List[str]:
    code = (c.get("code") or "").strip()
    note = (c.get("note") or "").strip().lower()
    saved_pickup = (c.get("pickup_location_name") or "").strip()
    code_low = code.lower()

    res: List[str] = []
    if saved_pickup and saved_pickup in pickup_names_available:
        res.append(saved_pickup)

    brand = None
    if "/" in code:
        after_slash = code.split("/", 1)[1].strip()
        m = re.match(r"^([A-Za-z]+)[.\-]", after_slash)
        if m:
            brand = m.group(1).upper()

    inferred: List[str] = []
    if brand == "H":
        if any(k in code_low for k in ("khánh hòa", "cam ranh")):
            inferred = ["NM_Hà Tiên CR", "Ht_P.Hữu"]
        elif any(k in code_low for k in ("tân an", "đức hòa", "long an", "tiền giang", "an hữu", "mỹ an", "c.lãnh", "cao lãnh", "cà mau", "bến lức")):
            inferred = ["Ht_B.Lức", "Ht_P.Hữu"]
        else:
            inferred = ["Ht_P.Hữu", "Ht_B.Lức"]
    elif brand == "I":
        if any(k in code_low for k in ("bà rịa", "châu đức", "vũng tàu", "đất đỏ", "phú mỹ")):
            inferred = ["In_Thị Vải", "In_H.Phước"]
        elif any(k in code_low for k in ("khánh an", "cà mau", "kỷ an", "an giang", "kiên lương")):
            inferred = ["NM Insee _Hòn Chông", "In_H.Phước"]
        else:
            inferred = ["In_H.Phước", "In_Thị Vải"]
    elif brand == "F":
        inferred = ["Fc_H.Phước"]
    elif brand == "S":
        inferred = ["SCG"]
    elif brand == "C":
        inferred = ["Cẩm Phả"]
    elif brand == "L":
        if any(k in code_low for k in ("trần đề", "sóc trăng", "cần thơ", "cà mau")):
            inferred = ["Ls_Sóc Trăng", "NM Long Sơn_BLuc"]
        else:
            inferred = ["NM Long Sơn_BLuc", "Ls_Sóc Trăng"]
    elif code.startswith("T_") or note == "tro bay":
        if "cẩm phả" in code_low:
            inferred = ["Cẩm Phả", "Vĩnh Tân"]
        else:
            inferred = ["Vĩnh Tân", "NM2_Vĩnh Tân"]
    elif code.startswith("VC_") or "xỉ" in note:
        inferred = ["Cẩm Phả", "In_Thị Vải", "Ht_P.Hữu"]

    for p in inferred:
        if p in pickup_names_available and p not in res:
            res.append(p)
    return res


def _auto_link_locations_and_customers(cur) -> dict:
    """Tự động đối sánh và gắn kết hai chiều giữa Khách hàng (customers) và Điểm nhận/giao (locations)."""
    cur.execute(
        """SELECT id, code, name, address, note, pickup_location_name, delivery_location_name, product_code
           FROM customers
           WHERE is_active = TRUE AND COALESCE(source, 'manual') <> 'zalo_oa'
           ORDER BY id ASC"""
    )
    custs = [dict(r) for r in cur.fetchall()]
    cur.execute(
        """SELECT id, stt, vietmap_id, name, address, kind, customer_ids
           FROM locations
           WHERE is_active = TRUE
           ORDER BY COALESCE(stt, 999999) ASC, id ASC"""
    )
    locs = [dict(r) for r in cur.fetchall()]
    if not custs or not locs:
        return {"linked_locations": 0, "linked_customers": 0}

    loc_cust_sets = {loc["id"]: set(int(x) for x in (loc.get("customer_ids") or []) if int(x) > 0) for loc in locs}
    pickup_by_name = {loc["name"].strip(): loc for loc in locs if (loc.get("kind") or "").upper() in ("PICKUP", "BOTH")}
    pickup_names_available = set(pickup_by_name.keys())

    cust_matched_deliveries = {c["id"]: [] for c in custs}

    for loc in locs:
        if (loc.get("kind") or "").upper() not in ("DELIVERY", "BOTH"):
            continue
        ln = (loc.get("name") or "").strip()
        ln_norm = _norm_match_token(ln)
        lp1, lsite = _code_prefix_and_site(ln)
        matched = []

        for c in custs:
            cc_n = _norm_match_token(c["code"])
            cp1, csite = _code_prefix_and_site(c["code"])
            if cc_n == ln_norm:
                matched.append(c)
            elif lp1 and lsite and cp1 == lp1 and csite and (csite == lsite or lsite in csite or csite in lsite):
                matched.append(c)

        for c in custs:
            if c in matched:
                continue
            cc_n = _norm_match_token(c["code"])
            if "trung hieu" in ln_norm and "trung hieu" in cc_n:
                matched.append(c)
            elif "mecofood" in ln_norm and "mecofood" in cc_n:
                matched.append(c)
            elif "tthchinh" in ln_norm and "thu thiem" in cc_n:
                matched.append(c)
            elif "nui day" in ln_norm and "nui day" in cc_n:
                matched.append(c)
            elif re.search(r"\buni\b", ln_norm) and re.search(r"\buni\b", cc_n):
                matched.append(c)
            elif "trung nam" in ln_norm and "trung nam" in cc_n:
                if ("t nam" in ln_norm and "thuan nam" in cc_n) or ("c ranh" in ln_norm and "cam ranh" in cc_n) or ("t hai" in ln_norm and "thap cham" in cc_n):
                    matched.append(c)
            elif "khoi huy" in ln_norm and "khoi huy" in cc_n:
                if ("b chanh" in ln_norm and "binh chanh" in cc_n) or ("nha be" in ln_norm and "nha be" in cc_n):
                    matched.append(c)
            elif "mekong thuong tin" in ln_norm and "mktt ben luc" in cc_n:
                matched.append(c)
            elif "fecon hoa phat" in ln_norm and "hoa phat" in cc_n:
                matched.append(c)
            elif "nhu cuong" in ln_norm and "nhu cuong" in cc_n:
                matched.append(c)
            elif "khanh an" in ln_norm and "khanh an" in cc_n:
                matched.append(c)
            elif "kii an" in ln_norm and "ky an" in cc_n:
                matched.append(c)
            elif "lize2" in ln_norm and "lizen" in cc_n:
                matched.append(c)
            elif "metro2" in ln_norm and "metro line 2" in cc_n:
                matched.append(c)
            elif "gia viet" in ln_norm and "gia viet" in cc_n:
                if ("thap cham" in ln_norm and "thap cham" in cc_n) or ("phuoc trung" in ln_norm and "phuoc trung" in cc_n):
                    matched.append(c)
            elif "hung vuong" in ln_norm and "hung vuong" in cc_n:
                if ("b phuoc" in ln_norm and "b phuoc" in cc_n) or ("l thanh" in ln_norm and "l thanh" in cc_n) or ("v cuu" in ln_norm):
                    matched.append(c)
            elif "ctrinh 68" in ln_norm and "tm 68 vd3" in cc_n:
                matched.append(c)
            elif "hung dong" in ln_norm and ("hung dong" in cc_n or ("bau bang" in ln_norm and "lgk" in cc_n)):
                if ("binh phuoc" in ln_norm and ("binh phuoc" in cc_n or "chon thanh" in cc_n)) or \
                   ("vinh tan" in ln_norm and "vinh tan" in cc_n) or \
                   ("bau bang" in ln_norm and "bau bang" in cc_n):
                    matched.append(c)
            elif "dloc phat" in ln_norm and ("dloc phat" in cc_n or "dgiang phat" in cc_n):
                if ("di an" in ln_norm and "di an" in cc_n) or ("bau bang" in ln_norm and "dloc phat" in cc_n):
                    matched.append(c)
            elif "dgiang phat" in ln_norm and "tan khanh" in ln_norm and "tan khanh" in cc_n:
                matched.append(c)
            elif "minh quan" in ln_norm and "minh quan" in cc_n:
                matched.append(c)
            elif "dong tam" in ln_norm and "dong tam" in cc_n and "lagi" in cc_n:
                matched.append(c)
            elif "dt an binh" in ln_norm and "dt an binh" in cc_n:
                matched.append(c)
            elif "t an binh" in ln_norm and "vinh cuu" in cc_n and "an binh" in cc_n:
                matched.append(c)
            elif "xuan pd" in ln_norm and ("xuan pd" in cc_n or "hdh" in cc_n):
                matched.append(c)
            elif "duc linh" in ln_norm and "duc linh" in cc_n:
                matched.append(c)
            elif "da teh" in ln_norm and "da teh" in cc_n:
                matched.append(c)
            elif "chop vung" in ln_norm and "tazon" not in ln_norm and "chop vung" in cc_n and "tazon" not in cc_n:
                matched.append(c)
            elif "trieu khanh" in ln_norm and "trieu khanh" in cc_n:
                matched.append(c)
            elif "thien an" in ln_norm and "cao lanh" in ln_norm and "my an c lanh" in cc_n:
                matched.append(c)
            elif "hong an can duoc" in ln_norm and "tnam" in cc_n:
                matched.append(c)

        for c in matched:
            loc_cust_sets[loc["id"]].add(c["id"])
            cust_matched_deliveries[c["id"]].append(ln)

    linked_customers_count = 0
    for c in custs:
        cid = c["id"]
        p_names = _infer_pickup_names_for_customer(c, pickup_names_available)
        for pname in p_names:
            ploc = pickup_by_name.get(pname)
            if ploc:
                loc_cust_sets[ploc["id"]].add(cid)

        site, prod = _extract_customer_site_and_product(c.get("code") or "", c.get("address") or "")
        new_pickup = (c.get("pickup_location_name") or "").strip() or (p_names[0] if p_names else "")
        d_matches = cust_matched_deliveries.get(cid) or []
        new_delivery = (c.get("delivery_location_name") or "").strip()
        if d_matches and (not new_delivery or new_delivery == site):
            new_delivery = d_matches[0]
        elif not new_delivery:
            new_delivery = site
        new_prod = (c.get("product_code") or "").strip() or prod

        if new_pickup or new_delivery:
            linked_customers_count += 1

        if (
            new_pickup != (c.get("pickup_location_name") or "")
            or new_delivery != (c.get("delivery_location_name") or "")
            or new_prod != (c.get("product_code") or "")
        ):
            cur.execute(
                """UPDATE customers
                   SET pickup_location_name = %s,
                       delivery_location_name = %s,
                       product_code = %s,
                       updated_at = CURRENT_TIMESTAMP
                   WHERE id = %s""",
                (new_pickup or None, new_delivery or None, new_prod or None, cid),
            )

    linked_locations_count = 0
    for loc in locs:
        lid = loc["id"]
        sorted_ids = sorted(loc_cust_sets[lid])
        if sorted_ids:
            linked_locations_count += 1
        old_ids = sorted(int(x) for x in (loc.get("customer_ids") or []) if int(x) > 0)
        if sorted_ids != old_ids:
            cur.execute(
                "UPDATE locations SET customer_ids = %s, updated_at = CURRENT_TIMESTAMP WHERE id = %s",
                (sorted_ids, lid),
            )

    return {"linked_locations": linked_locations_count, "linked_customers": linked_customers_count}


@app.post("/api/v1/customers/import-excel")
def import_customers_excel(file: UploadFile = File(...), current_user: dict = Depends(require_dispatch_staff)):
    """Import danh sách khách hàng từ file Excel theo cấu trúc "cấu trúc khách hàng.xlsx"."""
    try:
        openpyxl = import_module("openpyxl")
    except ImportError:
        raise HTTPException(status_code=503, detail="Máy chủ chưa cài openpyxl. Chạy: pip install openpyxl")
    raw = file.file.read()
    if not raw:
        raise HTTPException(status_code=400, detail="File rỗng")
    try:
        wb = openpyxl.load_workbook(BytesIO(raw), data_only=True, read_only=True)
    except Exception:
        raise HTTPException(status_code=400, detail="Không đọc được file Excel. Yêu cầu file .xlsx theo mẫu")
    ws = wb.active
    header_row, col_map = _import_excel_find_header_row(ws)
    if header_row is None:
        raise HTTPException(
            status_code=400,
            detail='Không tìm thấy dòng tiêu đề trong 15 dòng đầu. File cần có các cột "MÃ KH CHI TIẾT" và "Tên KH" '
                   '(kèm "Group ID", "Tên nhóm Zalo thực tế" nếu muốn gắn nhóm Zalo OA)',
        )
    inserted = updated = groups_learned = skipped = with_group = 0
    skipped_details: List[str] = []
    errors: List[str] = []
    conn = get_db()
    cur = conn.cursor(cursor_factory=RealDictCursor)
    try:
        for row in ws.iter_rows(min_row=header_row + 1, max_col=IMPORT_EXCEL_MAX_COL, values_only=True):
            cells = list(row) + [None] * IMPORT_EXCEL_MAX_COL
            vals = {
                k: (_import_excel_cell_text(cells[col_map[k]]) if k in col_map else None)
                for k in IMPORT_EXCEL_KEYS
            }
            code, mang, ten_kh = vals["code"], vals["mang"], vals["ten_kh"]
            diem_giao, diem_di, san_pham = vals["diem_giao"], vals["diem_di"], vals["san_pham"]
            group_id, group_name = vals["group_id"], vals["group_name"]
            if not code:
                continue
            if not ten_kh:
                skipped += 1
                if len(skipped_details) < 20:
                    skipped_details.append(f"Dòng {code}: thiếu Tên KH")
                continue
            # Savepoint từng dòng: dòng lỗi không làm mất các dòng đã import trước đó
            cur.execute("SAVEPOINT import_row")
            try:
                resolved_gid, resolved_gname, learned = _import_excel_resolve_and_learn_group(cur, group_id, group_name)
                site_fallback, prod_fallback = _extract_customer_site_and_product(code, san_pham or "")
                pickup_val = _clean(diem_di)
                delivery_val = _clean(diem_giao) or _clean(site_fallback)
                product_val = _clean(san_pham) or _clean(prod_fallback)
                address = " - ".join(x for x in (delivery_val, pickup_val, product_val) if x)
                extra = {
                    "tax_code": None,
                    "contact_person": None,
                    "phone": None,
                    "email": None,
                    "address": address,
                    "note": mang,
                    "zalo_group_id": resolved_gid,      # Cột G: Group ID
                    "zalo_group_name": resolved_gname,  # Cột H: Tên nhóm Zalo thực tế
                    "pickup_location_name": pickup_val,
                    "delivery_location_name": delivery_val,
                    "product_code": product_val,
                }
                kind = _import_excel_upsert_customer(cur, code, ten_kh, extra)
                cur.execute("RELEASE SAVEPOINT import_row")
                if learned:
                    groups_learned += 1
                if resolved_gid or resolved_gname:
                    with_group += 1
                if kind == "inserted":
                    inserted += 1
                else:
                    updated += 1
            except Exception as e:
                cur.execute("ROLLBACK TO SAVEPOINT import_row")
                errors.append(f"{code}: {str(e)[:120]}")
        link_stats = _auto_link_locations_and_customers(cur)
        conn.commit()
    except Exception as e:
        conn.rollback()
        raise HTTPException(status_code=400, detail=f"Lỗi import: {str(e)[:200]}")
    finally:
        cur.close()
        conn.close()
    return {
        "inserted": inserted,
        "updated": updated,
        "groups_learned": groups_learned,
        "with_group": with_group,
        "linked_customers": link_stats.get("linked_customers", 0),
        "linked_locations": link_stats.get("linked_locations", 0),
        "missing_group_columns": [
            label for key, label in (("group_id", "Group ID"), ("group_name", "Tên nhóm Zalo thực tế"))
            if key not in col_map
        ],
        "skipped": skipped,
        "skipped_details": skipped_details,
        "errors": errors,
        "total": inserted + updated + skipped,
    }

@app.get("/api/v1/customers")
def get_customers(current_user: dict = Depends(require_dispatch_staff)):
    conn = get_db()
    cur = conn.cursor()
    # Chỉ lấy khách hàng nhập tay ('manual') hoặc nạp từ Excel ('excel'), bỏ qua các dòng follower Zalo OA cũ
    cur.execute(
        """SELECT * FROM customers
           WHERE is_active = TRUE AND COALESCE(source, 'manual') <> 'zalo_oa'
           ORDER BY name ASC, id ASC"""
    )
    rows = cur.fetchall()

    group_meta = {}
    try:
        cur.execute(
            """SELECT group_id, name, member_count, avatar, group_link, status, updated_at
               FROM zalo_oa_chat_groups"""
        )
        for g in cur.fetchall():
            group_meta[g["group_id"]] = dict(g)
    except Exception:
        conn.rollback()

    all_locs = []
    try:
        cur.execute(
            """SELECT id, stt, vietmap_id, name, address, kind, latitude, longitude, radius_m, customer_ids
               FROM locations
               WHERE is_active = TRUE
               ORDER BY COALESCE(stt, 999999) ASC, id ASC"""
        )
        all_locs = [dict(l) for l in cur.fetchall()]
    except Exception:
        conn.rollback()

    pickups_by_cust: dict = {}
    deliveries_by_cust: dict = {}
    for loc in all_locs:
        lkind = (loc.get("kind") or "BOTH").upper()
        loc_info = {
            "id": loc["id"],
            "name": loc.get("name") or "",
            "address": loc.get("address") or "",
            "latitude": loc.get("latitude"),
            "longitude": loc.get("longitude"),
            "radius_m": loc.get("radius_m"),
            "kind": lkind,
        }
        for cid in (loc.get("customer_ids") or []):
            cid_int = int(cid)
            if lkind in ("PICKUP", "BOTH"):
                pickups_by_cust.setdefault(cid_int, []).append(loc_info)
            if lkind in ("DELIVERY", "BOTH"):
                deliveries_by_cust.setdefault(cid_int, []).append(loc_info)

    for r in rows:
        cid = int(r["id"])
        gid = (r.get("zalo_group_id") or "").strip()
        gname_saved = (r.get("zalo_group_name") or "").strip()
        chat_groups = []
        latest_group_at = None
        if gid:
            gm = group_meta.get(gid) or {}
            # Ưu tiên tên nhóm đã lưu cho khách (cột "Tên nhóm Zalo thực tế" khi import Excel)
            live_name = gname_saved or (gm.get("name") or "").strip() or gid
            chat_groups.append({
                "group_id": gid,
                "label": live_name,
                "saved_name": gname_saved,
                "zalo_name": (gm.get("name") or "").strip(),
                "member_count": int(gm.get("member_count") or 0),
                "avatar": gm.get("avatar") or "",
                "group_link": gm.get("group_link") or "",
                "status": gm.get("status") or "",
            })
            if gm.get("updated_at"):
                latest_group_at = gm["updated_at"].isoformat() if hasattr(gm["updated_at"], "isoformat") else str(gm["updated_at"])
        r["zalo_oa_groups"] = []
        r["zalo_chat_groups"] = chat_groups
        r["zalo_group_updated_at"] = latest_group_at

        p_locs = pickups_by_cust.get(cid, [])
        d_locs = deliveries_by_cust.get(cid, [])
        r["linked_pickup_locations"] = p_locs
        r["linked_delivery_locations"] = d_locs
        r["pickup_location_ids"] = [x["id"] for x in p_locs]
        r["delivery_location_ids"] = [x["id"] for x in d_locs]
        if not (r.get("pickup_location_name") or "").strip() and p_locs:
            r["pickup_location_name"] = p_locs[0]["name"]
        if not (r.get("delivery_location_name") or "").strip() and d_locs:
            r["delivery_location_name"] = d_locs[0]["name"]
    cur.close()
    conn.close()
    return rows

@app.post("/api/v1/customers", status_code=status.HTTP_201_CREATED)
def create_customer(customer: CustomerCreate, current_user: dict = Depends(require_dispatch_staff)):
    code = _clean(customer.code)
    name = _clean(customer.name)
    if not code or not name:
        raise HTTPException(status_code=400, detail="Mã khách hàng và Tên khách hàng là bắt buộc")
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT id, is_active FROM customers WHERE LOWER(code) = LOWER(%s)", (code,))
        dup = cur.fetchone()
        gid = _clean(customer.zalo_group_id)
        gname = _clean(customer.zalo_group_name)
        if gid and not gname:
            cur.execute("SELECT name FROM zalo_oa_chat_groups WHERE group_id = %s", (gid,))
            grow = cur.fetchone()
            if grow and (grow.get("name") or "").strip():
                gname = grow["name"].strip()
        elif not gid:
            gname = None
        field_vals = {f: _clean(getattr(customer, f)) for f in CUSTOMER_FIELDS}
        field_vals["code"] = code
        field_vals["name"] = name
        field_vals["zalo_group_id"] = gid
        field_vals["zalo_group_name"] = gname
        values = [field_vals[f] for f in CUSTOMER_FIELDS]
        if dup and dup["is_active"]:
            raise HTTPException(status_code=400, detail=f"Mã khách hàng '{code}' đã tồn tại")
        if dup:
            # Mã từng bị xóa mềm: kích hoạt lại với thông tin mới
            cur.execute(
                f"""UPDATE customers SET {', '.join(f + ' = %s' for f in CUSTOMER_FIELDS)},
                    source = 'manual', is_active = TRUE, updated_at = CURRENT_TIMESTAMP WHERE id = %s RETURNING *""",
                values + [dup["id"]]
            )
        else:
            cur.execute(
                f"""INSERT INTO customers ({', '.join(CUSTOMER_FIELDS)}, source)
                    VALUES ({', '.join(['%s'] * len(CUSTOMER_FIELDS))}, 'manual') RETURNING *""",
                values
            )
        created = cur.fetchone()
        if created and (customer.pickup_location_ids is not None or customer.delivery_location_ids is not None):
            _sync_customer_location_links(
                cur,
                created["id"],
                customer.pickup_location_ids,
                customer.delivery_location_ids,
            )
            cur.execute("SELECT * FROM customers WHERE id = %s", (created["id"],))
            created = cur.fetchone()
        conn.commit()
        cur.close()
        conn.close()
        return created
    except HTTPException:
        conn.rollback()
        conn.close()
        raise
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))

@app.put("/api/v1/customers/{customer_id}")
def update_customer(customer_id: int, customer: CustomerUpdate, current_user: dict = Depends(require_dispatch_staff)):
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT id FROM customers WHERE id = %s AND is_active = TRUE", (customer_id,))
        if not cur.fetchone():
            raise HTTPException(status_code=404, detail="Không tìm thấy khách hàng")
        fields, params = [], []
        for f in CUSTOMER_FIELDS:
            raw = getattr(customer, f)
            if raw is None:
                continue
            val = _clean(raw)
            if f in ("code", "name") and not val:
                raise HTTPException(status_code=400, detail="Mã khách hàng và Tên khách hàng không được để trống")
            fields.append(f"{f} = %s")
            params.append(val)
        if "zalo_group_id = %s" in fields:
            gid_val = params[fields.index("zalo_group_id = %s")]
            if not gid_val:
                if "zalo_group_name = %s" in fields:
                    params[fields.index("zalo_group_name = %s")] = None
                else:
                    fields.append("zalo_group_name = %s")
                    params.append(None)
            elif "zalo_group_name = %s" not in fields or not params[fields.index("zalo_group_name = %s")]:
                cur.execute("SELECT name FROM zalo_oa_chat_groups WHERE group_id = %s", (gid_val,))
                grow = cur.fetchone()
                live_gname = grow["name"].strip() if grow and (grow.get("name") or "").strip() else None
                if "zalo_group_name = %s" in fields:
                    params[fields.index("zalo_group_name = %s")] = live_gname
                else:
                    fields.append("zalo_group_name = %s")
                    params.append(live_gname)
        if "code = %s" in fields:
            new_code = params[fields.index("code = %s")]
            cur.execute("SELECT id FROM customers WHERE LOWER(code) = LOWER(%s) AND id <> %s", (new_code, customer_id))
            if cur.fetchone():
                raise HTTPException(status_code=400, detail=f"Mã khách hàng '{new_code}' đã tồn tại")
        if not fields:
            cur.execute("SELECT * FROM customers WHERE id = %s", (customer_id,))
        else:
            params.append(customer_id)
            cur.execute(
                f"UPDATE customers SET {', '.join(fields)}, updated_at = CURRENT_TIMESTAMP WHERE id = %s RETURNING *",
                params
            )
        updated = cur.fetchone()
        if customer.pickup_location_ids is not None or customer.delivery_location_ids is not None:
            _sync_customer_location_links(
                cur,
                customer_id,
                customer.pickup_location_ids,
                customer.delivery_location_ids,
            )
            cur.execute("SELECT * FROM customers WHERE id = %s", (customer_id,))
            updated = cur.fetchone()
        conn.commit()
        cur.close()
        conn.close()
        return updated
    except HTTPException:
        conn.rollback()
        conn.close()
        raise
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))

@app.delete("/api/v1/customers/{customer_id}")
def delete_customer(customer_id: int, current_user: dict = Depends(require_dispatch_staff)):
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT id, name FROM customers WHERE id = %s AND is_active = TRUE", (customer_id,))
        existing = cur.fetchone()
        if not existing:
            raise HTTPException(status_code=404, detail="Không tìm thấy khách hàng")
        # Xóa mềm để giữ lịch sử
        cur.execute("UPDATE customers SET is_active = FALSE, updated_at = CURRENT_TIMESTAMP WHERE id = %s", (customer_id,))
        conn.commit()
        cur.close()
        conn.close()
        return {"message": f"Đã xóa khách hàng '{existing['name']}'"}
    except HTTPException:
        conn.rollback()
        conn.close()
        raise
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))

# 3c. Đồng bộ Khách hàng từ Zalo OA (Điều phối, Quản lý, Admin)
# Cấu hình bằng biến môi trường:
#   ZALO_APP_ID, ZALO_APP_SECRET : lấy ở developers.zalo.me
#   ZALO_REDIRECT_URI            : https://saomai-api.type.vn/api/v1/zalo-oa/callback (phải khai báo y hệt trên Zalo)
ZALO_APP_ID = os.getenv("ZALO_APP_ID", "").strip()
ZALO_APP_SECRET = os.getenv("ZALO_APP_SECRET", "").strip()
ZALO_REDIRECT_URI = os.getenv("ZALO_REDIRECT_URI", "https://saomai-api.type.vn/api/v1/zalo-oa/callback").strip()
ZALO_OAUTH_BASE = os.getenv("ZALO_OAUTH_BASE", "https://oauth.zaloapp.com").rstrip("/")
ZALO_OPENAPI_BASE = os.getenv("ZALO_OPENAPI_BASE", "https://openapi.zalo.me").rstrip("/")
ZALO_PAGE_SIZE = 50  # Zalo cho tối đa 50 người mỗi trang

_zalo_lock = threading.Lock()
_zalo_sync = {"running": False}


class ZaloAuthRequired(Exception):
    pass


def _zalo_configured() -> bool:
    return bool(ZALO_APP_ID and ZALO_APP_SECRET and ZALO_REDIRECT_URI)


def _zalo_token_row(cur):
    cur.execute("SELECT * FROM zalo_oa_tokens WHERE id = 1")
    return cur.fetchone()


def _zalo_save_token(cur, data: dict, oa_id=None, authorized_by=None):
    access = data.get("access_token")
    refresh = data.get("refresh_token")
    if not access or not refresh:
        raise ZaloAuthRequired(data.get("error_description") or data.get("error_name") or "Zalo không trả về token")
    try:
        ttl = int(data.get("expires_in") or 90000)
    except (TypeError, ValueError):
        ttl = 90000
    now = datetime.now(timezone.utc)
    cur.execute(
        """INSERT INTO zalo_oa_tokens (id, oa_id, access_token, refresh_token, access_expires_at, refresh_expires_at, authorized_by, updated_at)
           VALUES (1, %s, %s, %s, %s, %s, %s, CURRENT_TIMESTAMP)
           ON CONFLICT (id) DO UPDATE SET
             oa_id = COALESCE(EXCLUDED.oa_id, zalo_oa_tokens.oa_id),
             access_token = EXCLUDED.access_token,
             refresh_token = EXCLUDED.refresh_token,
             access_expires_at = EXCLUDED.access_expires_at,
             refresh_expires_at = EXCLUDED.refresh_expires_at,
             authorized_by = COALESCE(EXCLUDED.authorized_by, zalo_oa_tokens.authorized_by),
             updated_at = CURRENT_TIMESTAMP""",
        (oa_id, access, refresh, now + timedelta(seconds=max(ttl - 300, 60)), now + timedelta(days=90), authorized_by),
    )


def _zalo_access_token() -> str:
    """Lấy access token còn hạn, tự làm mới bằng refresh token nếu đã hết hạn."""
    conn = get_db()
    cur = conn.cursor()
    try:
        row = _zalo_token_row(cur)
        if not row:
            raise ZaloAuthRequired("OA chưa được cấp quyền")
        if row["access_expires_at"] > datetime.now(timezone.utc):
            return row["access_token"]
        res = requests.post(
            f"{ZALO_OAUTH_BASE}/v4/oa/access_token",
            headers={"secret_key": ZALO_APP_SECRET},
            data={"refresh_token": row["refresh_token"], "app_id": ZALO_APP_ID, "grant_type": "refresh_token"},
            timeout=20,
        )
        data = res.json()
        if not data.get("access_token"):
            # Refresh token hết hạn hoặc đã bị thu hồi: phải cấp quyền lại
            cur.execute("DELETE FROM zalo_oa_tokens WHERE id = 1")
            conn.commit()
            raise ZaloAuthRequired(data.get("error_description") or "Refresh token Zalo không còn hiệu lực")
        _zalo_save_token(cur, data)  # Refresh token của Zalo chỉ dùng được 1 lần, phải lưu bản mới
        conn.commit()
        return data["access_token"]
    finally:
        cur.close()
        conn.close()


def _zalo_appsecret_proof(token: str) -> str:
    # Ứng dụng Zalo bật "appsecret_proof" thì mọi lời gọi OpenAPI phải kèm HMAC-SHA256(access_token, app_secret)
    return hmac.new(ZALO_APP_SECRET.encode(), token.encode(), hashlib.sha256).hexdigest()


class ZaloRateLimited(Exception):
    """Zalo trả lỗi -32: OA đã đạt giới hạn số lần gọi API (rate limit)."""
    pass


class ZaloUserBanned(Exception):
    """Zalo trả lỗi -227: người dùng bị khóa hoặc không hoạt động quá 45 ngày."""
    pass


_ZALO_RATE_MAX_RETRIES = 5   # số lần thử lại tối đa khi dính rate limit
_ZALO_RATE_WAIT = 15         # giây chờ giữa các lần thử lại (giới hạn Zalo tính theo phút)


def _zalo_get(path: str, payload: dict, token: str) -> dict:
    for attempt in range(_ZALO_RATE_MAX_RETRIES + 1):
        res = requests.get(
            f"{ZALO_OPENAPI_BASE}{path}",
            headers={"access_token": token, "appsecret_proof": _zalo_appsecret_proof(token)},
            params={"data": json.dumps(payload)},
            timeout=20,
        )
        try:
            body = res.json()
        except ValueError:
            raise RuntimeError(f"Zalo trả về nội dung không phải JSON (HTTP {res.status_code})")
        err = body.get("error", 0)
        if err in (-216, -124, -14014):  # token không hợp lệ / hết hạn / bị thu hồi
            raise ZaloAuthRequired(body.get("message") or "Access token Zalo không hợp lệ")
        if err == -32:  # OA đạt giới hạn gọi API: chờ rồi thử lại
            if attempt >= _ZALO_RATE_MAX_RETRIES:
                raise ZaloRateLimited("OA đã đạt giới hạn gọi API Zalo (thử lại nhiều lần không thành công)")
            time.sleep(_ZALO_RATE_WAIT)
            continue
        if err == -227:  # người dùng bị khóa / không hoạt động quá 45 ngày: bỏ qua
            raise ZaloUserBanned(body.get("message") or "Người dùng bị khóa hoặc không hoạt động quá 45 ngày")
        if err != 0:
            raise RuntimeError(f"Zalo trả lỗi {err}: {body.get('message')}")
        return body.get("data") or {}
    raise ZaloRateLimited("OA đã đạt giới hạn gọi API Zalo")


def _norm_phone(p) -> str:
    digits = "".join(ch for ch in str(p or "") if ch.isdigit())
    if digits.startswith("84") and len(digits) >= 11:
        digits = "0" + digits[2:]
    return digits


def _zalo_fetch_groups(token: str) -> list:
    """Lấy toàn bộ nhóm (tag) phân loại người quan tâm của OA (tối đa 50 nhóm/trang)."""
    groups, offset = [], 0
    while True:
        page = _zalo_get("/v2.0/oa/tag/getlist", {"offset": offset, "count": 50}, token)
        tags = page.get("tags") or []
        for t in tags:
            tag_id = str(t.get("id") or "").strip()
            name = _clean(t.get("name"))
            if tag_id and name:
                groups.append({"tag_id": tag_id, "name": name})
        offset += 50
        total = int(page.get("total") or 0)
        if not tags or offset >= total or len(groups) >= 2000:
            break
    groups.sort(key=lambda g: g["name"].lower())
    return groups


def _sync_user_group_rows(cur, customer_id, tag_names):
    """Ghi đè danh sách nhóm Zalo OA của một khách hàng (xóa cũ, chèn mới)."""
    if not customer_id:
        return
    cur.execute("DELETE FROM zalo_oa_user_groups WHERE customer_id = %s", (customer_id,))
    for tn in dict.fromkeys(tag_names):  # khử trùng lặp, giữ thứ tự
        cur.execute(
            "INSERT INTO zalo_oa_user_groups (customer_id, tag_name) VALUES (%s, %s) ON CONFLICT DO NOTHING",
            (customer_id, tn),
        )


def _zalo_stub_customer(cur, uid: str) -> str:
    # Zalo từ chối trả hồ sơ (bị khóa / chưa từng tương tác): vẫn tạo bản ghi tối
    # thiểu theo user_id để đủ danh sách khách hàng; hồ sơ thật (tên, avatar) sẽ
    # tự cập nhật ở lần đồng bộ kế tiếp khi Zalo mở dữ liệu người này.
    cur.execute("SELECT id, is_active, name FROM customers WHERE zalo_user_id = %s", (uid,))
    row = cur.fetchone()
    if row:
        if not row["is_active"]:
            return "skipped"
        cur.execute(
            "UPDATE customers SET zalo_synced_at = CURRENT_TIMESTAMP, updated_at = CURRENT_TIMESTAMP WHERE id = %s",
            (row["id"],),
        )
        return "updated"
    code = f"ZL{uid}"[:50]
    cur.execute("SELECT id FROM customers WHERE LOWER(code) = LOWER(%s)", (code,))
    if cur.fetchone():
        return "skipped"
    cur.execute(
        """INSERT INTO customers (code, name, note, source, zalo_user_id, zalo_synced_at)
           VALUES (%s, %s, %s, 'zalo_oa', %s, CURRENT_TIMESTAMP)
           RETURNING id""",
        (code, f"Zalo {uid[-6:]}", "Đồng bộ từ Zalo OA (hồ sơ bị Zalo ẩn)", uid),
    )
    cur.fetchone()
    return "created"


def _zalo_upsert_customer(cur, info: dict) -> str:
    uid = str(info.get("user_id") or "").strip()
    if not uid:
        return "skipped"
    # Danh sách tên nhóm (tag) Zalo đang gắn cho người này (trả kèm user/detail)
    tag_names = []
    for tn in ((info.get("tags_and_notes_info") or {}).get("tag_names") or []):
        tn_clean = _clean(tn)
        if tn_clean:
            tag_names.append(tn_clean[:255])
    shared = info.get("shared_info") or {}
    display = _clean(info.get("display_name")) or _clean(info.get("user_alias"))
    name = _clean(shared.get("name")) or display or f"Zalo {uid[-6:]}"
    phone = _norm_phone(shared.get("phone")) or None
    address = ", ".join(x for x in [_clean(shared.get("address")), _clean(shared.get("district")), _clean(shared.get("city"))] if x) or None
    avatar = _clean(info.get("avatar"))

    cur.execute("SELECT id, is_active, name FROM customers WHERE zalo_user_id = %s", (uid,))
    row = cur.fetchone()
    if row:
        if not row["is_active"]:
            return "skipped"  # Khách đã bị xóa tay thì không tự hồi sinh
        # Chỉ ghi đè thông tin Zalo, các trường người dùng đã sửa tay chỉ được điền khi đang trống
        # Nếu đây là bản ghi dự phòng (hồ sơ trước đó bị Zalo ẩn) thì thay tên dự phòng bằng tên thật
        _cur_name = str(row["name"] or "").strip()
        _p = _cur_name.split()
        name_override = name if (len(_p) == 2 and _p[0] == "Zalo" and _p[1].isdigit()) else None
        cur.execute(
            """UPDATE customers SET name = COALESCE(%s, name), zalo_display_name = %s, zalo_avatar = %s, zalo_synced_at = CURRENT_TIMESTAMP,
                   phone = COALESCE(NULLIF(phone, ''), %s), address = COALESCE(NULLIF(address, ''), %s),
                   updated_at = CURRENT_TIMESTAMP
               WHERE id = %s""",
            (name_override, display, avatar, phone, address, row["id"]),
        )
        _sync_user_group_rows(cur, row["id"], tag_names)
        return "updated"

    if phone:
        # Gắn ID Zalo vào khách hàng tạo tay có cùng số điện thoại (chỉ khi khớp đúng 1 khách)
        cur.execute(
            """SELECT id, phone FROM customers WHERE is_active = TRUE AND zalo_user_id IS NULL
               AND phone IS NOT NULL AND phone <> ''""")
        same = [r["id"] for r in cur.fetchall() if _norm_phone(r["phone"]) == phone]
        if len(same) == 1:
            cur.execute(
                """UPDATE customers SET zalo_user_id = %s, zalo_display_name = %s, zalo_avatar = %s,
                       zalo_synced_at = CURRENT_TIMESTAMP, address = COALESCE(NULLIF(address, ''), %s),
                       updated_at = CURRENT_TIMESTAMP WHERE id = %s""",
                (uid, display, avatar, address, same[0]),
            )
            _sync_user_group_rows(cur, same[0], tag_names)
            return "linked"

    code = f"ZL{uid}"[:50]
    cur.execute("SELECT id FROM customers WHERE LOWER(code) = LOWER(%s)", (code,))
    if cur.fetchone():
        return "skipped"
    cur.execute(
        """INSERT INTO customers (code, name, phone, address, note, source, zalo_user_id, zalo_display_name, zalo_avatar, zalo_synced_at)
           VALUES (%s, %s, %s, %s, %s, 'zalo_oa', %s, %s, %s, CURRENT_TIMESTAMP)
           RETURNING id""",
        (code, name, phone, address, "Đồng bộ từ Zalo OA", uid, display, avatar),
    )
    _sync_user_group_rows(cur, cur.fetchone()["id"], tag_names)
    return "created"


def _zalo_run_sync(started_by: str):
    stats = {"total": 0, "processed": 0, "created": 0, "updated": 0, "linked": 0, "skipped": 0, "failed": 0}
    error = None
    needs_auth = False
    try:
        token = _zalo_access_token()
        user_ids, offset, seen = [], 0, set()
        while True:
            page = _zalo_get("/v3.0/oa/user/getlist",
                             {"offset": offset, "count": ZALO_PAGE_SIZE, "tag_name": ""}, token)
            users = page.get("users") or []
            stats["total"] = int(page.get("total") or 0)
            for u in users:
                uid = str(u.get("user_id") or "").strip()
                if uid and uid not in seen:
                    seen.add(uid)
                    user_ids.append(uid)
            with _zalo_lock:
                _zalo_sync.update(stats)
            # Zalo v3 trả kèm next_offset cho trang kế tiếp; nếu không có thì tự tăng.
            # Luôn dừng khi một trang trả về ít người hơn số lượng yêu cầu (hết danh sách).
            next_offset = page.get("next_offset")
            try:
                next_offset = int(next_offset) if next_offset is not None else offset + ZALO_PAGE_SIZE
            except (TypeError, ValueError):
                next_offset = offset + ZALO_PAGE_SIZE
            if len(users) < ZALO_PAGE_SIZE or next_offset <= offset or next_offset >= stats["total"]:
                break
            offset = next_offset
        stats["total"] = len(user_ids)
        conn = get_db()
        cur = conn.cursor()
        try:
            for uid in user_ids:
                try:
                    info = _zalo_get("/v3.0/oa/user/detail", {"user_id": uid}, token)
                    info.setdefault("user_id", uid)
                    result = _zalo_upsert_customer(cur, info)
                    conn.commit()
                    stats[result] += 1
                except ZaloAuthRequired:
                    raise
                except ZaloRateLimited as e:
                    conn.rollback()
                    error = f"Đồng bộ dừng ở {stats['processed']}/{stats['total']} người: {e}. Vui lòng thử lại sau vài phút."
                    print(f"[zalo-oa] {error}")
                    break
                except ZaloUserBanned as e:
                    conn.rollback()
                    try:
                        result = _zalo_stub_customer(cur, uid)
                        conn.commit()
                        stats[result] += 1
                        print(f"[zalo-oa] Hồ sơ bị Zalo ẩn (khóa/ngủ đông), tạo bản ghi tối thiểu {uid}")
                    except Exception as e2:
                        conn.rollback()
                        stats["skipped"] += 1
                        print(f"[zalo-oa] Bỏ qua user {uid}: {e2}")
                except Exception as e:
                    conn.rollback()
                    if "-232" in str(e):
                        # User chưa từng tương tác với OA: vẫn tạo bản ghi tối thiểu
                        try:
                            result = _zalo_stub_customer(cur, uid)
                            conn.commit()
                            stats[result] += 1
                            print(f"[zalo-oa] User chưa từng tương tác, tạo bản ghi tối thiểu {uid}")
                        except Exception as e2:
                            conn.rollback()
                            stats["skipped"] += 1
                            print(f"[zalo-oa] Bỏ qua user {uid}: {e2}")
                    else:
                        stats["failed"] += 1
                        print(f"[zalo-oa] Lỗi đồng bộ user {uid}: {e}")
                stats["processed"] += 1
                with _zalo_lock:
                    _zalo_sync.update(stats)
        finally:
            cur.close()
            conn.close()
    except ZaloAuthRequired as e:
        needs_auth, error = True, f"Cần cấp quyền Zalo OA lại: {e}"
    except Exception as e:
        error = f"Đồng bộ thất bại: {e}"
    with _zalo_lock:
        _zalo_sync.update(stats)
        _zalo_sync.update({"running": False, "error": error, "needs_auth": needs_auth,
                           "finished_at": datetime.now(timezone.utc).isoformat(), "started_by": started_by})


ZALO_OA_ENABLED_SETTING_KEY = "zalo_oa_enabled"


class ZaloOaConfigIn(BaseModel):
    enabled: bool


def _parse_bool_setting(raw_value: Optional[str], default: bool = False) -> bool:
    if raw_value is None:
        return default
    return str(raw_value).strip().lower() in ("1", "true", "yes", "on")


def _get_zalo_oa_enabled_info(cur=None) -> dict:
    """Đọc trạng thái bật/tắt kết nối Zalo OA từ system_settings (mặc định: TẮT)."""
    own_conn = None
    try:
        if cur is None:
            own_conn = get_db()
            cur = own_conn.cursor()
        cur.execute(
            "SELECT value, updated_by, updated_at FROM system_settings WHERE key = %s",
            (ZALO_OA_ENABLED_SETTING_KEY,),
        )
        row = cur.fetchone()
        if not row:
            return {"enabled": False, "updated_by": None, "updated_at": None}
        return {
            "enabled": _parse_bool_setting(row.get("value"), default=False),
            "updated_by": row.get("updated_by"),
            "updated_at": row.get("updated_at"),
        }
    except Exception:
        return {"enabled": False, "updated_by": None, "updated_at": None}
    finally:
        if own_conn is not None:
            try:
                cur.close()
            except Exception:
                pass
            try:
                own_conn.close()
            except Exception:
                pass


def _is_zalo_oa_enabled(cur=None) -> bool:
    return bool(_get_zalo_oa_enabled_info(cur=cur)["enabled"])


def _require_zalo_oa_enabled(action_label: Optional[str] = None):
    if not _is_zalo_oa_enabled():
        prefix = (
            f"Tính năng kết nối Zalo OA đang tắt, không thể {action_label}."
            if action_label
            else "Tính năng kết nối Zalo OA đang tắt, không thể gửi tin nhắn lên nhóm Zalo OA hoặc gọi API Zalo OA."
        )
        raise HTTPException(
            status_code=403,
            detail=f"{prefix} Vui lòng bật kết nối trong Cấu hình > Cấu hình Zalo OA.",
        )


def _set_zalo_oa_enabled(enabled: bool, updated_by: str) -> dict:
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute(
            """INSERT INTO system_settings (key, value, updated_by, updated_at)
               VALUES (%s, %s, %s, CURRENT_TIMESTAMP)
               ON CONFLICT (key) DO UPDATE SET
                   value = EXCLUDED.value,
                   updated_by = EXCLUDED.updated_by,
                   updated_at = CURRENT_TIMESTAMP""",
            (ZALO_OA_ENABLED_SETTING_KEY, "true" if enabled else "false", updated_by),
        )
        conn.commit()
    except Exception as e:
        conn.rollback()
        raise HTTPException(status_code=500, detail=f"Không lưu được cấu hình Zalo OA: {e}")
    finally:
        cur.close()
        conn.close()
    return _zalo_status_payload()


def _zalo_status_payload():
    conn = get_db()
    cur = conn.cursor()
    try:
        row = _zalo_token_row(cur)
        enabled_info = _get_zalo_oa_enabled_info(cur=cur)
        cur.execute("SELECT COUNT(*) AS cnt FROM zalo_oa_chat_groups")
        group_count = int((cur.fetchone() or {}).get("cnt") or 0)
        total_group_messages = 0
        test_group_message_count = 0
        try:
            cur.execute("SELECT COUNT(*) AS cnt FROM zalo_oa_group_messages")
            total_group_messages = int((cur.fetchone() or {}).get("cnt") or 0)
            if (ZALO_OA_TEST_GROUP_ID or "").strip():
                cur.execute(
                    "SELECT COUNT(*) AS cnt FROM zalo_oa_group_messages WHERE group_id = %s",
                    ((ZALO_OA_TEST_GROUP_ID or "").strip(),),
                )
                test_group_message_count = int((cur.fetchone() or {}).get("cnt") or 0)
        except Exception:
            conn.rollback()
        cur.execute(
            """SELECT COUNT(*) AS cnt FROM customers
               WHERE is_active = TRUE
                 AND COALESCE(source, 'manual') <> 'zalo_oa'
                 AND zalo_group_id IS NOT NULL
                 AND TRIM(zalo_group_id) <> ''"""
        )
        linked_customer_count = int((cur.fetchone() or {}).get("cnt") or 0)
    finally:
        cur.close()
        conn.close()
    with _zalo_lock:
        sync = dict(_zalo_sync)
    updated_at = enabled_info.get("updated_at")
    enabled_flag = bool(enabled_info.get("enabled"))
    return {
        "configured": _zalo_configured(),
        "enabled": enabled_flag,
        "enabled_updated_by": enabled_info.get("updated_by"),
        "enabled_updated_at": updated_at.isoformat() if hasattr(updated_at, "isoformat") else updated_at,
        "connected": bool(row),
        "can_send_group_message": enabled_flag and bool(row),
        "oa_id": row["oa_id"] if row else None,
        "authorized_by": row["authorized_by"] if row else None,
        "group_count": group_count,
        "total_group_messages": total_group_messages,
        "test_group_message_count": test_group_message_count,
        "linked_customer_count": linked_customer_count,
        "order_auto_push_enabled": bool(ZALO_OA_ORDER_PUSH_ENABLED),
        "order_push_test_group_id": ZALO_OA_ORDER_TEST_GROUP_ID or None,
        "order_push_test_group_name": (
            ZALO_OA_ORDER_TEST_GROUP_NAME or None
        ) if ZALO_OA_ORDER_TEST_GROUP_ID else None,
        "sync": sync,
    }


@app.get("/api/v1/zalo-oa/status")
def zalo_oa_status(current_user: dict = Depends(require_dispatch_staff)):
    return _zalo_status_payload()


@app.put("/api/v1/zalo-oa/config")
def update_zalo_oa_config(
    body: ZaloOaConfigIn,
    current_user: dict = Depends(require_dispatch_staff),
):
    """Bật/tắt tính năng kết nối Zalo OA (chỉ Admin, Quản lý, Điều phối)."""
    return _set_zalo_oa_enabled(body.enabled, current_user["username"])


@app.post("/api/v1/zalo-oa/authorize-url")
def zalo_oa_authorize_url(current_user: dict = Depends(require_dispatch_staff)):
    _require_zalo_oa_enabled()
    if not _zalo_configured():
        raise HTTPException(status_code=503, detail="Máy chủ chưa cấu hình ZALO_APP_ID / ZALO_APP_SECRET")
    verifier = secrets.token_urlsafe(48)[:64]
    challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode("ascii")).digest()).decode().rstrip("=")
    state = secrets.token_urlsafe(24)
    conn = get_db()
    cur = conn.cursor()
    cur.execute("DELETE FROM zalo_oa_oauth_states WHERE created_at < NOW() - INTERVAL '30 minutes'")
    cur.execute("INSERT INTO zalo_oa_oauth_states (state, code_verifier, created_by) VALUES (%s, %s, %s)",
                (state, verifier, current_user["username"]))
    conn.commit()
    cur.close()
    conn.close()
    query = urlencode({"app_id": ZALO_APP_ID, "redirect_uri": ZALO_REDIRECT_URI,
                       "code_challenge": challenge, "state": state})
    return {"authorize_url": f"{ZALO_OAUTH_BASE}/v4/oa/permission?{query}", "expires_in": 1800}


def _zalo_html(title: str, message: str, ok: bool) -> HTMLResponse:
    color = "#15803d" if ok else "#b91c1c"
    body = f"""<!doctype html><html lang="vi"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>{html.escape(title)}</title></head>
<body style="font-family:sans-serif;max-width:480px;margin:60px auto;padding:0 16px;text-align:center">
<h2 style="color:{color}">{html.escape(title)}</h2><p>{html.escape(message)}</p>
<p style="color:#555">Bạn có thể đóng trang này và quay lại ứng dụng Vận tải VinTrans.</p></body></html>"""
    return HTMLResponse(body, status_code=200 if ok else 400)


@app.get("/api/v1/zalo-oa/callback", include_in_schema=False)
def zalo_oa_callback(code: Optional[str] = None, state: Optional[str] = None, oa_id: Optional[str] = None,
                     error: Optional[str] = None, error_description: Optional[str] = None):
    # Zalo chuyển trình duyệt về đây sau khi chủ OA đồng ý; bảo vệ bằng mã state dùng 1 lần
    if error or not code or not state:
        return _zalo_html("Chưa cấp quyền Zalo OA", error_description or error or "Thiếu mã xác thực từ Zalo", False)
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("DELETE FROM zalo_oa_oauth_states WHERE state = %s AND created_at > NOW() - INTERVAL '30 minutes' RETURNING *",
                    (state,))
        st = cur.fetchone()
        conn.commit()
        if not st:
            return _zalo_html("Liên kết đã hết hạn", "Hãy mở lại mục Cấu hình > Cấu hình Zalo OA trong ứng dụng để kết nối.", False)
        res = requests.post(
            f"{ZALO_OAUTH_BASE}/v4/oa/access_token",
            headers={"secret_key": ZALO_APP_SECRET},
            data={"code": code, "app_id": ZALO_APP_ID, "grant_type": "authorization_code",
                  "code_verifier": st["code_verifier"]},
            timeout=20,
        )
        _zalo_save_token(cur, res.json(), oa_id=oa_id, authorized_by=st["created_by"])
        conn.commit()
        return _zalo_html("Đã kết nối Zalo OA", "Kết nối thành công. Ứng dụng sẽ tự động lấy danh sách nhóm Zalo OA về phần mềm.", True)
    except Exception as e:
        conn.rollback()
        return _zalo_html("Cấp quyền thất bại", str(e), False)
    finally:
        cur.close()
        conn.close()


def _zalo_try_heal_from_crm() -> bool:
    """Mượn token sống từ CRM (api-zalocrm.type.vn) để tự hồi phục.

    CRM và hệ thống này dùng chung app Zalo nên token dùng chéo được.
    Trả về True nếu đã lưu được token còn sống vào DB.
    """
    try:
        crm_url = os.getenv("CRM_TOKEN_URL", "https://api-zalocrm.type.vn/v1/zalo/internal/token").strip()
        crm_secret = os.getenv("CRM_SHARE_SECRET", os.getenv("ZALO_APP_SECRET", ""))
        res = requests.get(crm_url, headers={"x-share-secret": crm_secret}, timeout=15)
        if res.status_code != 200:
            return False
        data = res.json()
        at = (data.get("access_token") or "").strip()
        if not at:
            return False
        # Xác thực token mượn được với Zalo trước khi lưu
        proof = hmac.new(ZALO_APP_SECRET.encode(), at.encode(), hashlib.sha256).hexdigest()
        check = requests.get(f"{ZALO_OPENAPI_BASE}/v2.0/oa/getoa",
                             headers={"access_token": at, "appsecret_proof": proof}, timeout=15)
        if check.json().get("error", 0) != 0:
            return False
        expires_at = datetime.now(timezone.utc) + timedelta(seconds=int(data.get("expires_in") or 0))
        conn_h = get_db()
        cur_h = conn_h.cursor()
        cur_h.execute(
            """UPDATE zalo_oa_tokens SET access_token = %s, access_expires_at = %s,
               updated_at = CURRENT_TIMESTAMP WHERE id = 1""",
            (at, expires_at),
        )
        if cur_h.rowcount == 0:
            cur_h.execute(
                """INSERT INTO zalo_oa_tokens (id, oa_id, access_token, refresh_token, access_expires_at, authorized_by)
                   VALUES (1, %s, %s, '', %s, 'crm-heal')""",
                (data.get("oa_id") or "581594731516060183", at, expires_at),
            )
        conn_h.commit()
        cur_h.close()
        conn_h.close()
        print("[zalo-oa] Đã hồi phục token từ CRM thành công")
        return True
    except Exception as heal_err:
        print(f"[zalo-oa] Heal token từ CRM thất bại: {heal_err}")
        return False


@app.post("/api/v1/zalo-oa/sync", status_code=status.HTTP_202_ACCEPTED)
def zalo_oa_sync(current_user: dict = Depends(require_dispatch_staff)):
    _require_zalo_oa_enabled()
    if not _zalo_configured():
        raise HTTPException(status_code=503, detail="Máy chủ chưa cấu hình ZALO_APP_ID / ZALO_APP_SECRET")
    status_now = _zalo_status_payload()
    if status_now["connected"]:
        # Hàng token còn trong DB nhưng có thể đã chết phía Zalo (access token
        # hết hạn sớm / bị thu hồi). Kiểm tra thật với Zalo trước khi đồng bộ.
        try:
            _zalo_get("/v2.0/oa/getoa", {}, _zalo_access_token())
        except ZaloRateLimited as rate_err:
            raise HTTPException(status_code=503, detail=f"Zalo OA đang giới hạn số lần gọi API ({rate_err}). Vui lòng đợi 2-3 phút rồi bấm Đồng bộ lại.")
        except ZaloAuthRequired:
            if not _zalo_try_heal_from_crm():
                # Xoá hàng token chết để trạng thái connected=false;
                # ứng dụng sẽ tự mở trang cấp quyền khi nhận lỗi 409.
                conn_d = get_db()
                cur_d = conn_d.cursor()
                cur_d.execute("DELETE FROM zalo_oa_tokens WHERE id = 1")
                conn_d.commit()
                cur_d.close()
                conn_d.close()
                raise HTTPException(status_code=409, detail="Zalo OA chưa được cấp quyền")
    else:
        # Chưa có token trong DB: thử mượn token sống từ CRM (cùng app Zalo)
        # để tự hồi phục; không được thì yêu cầu cấp quyền lại.
        if not _zalo_try_heal_from_crm():
            raise HTTPException(status_code=409, detail="Zalo OA chưa được cấp quyền")
    with _zalo_lock:
        if _zalo_sync.get("running"):
            return {"message": "Đang đồng bộ", "sync": dict(_zalo_sync)}
        _zalo_sync.clear()
        _zalo_sync.update({"running": True, "total": 0, "processed": 0, "created": 0, "updated": 0, "linked": 0,
                           "skipped": 0, "failed": 0, "error": None, "needs_auth": False,
                           "started_at": datetime.now(timezone.utc).isoformat(),
                           "started_by": current_user["username"]})
        snapshot = dict(_zalo_sync)
    threading.Thread(target=_zalo_run_sync, args=(current_user["username"],), daemon=True).start()
    return {"message": "Đã bắt đầu đồng bộ", "sync": snapshot}


@app.post("/api/v1/zalo-oa/internal/token")
def zalo_oa_internal_token(request: Request, payload: dict = Body(...)):
    """Chia se token OA con han cho cac he thong noi bo cung app (CRM...).

    Bao mat: bat buoc header x-share-secret khop ZALO_APP_SECRET,
    va app_id trong payload (neu co) phai trung ZALO_APP_ID.
    """
    secret = os.getenv("ZALO_APP_SECRET", "")
    if not secret or request.headers.get("x-share-secret") != secret:
        raise HTTPException(status_code=403, detail="Sai shared secret")
    app_id = str(payload.get("app_id") or "").strip()
    if app_id and app_id != ZALO_APP_ID:
        raise HTTPException(status_code=403, detail="App khong khop")
    try:
        token = _zalo_access_token()
    except Exception as e:
        raise HTTPException(status_code=502, detail=f"Khong lay duoc token Zalo: {e}")
    conn = get_db()
    cur = conn.cursor()
    try:
        row = _zalo_token_row(cur)
        refresh = (row.get("refresh_token") if row else "") or ""
    finally:
        cur.close()
        conn.close()
    return {
        "access_token": token,
        "refresh_token": refresh,
        "expires_in": 90000,
        "oa_id": ZALO_APP_ID,
    }


@app.get("/api/v1/zalo-oa/groups")
def zalo_oa_groups(current_user: dict = Depends(require_dispatch_staff)):
    """Danh sách nhóm (tag) phân loại người quan tâm của Zalo OA.

    Luôn gọi Zalo để lấy danh sách mới nhất rồi ghi đè vào bảng zalo_oa_groups;
    khi Zalo lỗi (mất quyền, nghẽn mạng) trả về bản cache gần nhất kèm cảnh báo.
    """
    _require_zalo_oa_enabled()
    if not _zalo_configured():
        raise HTTPException(status_code=503, detail="Máy chủ chưa cấu hình ZALO_APP_ID / ZALO_APP_SECRET")
    conn = get_db()
    cur = conn.cursor()

    def cached_rows():
        cur.execute("SELECT tag_id, name FROM zalo_oa_groups ORDER BY name ASC")
        return [{"tag_id": r["tag_id"], "name": r["name"]} for r in cur.fetchall()]

    try:
        try:
            token = _zalo_access_token()
        except ZaloAuthRequired as e:
            rows = cached_rows()
            if rows:
                return {"groups": rows, "cached": True, "warning": f"Không lấy được danh sách mới từ Zalo: {e}"}
            raise HTTPException(status_code=409, detail=str(e))
        try:
            groups = _zalo_fetch_groups(token)
        except ZaloAuthRequired as e:
            rows = cached_rows()
            if rows:
                return {"groups": rows, "cached": True, "warning": f"Cần cấp quyền Zalo OA lại: {e}"}
            raise HTTPException(status_code=409, detail=f"Cần cấp quyền Zalo OA lại: {e}")
        except Exception as e:
            msg = str(e)
            # Zalo trả lỗi 404 "empty or invalid API" khi ứng dụng chưa được cấp quyền API Tag
            if "404" in msg and ("empty or invalid API" in msg or "empty api" in msg):
                raise HTTPException(
                    status_code=424,
                    detail=(
                        "Zalo chưa cấp quyền API danh sách nhóm (Tag) cho ứng dụng này. "
                        "Vui lòng kiểm tra: (1) OA đã bật tính năng Quản lý người quan tâm (Tag), "
                        "(2) trong Zalo Developer Console đã thêm quyền 'Quản lý người quan tâm' cho sản phẩm Official Account, "
                        "(3) tài khoản OA là loại Verified. Sau khi cấp quyền, bấm lấy nhóm lại."
                    ),
                )
            rows = cached_rows()
            if rows:
                return {"groups": rows, "cached": True, "warning": f"Không lấy được danh sách mới từ Zalo: {e}"}
            raise HTTPException(status_code=502, detail=f"Không lấy được danh sách nhóm từ Zalo: {e}")
        # Ghi đè cache: thêm/cập nhật nhóm mới, xóa nhóm đã bị gỡ trên Zalo
        for g in groups:
            cur.execute(
                """INSERT INTO zalo_oa_groups (tag_id, name, synced_at) VALUES (%s, %s, CURRENT_TIMESTAMP)
                   ON CONFLICT (tag_id) DO UPDATE SET name = EXCLUDED.name, synced_at = CURRENT_TIMESTAMP""",
                (g["tag_id"], g["name"]),
            )
        if groups:
            cur.execute("DELETE FROM zalo_oa_groups WHERE tag_id <> ALL(%s)", ([g["tag_id"] for g in groups],))
        else:
            cur.execute("DELETE FROM zalo_oa_groups")
        conn.commit()
        return {"groups": groups, "cached": False}
    except HTTPException:
        conn.rollback()
        raise
    finally:
        cur.close()
        conn.close()


# --- Zalo OA: Nhóm chat GMF (học group_id + theo dõi toàn bộ tin nhắn nhóm qua webhook) ---
_ZALO_GROUP_WEBHOOK_EVENTS = (
    "user_send_group_chat",
    "user_send_group_text",
    "user_send_group_image",
    "user_send_group_video",
    "user_send_group_audio",
    "user_send_group_file",
    "user_send_group_sticker",
    "user_send_group_gif",
    "user_send_group_location",
    "user_send_group_link",
    "user_send_group_business_card",
    "oa_send_group_chat",
    "oa_send_group_text",
    "oa_send_group_image",
    "oa_send_group_video",
    "oa_send_group_audio",
    "oa_send_group_file",
    "oa_send_group_sticker",
    "oa_send_group_gif",
    "oa_send_group_list",
    "user_join_group",
    "user_leave_group",
    "oa_join_group",
    "oa_leave_group",
    "add_user_to_group",
    "remove_user_from_group",
    "change_group_name",
    "group_chat",
)

_ZALO_GROUP_SYSTEM_EVENTS = {
    "user_join_group": "Thành viên tham gia nhóm",
    "user_leave_group": "Thành viên rời khỏi nhóm",
    "oa_join_group": "Zalo OA đã tham gia nhóm",
    "oa_leave_group": "Zalo OA đã rời khỏi nhóm",
    "add_user_to_group": "Đã thêm thành viên vào nhóm",
    "remove_user_from_group": "Đã xóa thành viên khỏi nhóm",
    "change_group_name": "Đã đổi tên nhóm",
}


def _is_zalo_group_event(event_name: str) -> bool:
    ev = (event_name or "").strip().lower()
    if not ev:
        return False
    return ev in _ZALO_GROUP_WEBHOOK_EVENTS or ("group" in ev)


def _parse_zalo_webhook_timestamp(raw_ts) -> datetime:
    if isinstance(raw_ts, datetime):
        return _coerce_datetime_to_vn(raw_ts) or datetime.now(VN_TIMEZONE)
    if raw_ts is not None:
        raw_str = str(raw_ts).strip()
        if raw_str:
            try:
                num = float(raw_str)
                if num > 10**11:
                    num = num / 1000.0
                if num > 0:
                    return datetime.fromtimestamp(num, tz=timezone.utc).astimezone(VN_TIMEZONE)
            except (TypeError, ValueError, OverflowError, OSError):
                parsed = _coerce_datetime_to_vn(raw_str)
                if parsed is not None:
                    return parsed
    return datetime.now(VN_TIMEZONE)


def _normalize_zalo_group_attachments(raw_attachments) -> list:
    if not isinstance(raw_attachments, list):
        return []
    out = []
    for item in raw_attachments:
        if not isinstance(item, dict):
            continue
        payload_obj = item.get("payload") if isinstance(item.get("payload"), dict) else {}
        coords = payload_obj.get("coordinates") if isinstance(payload_obj.get("coordinates"), dict) else {}
        att_type = str(item.get("type") or payload_obj.get("type") or "other").strip().lower()
        if att_type == "photo":
            att_type = "image"
        url = str(
            payload_obj.get("url")
            or payload_obj.get("href")
            or item.get("url")
            or item.get("href")
            or ""
        ).strip()
        thumbnail = str(
            payload_obj.get("thumbnail")
            or payload_obj.get("thumb")
            or item.get("thumbnail")
            or item.get("thumb")
            or (url if att_type in ("image", "sticker", "gif") else "")
        ).strip()
        name = str(
            payload_obj.get("name")
            or payload_obj.get("title")
            or item.get("name")
            or item.get("title")
            or ""
        ).strip()
        description = str(
            payload_obj.get("description")
            or item.get("description")
            or ""
        ).strip()
        size_val = payload_obj.get("size") if payload_obj.get("size") is not None else item.get("size")
        lat = coords.get("latitude") if coords.get("latitude") is not None else payload_obj.get("latitude")
        lng = coords.get("longitude") if coords.get("longitude") is not None else payload_obj.get("longitude")
        norm = {"type": att_type}
        if url:
            norm["url"] = url
        if thumbnail:
            norm["thumbnail"] = thumbnail
        if name:
            norm["name"] = name
        if description:
            norm["description"] = description
        if size_val is not None and str(size_val).strip() != "":
            norm["size"] = str(size_val).strip()
        if lat is not None and lng is not None:
            norm["lat"] = lat
            norm["lng"] = lng
        out.append(norm)
    return out


def _format_zalo_message_preview(
    msg_type: Optional[str],
    text_content: Optional[str],
    attachments: Optional[list] = None,
) -> str:
    text = " ".join((text_content or "").split()).strip()
    if text:
        return text[:160]
    mtype = (msg_type or "").strip().lower()
    atts = attachments if isinstance(attachments, list) else []
    first_att = atts[0] if atts and isinstance(atts[0], dict) else {}
    if mtype in ("image", "photo"):
        return "[Hình ảnh]"
    if mtype == "file":
        fname = str(first_att.get("name") or "").strip()
        return f"[Tệp tin: {fname}]" if fname else "[Tệp tin]"
    if mtype == "video":
        return "[Video]"
    if mtype == "audio":
        return "[Tin nhắn thoại]"
    if mtype == "sticker":
        return "[Sticker]"
    if mtype == "gif":
        return "[Ảnh GIF]"
    if mtype == "location":
        return "[Vị trí]"
    if mtype == "link":
        return "[Liên kết]"
    if mtype == "system":
        return "[Thông báo nhóm]"
    return "[Tin nhắn]"


def _extract_zalo_group_message_from_webhook(payload: dict) -> Optional[dict]:
    """Trích xuất chuẩn hóa thông tin tin nhắn nhóm từ webhook Zalo OA GMF."""
    if not isinstance(payload, dict):
        return None
    event = str(payload.get("event_name") or payload.get("event") or "").strip()
    m = payload.get("message") if isinstance(payload.get("message"), dict) else {}
    sender = payload.get("sender") if isinstance(payload.get("sender"), dict) else {}
    recipient = payload.get("recipient") if isinstance(payload.get("recipient"), dict) else {}

    gid = str(
        recipient.get("id")
        or m.get("chat_id")
        or m.get("group_id")
        or m.get("chatid")
        or payload.get("group_id")
        or payload.get("chat_id")
        or ""
    ).strip()
    if not gid or not _is_zalo_group_event(event):
        return None

    ev_lower = event.lower()
    oa_id = str(payload.get("oa_id") or "").strip()
    sender_id = str(
        sender.get("id")
        or payload.get("from_id")
        or payload.get("user_id")
        or ""
    ).strip()

    if ev_lower in _ZALO_GROUP_SYSTEM_EVENTS:
        direction = "system"
    elif ev_lower.startswith("oa_send_") or str(payload.get("src") or "") == "0" or (oa_id and sender_id == oa_id):
        direction = "outgoing"
    else:
        direction = "incoming"

    gname = str(
        m.get("title")
        or m.get("group_name")
        or m.get("topic")
        or m.get("thread_name")
        or m.get("name")
        or m.get("chat_name")
        or payload.get("group_name")
        or payload.get("title")
        or payload.get("thread_name")
        or ""
    ).strip()

    sender_name = str(
        sender.get("display_name")
        or sender.get("name")
        or payload.get("from_display_name")
        or payload.get("sender_name")
        or ""
    ).strip()
    if not sender_name and direction == "outgoing":
        sender_name = "Zalo OA Sao Mai"

    sender_avatar = str(
        sender.get("avatar")
        or payload.get("from_avatar")
        or ""
    ).strip()

    zalo_msg_id = str(
        m.get("msg_id")
        or m.get("message_id")
        or payload.get("msg_id")
        or payload.get("message_id")
        or ""
    ).strip()
    quote_msg_id = str(m.get("quote_msg_id") or payload.get("quote_msg_id") or "").strip() or None

    attachments = _normalize_zalo_group_attachments(m.get("attachments"))
    # Một số payload có ảnh/link đặt trực tiếp ở mức message thay vì mảng attachments
    if not attachments and (m.get("url") or m.get("thumb") or m.get("thumbnail")):
        direct_type = "image" if "image" in ev_lower or "photo" in ev_lower else (
            "file" if "file" in ev_lower else (
                "video" if "video" in ev_lower else (
                    "audio" if "audio" in ev_lower else (
                        "sticker" if "sticker" in ev_lower else (
                            "gif" if "gif" in ev_lower else "link"
                        )
                    )
                )
            )
        )
        attachments = _normalize_zalo_group_attachments([{
            "type": direct_type,
            "url": m.get("url") or "",
            "thumbnail": m.get("thumb") or m.get("thumbnail") or "",
            "description": m.get("description") or "",
            "name": m.get("file_name") or "",
        }])

    text_content = str(
        m.get("text")
        or m.get("message")
        or payload.get("text")
        or ""
    ).strip()
    if not text_content and attachments:
        first_desc = str(attachments[0].get("description") or "").strip()
        if first_desc:
            text_content = first_desc
    if not text_content and ev_lower in _ZALO_GROUP_SYSTEM_EVENTS:
        text_content = _ZALO_GROUP_SYSTEM_EVENTS[ev_lower]

    msg_type = "text"
    if ev_lower in _ZALO_GROUP_SYSTEM_EVENTS:
        msg_type = "system"
    elif "image" in ev_lower or "photo" in ev_lower:
        msg_type = "image"
    elif "file" in ev_lower:
        msg_type = "file"
    elif "video" in ev_lower:
        msg_type = "video"
    elif "audio" in ev_lower:
        msg_type = "audio"
    elif "sticker" in ev_lower:
        msg_type = "sticker"
    elif "gif" in ev_lower:
        msg_type = "gif"
    elif "location" in ev_lower:
        msg_type = "location"
    elif "link" in ev_lower:
        msg_type = "link"
    elif attachments:
        msg_type = attachments[0].get("type") or "other"
    elif not text_content:
        msg_type = "other"

    sent_at = _parse_zalo_webhook_timestamp(
        payload.get("timestamp") or m.get("timestamp") or payload.get("time") or m.get("time")
    )

    return {
        "group_id": gid[:64],
        "group_name": gname[:255],
        "zalo_msg_id": zalo_msg_id[:128] or None,
        "event_name": event[:64],
        "direction": direction,
        "sender_id": sender_id[:64] or None,
        "sender_name": sender_name[:255] or None,
        "sender_avatar": sender_avatar or None,
        "msg_type": msg_type[:32],
        "text_content": text_content or None,
        "attachments": attachments,
        "quote_msg_id": quote_msg_id[:128] if quote_msg_id else None,
        "sent_at": sent_at,
        "raw_payload": payload,
    }


def _upsert_chat_group_member(gid: str, uid: str, *, fallback_name: str = "") -> str:
    """Học thành viên nhóm hội thoại: lưu sender của event nhóm kèm tên hiển thị.

    Ưu tiên tên khách hàng trong DB (đã đồng bộ Zalo), nếu chưa có thì gọi API
    user/detail của Zalo lấy display_name. Lỗi Zalo không làm vỡ webhook.
    Trả về display_name đã xác định được (hoặc chuỗi rỗng).
    """
    if not gid or not uid:
        return (fallback_name or "").strip()
    conn = get_db()
    cur = conn.cursor()
    resolved_name = (fallback_name or "").strip()
    try:
        cur.execute(
            "SELECT display_name FROM zalo_oa_chat_group_members WHERE group_id=%s AND zalo_user_id=%s",
            (gid, uid),
        )
        existing = cur.fetchone()
        if existing:
            cur_name = (existing.get("display_name") or "").strip()
            final_name = cur_name or resolved_name
            cur.execute(
                "UPDATE zalo_oa_chat_group_members "
                "SET display_name = COALESCE(NULLIF(TRIM(display_name), ''), %s), updated_at = CURRENT_TIMESTAMP "
                "WHERE group_id=%s AND zalo_user_id=%s",
                (final_name, gid, uid),
            )
            conn.commit()
            return final_name
        name = resolved_name
        if not name:
            try:
                cur.execute("SELECT name FROM customers WHERE zalo_user_id=%s AND zalo_user_id <> '' LIMIT 1", (uid,))
                c = cur.fetchone()
                if c and c["name"]:
                    name = str(c["name"]).strip()
            except Exception:
                conn.rollback()
        if not name:
            try:
                tok = _zalo_access_token()
                d = _zalo_get("/v3.0/oa/user/detail", {"user_id": uid}, tok)
                name = str(d.get("display_name") or d.get("name") or "").strip()
            except Exception:
                name = ""
        cur.execute(
            """INSERT INTO zalo_oa_chat_group_members (group_id, zalo_user_id, display_name)
               VALUES (%s, %s, %s)
               ON CONFLICT (group_id, zalo_user_id)
               DO UPDATE SET
                 display_name = COALESCE(NULLIF(TRIM(EXCLUDED.display_name), ''), zalo_oa_chat_group_members.display_name),
                 updated_at = CURRENT_TIMESTAMP""",
            (gid, uid, name),
        )
        conn.commit()
        return name
    except Exception:
        try:
            conn.rollback()
        except Exception:
            pass
        return resolved_name
    finally:
        cur.close()
        conn.close()


def _save_zalo_group_message(
    *,
    group_id: str,
    event_name: str,
    direction: str = "incoming",
    zalo_msg_id: Optional[str] = None,
    sender_id: Optional[str] = None,
    sender_name: Optional[str] = None,
    sender_avatar: Optional[str] = None,
    msg_type: str = "text",
    text_content: Optional[str] = None,
    attachments: Optional[list] = None,
    quote_msg_id: Optional[str] = None,
    sent_at: Optional[datetime] = None,
    raw_payload: Optional[dict] = None,
    allow_auto_order: bool = False,
) -> Optional[int]:
    """Lưu tin nhắn nhóm Zalo OA vào CSDL, tự động chống trùng theo (group_id, zalo_msg_id)."""
    gid = (group_id or "").strip()[:64]
    if not gid:
        return None
    clean_msg_id = (zalo_msg_id or "").strip()[:128] or None
    atts_json = json.dumps(attachments if isinstance(attachments, list) else [], ensure_ascii=False)
    raw_json = json.dumps(raw_payload, ensure_ascii=False) if isinstance(raw_payload, dict) else None
    sent_dt = _coerce_datetime_to_vn(sent_at) or datetime.now(VN_TIMEZONE)

    conn = get_db()
    cur = conn.cursor()
    try:
        if clean_msg_id:
            cur.execute(
                """INSERT INTO zalo_oa_group_messages (
                       group_id, zalo_msg_id, event_name, direction,
                       sender_id, sender_name, sender_avatar,
                       msg_type, text_content, attachments,
                       quote_msg_id, sent_at, received_at, raw_payload
                   )
                   VALUES (
                       %s, %s, %s, %s,
                       %s, %s, %s,
                       %s, %s, %s::jsonb,
                       %s, %s, CURRENT_TIMESTAMP, %s::jsonb
                   )
                   ON CONFLICT (group_id, zalo_msg_id)
                   WHERE zalo_msg_id IS NOT NULL AND TRIM(zalo_msg_id) <> ''
                   DO UPDATE SET
                       sender_name = COALESCE(NULLIF(TRIM(EXCLUDED.sender_name), ''), zalo_oa_group_messages.sender_name),
                       sender_avatar = COALESCE(NULLIF(TRIM(EXCLUDED.sender_avatar), ''), zalo_oa_group_messages.sender_avatar),
                       text_content = COALESCE(NULLIF(TRIM(EXCLUDED.text_content), ''), zalo_oa_group_messages.text_content),
                       attachments = CASE
                           WHEN jsonb_array_length(COALESCE(EXCLUDED.attachments, '[]'::jsonb)) > 0
                           THEN EXCLUDED.attachments
                           ELSE zalo_oa_group_messages.attachments
                       END,
                       raw_payload = COALESCE(EXCLUDED.raw_payload, zalo_oa_group_messages.raw_payload)
                   RETURNING id""",
                (
                    gid,
                    clean_msg_id,
                    (event_name or "group_message")[:64],
                    (direction or "incoming")[:16],
                    (sender_id or "").strip()[:64] or None,
                    (sender_name or "").strip()[:255] or None,
                    (sender_avatar or "").strip() or None,
                    (msg_type or "text")[:32],
                    text_content,
                    atts_json,
                    (quote_msg_id or "").strip()[:128] or None,
                    sent_dt,
                    raw_json,
                ),
            )
        else:
            cur.execute(
                """INSERT INTO zalo_oa_group_messages (
                       group_id, zalo_msg_id, event_name, direction,
                       sender_id, sender_name, sender_avatar,
                       msg_type, text_content, attachments,
                       quote_msg_id, sent_at, received_at, raw_payload
                   )
                   VALUES (
                       %s, NULL, %s, %s,
                       %s, %s, %s,
                       %s, %s, %s::jsonb,
                       %s, %s, CURRENT_TIMESTAMP, %s::jsonb
                   )
                   RETURNING id""",
                (
                    gid,
                    (event_name or "group_message")[:64],
                    (direction or "incoming")[:16],
                    (sender_id or "").strip()[:64] or None,
                    (sender_name or "").strip()[:255] or None,
                    (sender_avatar or "").strip() or None,
                    (msg_type or "text")[:32],
                    text_content,
                    atts_json,
                    (quote_msg_id or "").strip()[:128] or None,
                    sent_dt,
                    raw_json,
                ),
            )
        row = cur.fetchone()
        conn.commit()
        saved_id = int(row["id"]) if row and row.get("id") is not None else None
    except Exception as e:
        try:
            conn.rollback()
        except Exception:
            pass
        print(f"[zalo_oa_monitor] Không lưu được tin nhắn nhóm {gid}: {e}")
        return None
    finally:
        cur.close()
        conn.close()

    today_vn = datetime.now(VN_TIMEZONE).date()
    if (
        allow_auto_order
        and saved_id
        and (direction or "incoming").strip().lower() == "incoming"
        and (text_content or "").strip()
        and sent_dt.date() == today_vn
    ):
        try:
            def _notify_auto_orders(created_list):
                for created_ord in created_list:
                    _emit_event(
                        "order_created",
                        {
                            "id": created_ord.get("id"),
                            "order_code": created_ord.get("order_code"),
                            "status": created_ord.get("status") or "waiting",
                            "source": "zalo_oa_auto",
                        },
                    )
            ingest_zalo_message_for_order_request(
                get_db,
                saved_id,
                auto_create_orders=True,
                on_orders_created=_notify_auto_orders,
                today_vn=today_vn,
            )
        except Exception as e:
            print(f"[zalo_oa_monitor] Bóc tách yêu cầu đặt hàng bỏ qua (#{saved_id}): {e}")
    return saved_id


def _serialize_zalo_group_message_row(row: dict) -> dict:
    sent_vn = _coerce_datetime_to_vn(row.get("sent_at") or row.get("received_at"))
    atts = row.get("attachments")
    if isinstance(atts, str):
        try:
            atts = json.loads(atts)
        except Exception:
            atts = []
    if not isinstance(atts, list):
        atts = []
    direction = (row.get("direction") or "incoming").strip()
    sender_name = (row.get("sender_name") or row.get("member_display_name") or "").strip()
    if not sender_name:
        if direction == "outgoing":
            sender_name = "Zalo OA Sao Mai"
        elif direction == "system":
            sender_name = "Hệ thống nhóm"
        else:
            sender_name = (row.get("sender_id") or "Thành viên").strip()
    msg_type = (row.get("msg_type") or "text").strip()
    text_content = row.get("text_content") or ""
    slip_checked_vn = _coerce_datetime_to_vn(row.get("slip_checked_at"))
    return {
        "id": row.get("id"),
        "group_id": row.get("group_id"),
        "zalo_msg_id": row.get("zalo_msg_id"),
        "event_name": row.get("event_name") or "",
        "direction": direction,
        "sender_id": row.get("sender_id") or "",
        "sender_name": sender_name,
        "sender_avatar": row.get("sender_avatar") or "",
        "msg_type": msg_type,
        "text_content": text_content,
        "preview": _format_zalo_message_preview(msg_type, text_content, atts),
        "attachments": atts,
        "quote_msg_id": row.get("quote_msg_id"),
        "sent_at": sent_vn.isoformat() if sent_vn else None,
        "sent_at_vn": sent_vn.strftime("%H:%M %d/%m/%Y") if sent_vn else "",
        "slip_check_status": row.get("slip_check_status"),
        "slip_check_order_id": row.get("slip_check_order_id"),
        "slip_check_order_code": row.get("slip_check_order_code"),
        "slip_check_summary": row.get("slip_check_summary"),
        "slip_checked_at": slip_checked_vn.isoformat() if slip_checked_vn else None,
        "slip_checked_at_vn": slip_checked_vn.strftime("%H:%M %d/%m/%Y") if slip_checked_vn else "",
    }


@app.get("/api/v1/zalo-oa/webhook")
def zalo_oa_webhook_verify(request: Request):
    """Zalo kiểm tra URL webhook khi cấu hình: trả challenge nếu có, luôn 200."""
    challenge = (
        request.query_params.get("hub.challenge")
        or request.query_params.get("hub_challenge")
        or request.query_params.get("challenge")
        or request.query_params.get("verify_token")
        or ""
    )
    if challenge:
        return PlainTextResponse(challenge)
    return {"status": "webhook-ready"}


@app.post("/api/v1/zalo-oa/webhook-verify")
async def zalo_oa_webhook_verify_post(request: Request):
    """Zalo một số loại gửi POST để xác thực: echo lại challenge trong query hoặc body."""
    challenge = (
        request.query_params.get("hub.challenge")
        or request.query_params.get("hub_challenge")
        or request.query_params.get("challenge")
        or ""
    )
    if not challenge:
        try:
            data = await request.json()
            if isinstance(data, dict):
                challenge = str(data.get("challenge") or data.get("hub_challenge") or data.get("hub.challenge") or "")
        except Exception:
            challenge = ""
    if challenge:
        return PlainTextResponse(challenge)
    return {"status": "webhook-ready"}


@app.post("/api/v1/zalo-oa/webhook")
def zalo_oa_webhook(payload: dict = Body(default={})):
    """Nhận sự kiện Zalo đẩy về để học group_id và lưu toàn bộ tin nhắn nhóm Zalo OA theo thời gian thực.

    Cấu hình tại Zalo Developer Console -> Ứng dụng -> Cấu hình -> Webhook
    (High-level webhook), URL: https://saomai-api.type.vn/api/v1/zalo-oa/webhook
    """
    event = str(payload.get("event_name") or payload.get("event") or "").strip()
    extracted = _extract_zalo_group_message_from_webhook(payload)
    if not extracted:
        return {"received": True, "event": event, "group_id": None}

    gid = extracted["group_id"]
    gname = extracted.get("group_name") or ""

    def upsert_group(group_id_val, name_val, gtype_val, members_val):
        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute(
                """INSERT INTO zalo_oa_chat_groups (group_id, name, type, member_count, updated_at)
                   VALUES (%s, %s, %s, %s, CURRENT_TIMESTAMP)
                   ON CONFLICT (group_id) DO UPDATE SET
                     name = COALESCE(NULLIF(TRIM(EXCLUDED.name), ''), zalo_oa_chat_groups.name),
                     member_count = COALESCE(EXCLUDED.member_count, zalo_oa_chat_groups.member_count),
                     updated_at = CURRENT_TIMESTAMP""",
                (group_id_val, name_val, gtype_val, members_val),
            )
            conn.commit()
        finally:
            cur.close()
            conn.close()

    try:
        upsert_group(gid, gname, "group", None)
    except Exception as e:
        print(f"[zalo_oa_webhook] Không upsert được nhóm {gid}: {e}")

    sender_id = extracted.get("sender_id") or ""
    sender_name = extracted.get("sender_name") or ""
    if sender_id and extracted.get("direction") != "outgoing":
        try:
            resolved = _upsert_chat_group_member(gid, sender_id, fallback_name=sender_name)
            if resolved:
                sender_name = resolved
        except Exception:
            pass

    saved_msg_id = _save_zalo_group_message(
        group_id=gid,
        event_name=extracted["event_name"],
        direction=extracted["direction"],
        zalo_msg_id=extracted.get("zalo_msg_id"),
        sender_id=sender_id or None,
        sender_name=sender_name or None,
        sender_avatar=extracted.get("sender_avatar"),
        msg_type=extracted["msg_type"],
        text_content=extracted.get("text_content"),
        attachments=extracted.get("attachments"),
        quote_msg_id=extracted.get("quote_msg_id"),
        sent_at=extracted.get("sent_at"),
        raw_payload=extracted.get("raw_payload"),
        allow_auto_order=True,
    )
    slip_verify_dispatched = False
    if (
        saved_msg_id
        and extracted.get("direction") == "incoming"
        and _zalo_message_has_image_attachment(
            extracted.get("msg_type"), extracted.get("attachments")
        )
    ):
        _dispatch_zalo_group_slip_verify_background(saved_msg_id)
        slip_verify_dispatched = True
    return {
        "received": True,
        "event": event,
        "group_id": gid,
        "saved_message_id": saved_msg_id,
        "slip_verify_dispatched": slip_verify_dispatched,
    }


def _zalo_query_saved_chat_groups(cur) -> list:
    """Đọc danh sách nhóm Zalo OA đã lưu trong CSDL kèm số khách hàng gắn và thống kê tin nhắn nhóm."""
    cur.execute(
        """SELECT group_id, name, type, member_count, avatar, group_link, description, status, updated_at
           FROM zalo_oa_chat_groups
           ORDER BY CASE WHEN COALESCE(TRIM(name), '') = '' THEN 1 ELSE 0 END ASC,
                    LOWER(COALESCE(NULLIF(TRIM(name), ''), group_id)) ASC"""
    )
    rows = [dict(r) for r in cur.fetchall()]
    cust_map = {}
    try:
        cur.execute(
            """SELECT zalo_group_id, id, code, name
               FROM customers
               WHERE is_active = TRUE
                 AND COALESCE(source, 'manual') <> 'zalo_oa'
                 AND zalo_group_id IS NOT NULL
                 AND TRIM(zalo_group_id) <> ''
               ORDER BY name ASC"""
        )
        for c in cur.fetchall():
            gid = (c["zalo_group_id"] or "").strip()
            cust_map.setdefault(gid, []).append({
                "id": c["id"],
                "code": c["code"],
                "name": c["name"],
            })
    except Exception:
        pass

    msg_count_map = {}
    last_msg_map = {}
    try:
        cur.execute(
            """SELECT group_id, COUNT(*) AS cnt
               FROM zalo_oa_group_messages
               GROUP BY group_id"""
        )
        for mc in cur.fetchall():
            msg_count_map[(mc["group_id"] or "").strip()] = int(mc.get("cnt") or 0)

        cur.execute(
            """SELECT DISTINCT ON (m.group_id)
                      m.group_id, m.sender_id, m.sender_name, m.direction,
                      m.msg_type, m.text_content, m.attachments, m.sent_at,
                      gm.display_name AS member_display_name
               FROM zalo_oa_group_messages m
               LEFT JOIN zalo_oa_chat_group_members gm
                      ON gm.group_id = m.group_id AND gm.zalo_user_id = m.sender_id
               ORDER BY m.group_id, m.sent_at DESC, m.id DESC"""
        )
        for lm in cur.fetchall():
            lm_dict = dict(lm)
            gid_k = (lm_dict.get("group_id") or "").strip()
            if gid_k:
                last_msg_map[gid_k] = _serialize_zalo_group_message_row(lm_dict)
    except Exception:
        pass

    test_gid = (ZALO_OA_TEST_GROUP_ID or "").strip()
    groups = []
    for r in rows:
        gid = r["group_id"]
        linked = cust_map.get(gid, [])
        last_msg = last_msg_map.get(gid)
        groups.append({
            "group_id": gid,
            "name": (r.get("name") or "").strip(),
            "type": r.get("type") or "oa_group",
            "member_count": int(r.get("member_count") or 0),
            "avatar": r.get("avatar") or "",
            "group_link": r.get("group_link") or "",
            "description": r.get("description") or "",
            "status": r.get("status") or "",
            "customer_count": len(linked),
            "customers": linked[:30],
            "updated_at": r["updated_at"].isoformat() if r.get("updated_at") else None,
            "is_test_group": bool(test_gid and gid == test_gid),
            "message_count": msg_count_map.get(gid, 0),
            "last_message_text": last_msg["preview"] if last_msg else "",
            "last_message_type": last_msg["msg_type"] if last_msg else "",
            "last_message_sender": last_msg["sender_name"] if last_msg else "",
            "last_message_direction": last_msg["direction"] if last_msg else "",
            "last_message_at": last_msg["sent_at"] if last_msg else None,
            "last_message_at_vn": last_msg["sent_at_vn"] if last_msg else "",
        })

    # Ghim nhóm test (TEST GỬI ẢNH) lên đầu tiên, kế tiếp là các nhóm có tin nhắn mới nhất, sau đó theo tên A-Z
    def _group_sort_key(g: dict):
        is_test = 0 if g.get("is_test_group") else 1
        last_at = g.get("last_message_at") or ""
        has_msg = 0 if last_at else 1
        # Đảo ngược chuỗi ISO UTC+7 cho thứ tự mới nhất trước bằng tuple 2 bước phía dưới
        name_val = (g.get("name") or "").strip()
        unnamed = 1 if not name_val else 0
        return (is_test, has_msg, unnamed, (name_val or g.get("group_id") or "").lower())

    groups.sort(key=_group_sort_key)
    # Trong nhóm các group có tin nhắn (không tính nhóm test đã ghim đầu), xếp theo last_message_at giảm dần
    pinned = [g for g in groups if g.get("is_test_group")]
    with_msgs = sorted(
        [g for g in groups if not g.get("is_test_group") and g.get("last_message_at")],
        key=lambda g: g.get("last_message_at") or "",
        reverse=True,
    )
    without_msgs = [
        g for g in groups if not g.get("is_test_group") and not g.get("last_message_at")
    ]
    return pinned + with_msgs + without_msgs


@app.get("/api/v1/zalo-oa/chat-groups")
def zalo_oa_chat_groups(current_user: dict = Depends(require_dispatch_staff)):
    """Trả về danh sách nhóm hội thoại Zalo OA đã lưu trên phần mềm kèm thống kê tin nhắn."""
    conn = get_db()
    cur = conn.cursor()
    try:
        tok_row = _zalo_token_row(cur)
        groups = _zalo_query_saved_chat_groups(cur)
        total_messages = sum(int(g.get("message_count") or 0) for g in groups)
        return {
            "connected": bool(tok_row),
            "oa_id": tok_row["oa_id"] if tok_row else None,
            "test_group_id": (ZALO_OA_TEST_GROUP_ID or "").strip() or None,
            "test_group_name": (ZALO_OA_TEST_GROUP_NAME or "").strip() or None,
            "total_messages": total_messages,
            "groups": groups,
        }
    finally:
        cur.close()
        conn.close()


@app.get("/api/v1/zalo-oa/chat-groups/{group_id}/messages")
def zalo_oa_chat_group_messages(
    group_id: str,
    limit: int = Query(50, ge=1, le=200),
    before_id: Optional[int] = Query(None, ge=1),
    after_id: Optional[int] = Query(None, ge=1),
    search: Optional[str] = Query(None, max_length=200),
    current_user: dict = Depends(require_dispatch_staff),
):
    """Lấy danh sách tin nhắn đã ghi nhận của một nhóm Zalo OA theo thứ tự thời gian."""
    gid = (group_id or "").strip()
    if not gid:
        raise HTTPException(status_code=400, detail="Thiếu mã nhóm Zalo OA")
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute(
            """SELECT group_id, name, type, member_count, avatar, group_link, description, status, updated_at
               FROM zalo_oa_chat_groups
               WHERE group_id = %s
               LIMIT 1""",
            (gid,),
        )
        g_row = cur.fetchone()
        customers = []
        try:
            cur.execute(
                """SELECT id, code, name
                   FROM customers
                   WHERE is_active = TRUE
                     AND COALESCE(source, 'manual') <> 'zalo_oa'
                     AND zalo_group_id = %s
                   ORDER BY name ASC
                   LIMIT 30""",
                (gid,),
            )
            customers = [dict(c) for c in cur.fetchall()]
        except Exception:
            pass

        where_parts = ["m.group_id = %s"]
        params: list = [gid]
        search_clean = (search or "").strip()
        if search_clean:
            like = f"%{search_clean}%"
            where_parts.append(
                "(COALESCE(m.text_content, '') ILIKE %s "
                "OR COALESCE(m.sender_name, '') ILIKE %s "
                "OR COALESCE(gm.display_name, '') ILIKE %s "
                "OR COALESCE(m.attachments::text, '') ILIKE %s)"
            )
            params.extend([like, like, like, like])

        cur.execute(
            f"""SELECT COUNT(*) AS cnt
                FROM zalo_oa_group_messages m
                LEFT JOIN zalo_oa_chat_group_members gm
                       ON gm.group_id = m.group_id AND gm.zalo_user_id = m.sender_id
                WHERE {' AND '.join(where_parts)}""",
            tuple(params),
        )
        total = int((cur.fetchone() or {}).get("cnt") or 0)

        query_where = list(where_parts)
        query_params = list(params)
        if before_id is not None:
            query_where.append(
                "(m.sent_at, m.id) < (SELECT b.sent_at, b.id FROM zalo_oa_group_messages b WHERE b.id = %s)"
            )
            query_params.append(before_id)
        if after_id is not None:
            query_where.append(
                "(m.sent_at, m.id) > (SELECT a.sent_at, a.id FROM zalo_oa_group_messages a WHERE a.id = %s)"
            )
            query_params.append(after_id)

        if after_id is not None and before_id is None:
            order_sql = "ORDER BY m.sent_at ASC, m.id ASC"
            fetch_limit = limit
        else:
            order_sql = "ORDER BY m.sent_at DESC, m.id DESC"
            fetch_limit = limit + 1

        cur.execute(
            f"""SELECT m.id, m.group_id, m.zalo_msg_id, m.event_name, m.direction,
                       m.sender_id, m.sender_name, m.sender_avatar,
                       m.msg_type, m.text_content, m.attachments,
                       m.quote_msg_id, m.sent_at, m.received_at,
                       m.slip_check_status, m.slip_check_order_id, m.slip_check_order_code,
                       m.slip_check_summary, m.slip_checked_at,
                       gm.display_name AS member_display_name
                FROM zalo_oa_group_messages m
                LEFT JOIN zalo_oa_chat_group_members gm
                       ON gm.group_id = m.group_id AND gm.zalo_user_id = m.sender_id
                WHERE {' AND '.join(query_where)}
                {order_sql}
                LIMIT %s""",
            tuple(query_params + [fetch_limit]),
        )
        raw_rows = [dict(r) for r in cur.fetchall()]
        has_more = False
        if after_id is None or before_id is not None:
            if len(raw_rows) > limit:
                has_more = True
                raw_rows = raw_rows[:limit]
            raw_rows.reverse()

        messages = [_serialize_zalo_group_message_row(r) for r in raw_rows]
        attach_order_requests_to_messages(cur, messages)
        test_gid = (ZALO_OA_TEST_GROUP_ID or "").strip()
        group_info = {
            "group_id": gid,
            "name": ((g_row or {}).get("name") or "").strip(),
            "member_count": int((g_row or {}).get("member_count") or 0),
            "avatar": (g_row or {}).get("avatar") or "",
            "customers": customers,
            "is_test_group": bool(test_gid and gid == test_gid),
            "message_count": total,
        }
        return {
            "group": group_info,
            "messages": messages,
            "has_more": has_more,
            "total": total,
        }
    finally:
        cur.close()
        conn.close()


class ZaloApiPermissionRequired(Exception):
    """Ứng dụng Zalo chưa đăng ký hoặc chưa được duyệt quyền cho endpoint OpenAPI này (vd mã -212)."""


_ZALO_GROUP_CONVERSATION_PERMISSION_HINT = (
    "Zalo chưa cấp quyền API đọc lịch sử tin nhắn nhóm (/v3.0/oa/group/conversation - mã lỗi -212). "
    "Vui lòng vào Zalo Developer Console (https://developers.zalo.me/) -> Chọn ứng dụng -> "
    "Official Account -> Đăng ký / Xét duyệt quyền 'Quản lý thông tin nhóm / Lấy tin nhắn nhóm (GMF)', "
    "sau đó cấp quyền kết nối lại Zalo OA để lấy access_token mới rồi bấm Đồng bộ tin cũ."
)


def _parse_zalo_conversation_history_item(
    item: dict,
    fallback_group_id: str,
) -> Optional[dict]:
    """Chuẩn hóa 1 phần tử tin nhắn trả về từ GET /v3.0/oa/group/conversation của Zalo OpenAPI v3.0."""
    if not isinstance(item, dict):
        return None
    gid = str(item.get("group_id") or fallback_group_id or "").strip()[:64]
    if not gid:
        return None

    raw_type = str(item.get("type") or "text").strip().lower()
    if raw_type == "photo":
        msg_type = "image"
    elif raw_type == "voice":
        msg_type = "audio"
    elif raw_type in ("text", "image", "file", "video", "audio", "sticker", "gif", "location", "link"):
        msg_type = raw_type
    elif raw_type == "links":
        msg_type = "link"
    elif raw_type:
        msg_type = raw_type[:32]
    else:
        msg_type = "text"

    src_raw = item.get("src")
    is_outgoing = str(src_raw) == "0" or src_raw == 0
    direction = "outgoing" if is_outgoing else "incoming"

    sender_id = str(item.get("from_id") or "").strip()[:64] or None
    sender_name = str(item.get("from_display_name") or "").strip()[:255] or None
    if not sender_name and is_outgoing:
        sender_name = "Zalo OA Sao Mai"
    sender_avatar = str(item.get("from_avatar") or "").strip() or None

    zalo_msg_id = str(item.get("message_id") or item.get("msg_id") or "").strip()[:128] or None
    text_content = str(
        item.get("message")
        or item.get("text")
        or item.get("description")
        or ""
    ).strip()

    attachments = []
    if isinstance(item.get("attachments"), list):
        attachments.extend(_normalize_zalo_group_attachments(item.get("attachments")))
    if isinstance(item.get("links"), list):
        for lk in item.get("links"):
            if isinstance(lk, dict):
                attachments.extend(_normalize_zalo_group_attachments([{
                    "type": "link",
                    "url": lk.get("url") or lk.get("href") or "",
                    "thumbnail": lk.get("thumb") or lk.get("thumbnail") or "",
                    "name": lk.get("title") or lk.get("name") or "",
                    "description": lk.get("description") or "",
                }]))
    if not attachments:
        url = str(item.get("url") or "").strip()
        thumb = str(item.get("thumb") or item.get("thumbnail") or "").strip()
        fname = str(item.get("file_name") or item.get("name") or "").strip()
        size = item.get("size")
        loc = item.get("location") if isinstance(item.get("location"), dict) else {}
        lat = loc.get("latitude") if loc.get("latitude") is not None else item.get("latitude")
        lng = loc.get("longitude") if loc.get("longitude") is not None else item.get("longitude")
        if url or thumb or fname or (lat is not None and lng is not None):
            att_type = msg_type if msg_type != "text" else ("image" if thumb else "link")
            attachments = _normalize_zalo_group_attachments([{
                "type": att_type,
                "url": url,
                "thumbnail": thumb,
                "name": fname,
                "size": size,
                "description": item.get("description") or "",
                "latitude": lat,
                "longitude": lng,
            }])

    sent_at = _parse_zalo_webhook_timestamp(item.get("time") or item.get("timestamp"))
    event_name = f"{'oa' if is_outgoing else 'user'}_history_group_{msg_type}"[:64]

    return {
        "group_id": gid,
        "zalo_msg_id": zalo_msg_id,
        "event_name": event_name,
        "direction": direction,
        "sender_id": sender_id,
        "sender_name": sender_name,
        "sender_avatar": sender_avatar,
        "msg_type": msg_type,
        "text_content": text_content or None,
        "attachments": attachments,
        "quote_msg_id": str(item.get("quote_msg_id") or "").strip()[:128] or None,
        "sent_at": sent_at,
        "raw_payload": item,
    }


def _zalo_fetch_group_conversation_history(
    token: str,
    group_id: str,
    *,
    max_messages: int = 200,
    batch_size: int = 10,
) -> list:
    """Kéo lịch sử tin nhắn nhóm chat GMF từ Zalo OpenAPI GET /v3.0/oa/group/conversation."""
    gid = (group_id or "").strip()
    if not gid:
        return []
    safe_batch = max(1, min(int(batch_size or 10), 10))
    safe_max = max(1, min(int(max_messages or 200), 1000))
    headers = {
        "access_token": token,
        "appsecret_proof": _zalo_appsecret_proof(token),
    }

    collected = []
    seen_ids = set()
    offset = 0
    max_pages = (safe_max // safe_batch) + 5

    def _call_page(req_offset: int) -> dict:
        last_payload = None
        last_exc = None
        transient_retries = 0
        for attempt in range(_ZALO_RATE_MAX_RETRIES + 1):
            try:
                res = requests.get(
                    f"{ZALO_OPENAPI_BASE}/v3.0/oa/group/conversation",
                    headers=headers,
                    params={
                        "group_id": gid,
                        "offset": req_offset,
                        "count": safe_batch,
                    },
                    timeout=20,
                )
                last_payload = res.json()
                last_exc = None
            except Exception as e:
                last_exc = e
                if transient_retries < 2:
                    transient_retries += 1
                    time.sleep(0.5 * transient_retries)
                    continue
                raise RuntimeError(f"Không kết nối được Zalo OpenAPI: {e}")

            err_code = int((last_payload or {}).get("error") or 0)
            if err_code == -32 and attempt < _ZALO_RATE_MAX_RETRIES:
                time.sleep(_ZALO_RATE_WAIT)
                continue
            break
        if last_exc is not None:
            raise RuntimeError(f"Không kết nối được Zalo OpenAPI: {last_exc}")
        return last_payload or {}

    for _ in range(max_pages):
        effective_offset = offset
        try:
            payload = _call_page(offset)
        except RuntimeError:
            if collected:
                # Đã kéo được các trang trước -> trả về dữ liệu đã thu thay vì làm hỏng cả lượt đồng bộ.
                break
            raise
        err = int(payload.get("error") or 0)

        # Zalo OpenAPI /v3.0/oa/group/conversation có lỗi nội bộ ở các mốc offset=40, 60, 80...
        # trả {"error": -1, "message": "Error fetching messages: -2"} dù offset-1 / offset+1 vẫn trả đủ tin.
        # Thử lùi 1 mốc (giữ đủ 100% tin nhắn, trùng 1 tin sẽ được seen_ids lọc), sau đó mới thử tiến 1 mốc.
        if err == -1:
            recovered = False
            fallback_offsets = []
            if offset > 0:
                fallback_offsets.append(offset - 1)
            fallback_offsets.append(offset + 1)
            for alt_offset in fallback_offsets:
                try:
                    alt_payload = _call_page(alt_offset)
                except RuntimeError:
                    continue
                alt_err = int(alt_payload.get("error") or 0)
                if alt_err == 0:
                    payload = alt_payload
                    err = 0
                    effective_offset = alt_offset
                    recovered = True
                    break
            if not recovered and collected:
                # Đã kéo được các trang trước đó -> dừng êm và trả dữ liệu đã thu thay vì ném lỗi 502.
                break

        if err != 0:
            msg = str(payload.get("message") or f"Mã lỗi {err}")
            if err in (-212, -210) or "not registed" in msg.lower() or "not registered" in msg.lower():
                raise ZaloApiPermissionRequired(
                    f"{_ZALO_GROUP_CONVERSATION_PERMISSION_HINT} (Chi tiết Zalo: {msg}, mã {err})"
                )
            if err in (-216, -124, -201, -14014, 401):
                raise ZaloAuthRequired(f"Token Zalo OA hết hiệu lực ({msg})")
            if err in (-32, -205) or "quota" in msg.lower() or "rate" in msg.lower():
                raise ZaloRateLimited(msg)
            if err == 404 and ("empty or invalid api" in msg.lower() or "empty api" in msg.lower()):
                raise ZaloApiPermissionRequired(
                    f"{_ZALO_GROUP_CONVERSATION_PERMISSION_HINT} (Chi tiết Zalo: {msg}, mã {err})"
                )
            raise RuntimeError(f"Zalo trả lỗi khi đọc lịch sử nhóm: {msg} (mã {err})")

        raw_data = payload.get("data")
        if isinstance(raw_data, dict):
            batch = raw_data.get("messages") or raw_data.get("data") or []
        elif isinstance(raw_data, list):
            batch = raw_data
        else:
            batch = []

        if not batch:
            break

        new_in_page = 0
        for raw_item in batch:
            parsed = _parse_zalo_conversation_history_item(raw_item, gid)
            if not parsed:
                continue
            mid = parsed.get("zalo_msg_id")
            if mid:
                if mid in seen_ids:
                    continue
                seen_ids.add(mid)
            collected.append(parsed)
            new_in_page += 1
            if len(collected) >= safe_max:
                break

        next_offset = effective_offset + len(batch)
        if len(collected) >= safe_max or len(batch) < safe_batch or new_in_page == 0 or next_offset <= offset:
            break
        offset = next_offset

    return collected


def _zalo_get_valid_token_or_http_error() -> str:
    """Lấy access token còn sống (có tự mượn hồi phục từ CRM nếu hết hạn), ném HTTP 409 nếu không có."""
    try:
        return _zalo_access_token()
    except ZaloAuthRequired:
        if _zalo_try_heal_from_crm():
            try:
                return _zalo_access_token()
            except ZaloAuthRequired as e:
                raise HTTPException(status_code=409, detail=str(e))
        raise HTTPException(
            status_code=409,
            detail="Zalo OA chưa được cấp quyền hoặc phiên kết nối đã hết hạn. Vui lòng cấp quyền lại trong Cấu hình Zalo OA.",
        )


def _zalo_sync_single_group_history_with_token(
    token: str,
    group_id: str,
    *,
    max_messages: int = 200,
) -> dict:
    gid = (group_id or "").strip()
    items = _zalo_fetch_group_conversation_history(
        token,
        gid,
        max_messages=max_messages,
    )
    saved = 0
    seen_members = set()
    for msg in items:
        sid = (msg.get("sender_id") or "").strip()
        sname = (msg.get("sender_name") or "").strip()
        if sid and sname and msg.get("direction") == "incoming" and (gid, sid) not in seen_members:
            seen_members.add((gid, sid))
            try:
                _upsert_chat_group_member(gid, sid, fallback_name=sname)
            except Exception:
                pass
        saved_id = _save_zalo_group_message(
            group_id=msg["group_id"],
            event_name=msg["event_name"],
            direction=msg["direction"],
            zalo_msg_id=msg.get("zalo_msg_id"),
            sender_id=msg.get("sender_id"),
            sender_name=msg.get("sender_name"),
            sender_avatar=msg.get("sender_avatar"),
            msg_type=msg["msg_type"],
            text_content=msg.get("text_content"),
            attachments=msg.get("attachments"),
            quote_msg_id=msg.get("quote_msg_id"),
            sent_at=msg.get("sent_at"),
            raw_payload=msg.get("raw_payload"),
            allow_auto_order=False,
        )
        if saved_id is not None:
            saved += 1
    return {
        "group_id": gid,
        "fetched": len(items),
        "saved": saved,
    }


class ZaloGroupHistorySyncIn(BaseModel):
    max_messages: int = Field(default=200, ge=10, le=1000)


class ZaloAllGroupsHistorySyncIn(BaseModel):
    max_messages_per_group: int = Field(default=100, ge=10, le=500)
    max_groups: int = Field(default=100, ge=1, le=200)


@app.post("/api/v1/zalo-oa/chat-groups/messages/sync-all")
def zalo_oa_sync_all_chat_groups_messages(
    body: Optional[ZaloAllGroupsHistorySyncIn] = Body(default=None),
    current_user: dict = Depends(require_dispatch_staff),
):
    """Đồng bộ lịch sử tin nhắn cũ từ Zalo OA (/v3.0/oa/group/conversation) cho toàn bộ nhóm đã lưu."""
    _require_zalo_oa_enabled("đồng bộ lịch sử tin nhắn nhóm Zalo OA")
    if not _zalo_configured():
        raise HTTPException(status_code=503, detail="Máy chủ chưa cấu hình ZALO_APP_ID / ZALO_APP_SECRET")

    req = (
        body
        if isinstance(body, ZaloAllGroupsHistorySyncIn)
        else ZaloAllGroupsHistorySyncIn()
    )
    token = _zalo_get_valid_token_or_http_error()

    conn = get_db()
    cur = conn.cursor()
    try:
        groups = _zalo_query_saved_chat_groups(cur)
    finally:
        cur.close()
        conn.close()

    target_groups = groups[: req.max_groups]
    groups_synced = 0
    total_fetched = 0
    total_saved = 0
    failed_groups = []

    for g in target_groups:
        gid = (g.get("group_id") or "").strip()
        if not gid:
            continue
        try:
            res = _zalo_sync_single_group_history_with_token(
                token,
                gid,
                max_messages=req.max_messages_per_group,
            )
            groups_synced += 1
            total_fetched += res["fetched"]
            total_saved += res["saved"]
        except ZaloApiPermissionRequired as perm_err:
            # Nếu App chưa đăng ký quyền API -212 thì dừng ngay để không lãng phí quota gọi các nhóm sau
            raise HTTPException(status_code=424, detail=str(perm_err))
        except ZaloAuthRequired as auth_err:
            raise HTTPException(status_code=409, detail=str(auth_err))
        except ZaloRateLimited as rate_err:
            raise HTTPException(
                status_code=503,
                detail=f"Zalo OA đang giới hạn lượt gọi API ({rate_err}). Đã đồng bộ xong {groups_synced} nhóm ({total_saved} tin).",
            )
        except Exception as e:
            failed_groups.append({"group_id": gid, "name": g.get("name") or gid, "error": str(e)})

    return {
        "success": True,
        "groups_synced": groups_synced,
        "total_groups": len(target_groups),
        "total_fetched": total_fetched,
        "total_saved": total_saved,
        "failed_groups": failed_groups[:20],
        "message": f"Đã đồng bộ lịch sử cho {groups_synced}/{len(target_groups)} nhóm ({total_saved} tin nhắn).",
    }


@app.post("/api/v1/zalo-oa/chat-groups/{group_id}/messages/sync")
def zalo_oa_sync_chat_group_messages(
    group_id: str,
    body: Optional[ZaloGroupHistorySyncIn] = Body(default=None),
    current_user: dict = Depends(require_dispatch_staff),
):
    """Đồng bộ lịch sử tin nhắn cũ của một nhóm Zalo OA qua OpenAPI GET /v3.0/oa/group/conversation."""
    _require_zalo_oa_enabled("đồng bộ lịch sử tin nhắn nhóm Zalo OA")
    if not _zalo_configured():
        raise HTTPException(status_code=503, detail="Máy chủ chưa cấu hình ZALO_APP_ID / ZALO_APP_SECRET")

    gid = (group_id or "").strip()
    if not gid:
        raise HTTPException(status_code=400, detail="Thiếu mã nhóm Zalo OA")

    req = (
        body
        if isinstance(body, ZaloGroupHistorySyncIn)
        else ZaloGroupHistorySyncIn()
    )
    token = _zalo_get_valid_token_or_http_error()

    try:
        res = _zalo_sync_single_group_history_with_token(
            token,
            gid,
            max_messages=req.max_messages,
        )
    except ZaloAuthRequired:
        if _zalo_try_heal_from_crm():
            try:
                token = _zalo_access_token()
                res = _zalo_sync_single_group_history_with_token(
                    token,
                    gid,
                    max_messages=req.max_messages,
                )
            except ZaloApiPermissionRequired as perm_err:
                raise HTTPException(status_code=424, detail=str(perm_err))
            except ZaloAuthRequired as auth_err:
                raise HTTPException(status_code=409, detail=str(auth_err))
            except ZaloRateLimited as rate_err:
                raise HTTPException(status_code=503, detail=f"Zalo OA đang giới hạn lượt gọi API ({rate_err}).")
            except Exception as e:
                raise HTTPException(status_code=502, detail=str(e))
        else:
            raise HTTPException(
                status_code=409,
                detail="Phiên kết nối Zalo OA đã hết hạn. Vui lòng cấp quyền lại trong Cấu hình Zalo OA.",
            )
    except ZaloApiPermissionRequired as perm_err:
        raise HTTPException(status_code=424, detail=str(perm_err))
    except ZaloRateLimited as rate_err:
        raise HTTPException(status_code=503, detail=f"Zalo OA đang giới hạn lượt gọi API ({rate_err}).")
    except Exception as e:
        raise HTTPException(status_code=502, detail=str(e))

    conn = get_db()
    cur = conn.cursor()
    total = res["saved"]
    try:
        cur.execute("SELECT COUNT(*) AS cnt FROM zalo_oa_group_messages WHERE group_id = %s", (gid,))
        total = int((cur.fetchone() or {}).get("cnt") or 0)
    finally:
        cur.close()
        conn.close()

    return {
        "success": True,
        "group_id": gid,
        "fetched": res["fetched"],
        "saved": res["saved"],
        "total": total,
        "message": (
            f"Đã đồng bộ {res['saved']} tin nhắn lịch sử từ Zalo OA (tổng cộng {total} tin trong nhóm)."
            if res["fetched"] > 0
            else f"Zalo OA không trả thêm tin nhắn cũ nào cho nhóm này (hiện có {total} tin)."
        ),
    }


# ------------------------------------------------------------------------------
# TỰ ĐỘNG KIỂM TRA PHIẾU CÂN / PHIẾU GIAO TRÊN NHÓM ZALO OA -> HOÀN THÀNH ĐƠN HÀNG
# ------------------------------------------------------------------------------
_ZALO_SLIP_VERIFY_SEM = threading.Semaphore(2)


def _strip_vi_accents(text: str) -> str:
    raw = str(text or "").replace("đ", "d").replace("Đ", "D")
    nfd = unicodedata.normalize("NFD", raw)
    return "".join(ch for ch in nfd if unicodedata.category(ch) != "Mn").lower()


def _zalo_extract_image_urls(attachments: Any) -> list:
    if isinstance(attachments, str):
        try:
            attachments = json.loads(attachments)
        except Exception:
            attachments = []
    if not isinstance(attachments, list):
        return []
    urls = []
    seen = set()
    for att in attachments:
        if not isinstance(att, dict):
            continue
        atype = str(att.get("type") or "").strip().lower()
        if atype and atype not in ("image", "photo", "other"):
            continue
        url = str(att.get("url") or att.get("thumbnail") or "").strip()
        if not url or not (url.startswith("http://") or url.startswith("https://")):
            continue
        if url not in seen:
            seen.add(url)
            urls.append(url)
    return urls


def _zalo_message_has_image_attachment(msg_type: Optional[str], attachments: Any) -> bool:
    if str(msg_type or "").strip().lower() in ("image", "photo") and _zalo_extract_image_urls(attachments):
        return True
    if isinstance(attachments, str):
        try:
            attachments = json.loads(attachments)
        except Exception:
            attachments = []
    if isinstance(attachments, list):
        for att in attachments:
            if isinstance(att, dict) and str(att.get("type") or "").strip().lower() in ("image", "photo"):
                u = str(att.get("url") or att.get("thumbnail") or "").strip()
                if u.startswith("http://") or u.startswith("https://"):
                    return True
    return False


def _classify_zalo_slip_doc_kind(extracted: dict) -> Optional[str]:
    """Phân loại ảnh OCR thành 'delivery_slip' (phiếu giao / xuất kho), 'weigh_slip' (phiếu cân), hoặc None."""
    if not isinstance(extracted, dict):
        return None
    doc_raw = _strip_vi_accents(extracted.get("document_type") or "")
    sum_raw = _strip_vi_accents(extracted.get("summary") or "")

    delivery_keywords = (
        "phieu giao",
        "bien ban giao",
        "phieu xuat kho",
        "phieu xuat hang",
        "lenh giao",
        "xuat kho",
        "giao nhan",
        "delivery",
        "dispatch",
        "despatch",
    )
    weigh_keywords = (
        "phieu can",
        "can xe",
        "can dien tu",
        "tram can",
        "weigh",
        "weight ticket",
        "bill",
    )

    if any(kw in doc_raw for kw in delivery_keywords):
        return "delivery_slip"
    if any(kw in doc_raw for kw in weigh_keywords):
        return "weigh_slip"
    if any(kw in sum_raw for kw in delivery_keywords):
        return "delivery_slip"
    if any(kw in sum_raw for kw in weigh_keywords):
        return "weigh_slip"

    # Nếu loại chứng từ để trống nhưng có đủ cấu trúc số liệu phiếu cân / giao hàng
    has_gross_tare = (
        extracted.get("gross_weight_kg") is not None
        and extracted.get("tare_weight_kg") is not None
    )
    has_net = (
        (extracted.get("net_weight_kg") or 0) > 0
        or (extracted.get("net_weight_tons") or 0) > 0
    )
    if has_gross_tare and has_net:
        return "weigh_slip"
    if has_net and (extracted.get("delivery_order_no") or extracted.get("receiver_signed") is True):
        return "delivery_slip"
    return None


def _validate_zalo_slip_ocr(extracted: dict) -> tuple[bool, Optional[str], list]:
    """Kiểm tra chặt chẽ ảnh có phải Phiếu cân / Phiếu giao hợp lệ không."""
    if not isinstance(extracted, dict) or not extracted.get("readable"):
        summary = (extracted.get("summary") if isinstance(extracted, dict) else "") or ""
        reason = summary.strip() or "Ảnh không rõ thông tin hoặc không phải phiếu cân / phiếu giao hàng."
        return False, None, [reason]

    reasons = []
    doc_kind = _classify_zalo_slip_doc_kind(extracted)
    if not doc_kind:
        dtype = extracted.get("document_type") or "không xác định"
        reasons.append(f"Chứng từ không phải Phiếu cân hoặc Phiếu giao hàng hợp lệ (loại đọc được: {dtype}).")

    net_kg = extracted.get("net_weight_kg")
    net_tons = extracted.get("net_weight_tons")
    gross_kg = extracted.get("gross_weight_kg")
    tare_kg = extracted.get("tare_weight_kg")
    bag_count = extracted.get("bag_count")

    has_valid_qty = any(
        (v is not None and float(v) > 0)
        for v in (net_kg, net_tons, gross_kg, bag_count)
    )
    if not has_valid_qty:
        reasons.append("Phiếu thiếu thông tin khối lượng hoặc số lượng hàng hóa.")

    if gross_kg is not None and tare_kg is not None and net_kg is not None:
        if abs((float(gross_kg) - float(tare_kg)) - float(net_kg)) > 50:
            reasons.append("Số liệu cân không khớp (Tổng - Bì chênh quá 50 kg so với khối lượng hàng Net).")

    has_anchor = any(
        str(extracted.get(k) or "").strip()
        for k in ("delivery_order_no", "slip_number", "plate_number", "trailer_number")
    )
    if not has_anchor:
        reasons.append("Phiếu thiếu cả mã đơn hàng / số phiếu lẫn biển số xe để đối chiếu.")

    return (len(reasons) == 0), doc_kind, reasons


def _extract_order_code_candidates(extracted: dict, text_content: str = "") -> list:
    """Trích xuất danh sách mã đơn hàng ứng viên theo thứ tự ưu tiên từ kết quả OCR và nội dung tin nhắn."""
    raw_candidates = []
    if isinstance(extracted, dict):
        for key in ("delivery_order_no", "slip_number"):
            val = str(extracted.get(key) or "").strip()
            if val:
                raw_candidates.append(val)
        for key in ("note", "summary"):
            txt = str(extracted.get(key) or "")
            if txt:
                for m in re.finditer(
                    r"(?:m[aã]\s*(?:đ[oơ]n|l[eệ]nh|s[oố]|nh[aậ]n\s*h[aà]ng)|DO|order)[\s:#=-]*([A-Za-z0-9][A-Za-z0-9_.-]{3,28})",
                    txt,
                    flags=re.IGNORECASE,
                ):
                    raw_candidates.append(m.group(1).strip())
                for m in re.finditer(r"\b(\d{5,12}(?:-\d{2,4})?)\b", txt):
                    raw_candidates.append(m.group(1).strip())

    if text_content:
        for m in re.finditer(
            r"(?:m[aã]\s*(?:đ[oơ]n|l[eệ]nh|s[oố])|DO)[\s:#=-]*([A-Za-z0-9][A-Za-z0-9_.-]{3,28})",
            text_content,
            flags=re.IGNORECASE,
        ):
            raw_candidates.append(m.group(1).strip())
        for m in re.finditer(r"\b(\d{5,12}(?:-\d{2,4})?)\b", text_content):
            raw_candidates.append(m.group(1).strip())

    seen = set()
    result = []
    for cand in raw_candidates:
        cleaned = cand.strip(" .,:;#/\\()[]{}\"'")
        if len(cleaned) < 4:
            continue
        k = cleaned.lower()
        if k not in seen:
            seen.add(k)
            result.append(cleaned)
    return result


def _parse_slip_date_ymd(raw_date: Optional[str]) -> Optional[date]:
    s = str(raw_date or "").strip()
    if not s:
        return None
    m_iso = re.search(r"(\d{4})[-/](\d{1,2})[-/](\d{1,2})", s)
    if m_iso:
        try:
            return date(int(m_iso.group(1)), int(m_iso.group(2)), int(m_iso.group(3)))
        except Exception:
            pass
    m_vn = re.search(r"(\d{1,2})[-/.](\d{1,2})[-/.](\d{4})", s)
    if m_vn:
        try:
            return date(int(m_vn.group(3)), int(m_vn.group(2)), int(m_vn.group(1)))
        except Exception:
            pass
    return None


def _lookup_carrier_names_for_zalo_group(cur, group_id: str) -> list:
    """Trả về danh sách tên Đơn vị vận chuyển đang hoạt động được gắn với nhóm Zalo OA này."""
    gid = (group_id or "").strip()
    if not gid:
        return []
    try:
        cur.execute(
            """SELECT c.name
               FROM carrier_zalo_groups cz
               JOIN carriers c ON c.id = cz.carrier_id
               WHERE cz.group_id = %s
                 AND c.is_active = TRUE
               ORDER BY c.name ASC""",
            (gid,),
        )
        return [
            str(r["name"]).strip()
            for r in cur.fetchall()
            if str(r.get("name") or "").strip()
        ]
    except Exception:
        return []


def _find_matching_order_for_zalo_slip(
    cur,
    *,
    group_id: str,
    extracted: dict,
    text_content: str = "",
    msg_sent_at: Optional[datetime] = None,
    carrier_names: Optional[list] = None,
) -> dict:
    """Đối chiếu phiếu cân / phiếu giao với đơn hàng trong CSDL (ưu tiên mã đơn + đối chiếu chéo biển số / nhà xe)."""
    ocr_plate = str(extracted.get("plate_number") or "").strip()
    ocr_trailer = str(extracted.get("trailer_number") or "").strip()
    candidates = _extract_order_code_candidates(extracted, text_content)
    carrier_norms = {
        str(name or "").strip().lower()
        for name in (carrier_names or [])
        if str(name or "").strip()
    }

    # Ưu tiên 1: Khớp theo mã đơn hàng (order_code) + đối chiếu chéo biển số xe
    for cand in candidates:
        norm_cand = re.sub(r"[^A-Z0-9]", "", cand.upper())
        if len(norm_cand) >= 5:
            cur.execute(
                """SELECT *
                   FROM orders
                   WHERE LOWER(TRIM(order_code)) = LOWER(TRIM(%s))
                      OR REGEXP_REPLACE(UPPER(order_code), '[^A-Z0-9]', '', 'g') = %s
                      OR (COALESCE(TRIM(weigh_slip_code), '') <> ''
                          AND LOWER(TRIM(weigh_slip_code)) = LOWER(TRIM(%s)))
                   ORDER BY CASE
                                WHEN LOWER(TRIM(order_code)) = LOWER(TRIM(%s)) THEN 0
                                WHEN REGEXP_REPLACE(UPPER(order_code), '[^A-Z0-9]', '', 'g') = %s THEN 1
                                ELSE 2
                            END ASC,
                            CASE WHEN status NOT IN ('completed', 'delivered', 'cancelled') THEN 0 ELSE 1 END ASC,
                            id DESC
                   LIMIT 5""",
                (cand, norm_cand, cand, cand, norm_cand),
            )
        else:
            cur.execute(
                """SELECT *
                   FROM orders
                   WHERE LOWER(TRIM(order_code)) = LOWER(TRIM(%s))
                   ORDER BY CASE WHEN status NOT IN ('completed', 'delivered', 'cancelled') THEN 0 ELSE 1 END ASC,
                            id DESC
                   LIMIT 5""",
                (cand,),
            )
        rows = [dict(r) for r in cur.fetchall()]
        if not rows:
            continue
        # Nếu có nhiều dòng cùng mã chuẩn hóa, ưu tiên khớp biển số rồi tới khớp đơn vị vận chuyển
        chosen = rows[0]
        if len(rows) > 1:
            candidates_multi = rows
            if ocr_plate or ocr_trailer:
                plate_rows = [
                    r for r in candidates_multi
                    if r.get("assigned_vehicle_plate")
                    and _plates_match(ocr_plate, ocr_trailer, r.get("assigned_vehicle_plate"))
                ]
                if plate_rows:
                    candidates_multi = plate_rows
            if len(candidates_multi) > 1 and carrier_norms:
                carrier_rows = [
                    r for r in candidates_multi
                    if str(r.get("transport_type") or "").strip().upper() == "RENTAL"
                    and str(r.get("carrier_name") or "").strip().lower() in carrier_norms
                ]
                if carrier_rows:
                    candidates_multi = carrier_rows
            if len(candidates_multi) > 1:
                codes = ", ".join(str(r.get("order_code") or f"#{r['id']}") for r in candidates_multi[:5])
                return {
                    "status": "ambiguous",
                    "order": None,
                    "match_method": "order_code_multiple",
                    "reason": (
                        f"Tìm thấy {len(candidates_multi)} đơn trùng mã {cand} ({codes}) "
                        "nhưng chưa xác định được duy nhất 1 đơn, tuyệt đối không gửi lên nhóm Zalo OA."
                    ),
                }
            chosen = candidates_multi[0]

        ord_plate = str(chosen.get("assigned_vehicle_plate") or "").strip()
        if ord_plate and (ocr_plate or ocr_trailer):
            if not _plates_match(ocr_plate, ocr_trailer, ord_plate):
                return {
                    "status": "mismatch",
                    "order": chosen,
                    "match_method": "order_code_plate_mismatch",
                    "reason": (
                        f"Phiếu ghi mã đơn {chosen.get('order_code')} nhưng biển số trên phiếu "
                        f"({ocr_plate or ocr_trailer}) không khớp biển số xe gán trên đơn ({ord_plate})."
                    ),
                }
            return {
                "status": "matched",
                "order": chosen,
                "match_method": "order_code_and_plate",
                "reason": "",
            }
        return {
            "status": "matched",
            "order": chosen,
            "match_method": "order_code",
            "reason": "",
        }

    # Ưu tiên 2: Không khớp theo mã đơn -> đối chiếu theo biển số xe + nhóm khách hàng + khoảng ngày
    if ocr_plate or ocr_trailer:
        anchor_dt = _coerce_datetime_to_vn(msg_sent_at) or datetime.now(VN_TIMEZONE)
        win_start = anchor_dt - timedelta(days=10)
        win_end = anchor_dt + timedelta(days=2)
        cur.execute(
            """SELECT o.*,
                      c.zalo_group_id AS customer_zalo_group_id
               FROM orders o
               LEFT JOIN customers c
                      ON c.is_active = TRUE
                     AND COALESCE(c.source, 'manual') <> 'zalo_oa'
                     AND (LOWER(TRIM(COALESCE(c.code, ''))) = LOWER(TRIM(COALESCE(o.customer_code, '')))
                          OR LOWER(TRIM(COALESCE(c.name, ''))) = LOWER(TRIM(COALESCE(o.customer_code, ''))))
               WHERE o.status NOT IN ('completed', 'delivered', 'cancelled')
                 AND COALESCE(TRIM(o.assigned_vehicle_plate), '') <> ''
                 AND o.created_at BETWEEN %s AND %s
               ORDER BY o.id DESC
               LIMIT 100""",
            (win_start, win_end),
        )
        open_rows = [dict(r) for r in cur.fetchall()]
        # Gộp trùng id đơn nếu bảng customers có nhiều mã trùng tên
        by_id = {}
        for r in open_rows:
            oid = r["id"]
            if oid not in by_id:
                by_id[oid] = r
            elif (r.get("customer_zalo_group_id") or "").strip() == group_id:
                by_id[oid] = r

        plate_matches = [
            r for r in by_id.values()
            if _plates_match(ocr_plate, ocr_trailer, r.get("assigned_vehicle_plate"))
        ]

        if plate_matches and carrier_norms:
            carrier_matches = [
                r for r in plate_matches
                if str(r.get("transport_type") or "").strip().upper() == "RENTAL"
                and str(r.get("carrier_name") or "").strip().lower() in carrier_norms
            ]
            if len(carrier_matches) == 1:
                return {
                    "status": "matched",
                    "order": carrier_matches[0],
                    "match_method": "plate_and_carrier",
                    "reason": "",
                }
            if carrier_matches:
                plate_matches = carrier_matches

        test_gids = {
            g
            for g in (
                (ZALO_OA_TEST_GROUP_ID or "").strip(),
                (ZALO_OA_ORDER_TEST_GROUP_ID or "").strip(),
            )
            if g
        }
        if plate_matches and group_id and group_id not in test_gids:
            group_matches = [
                r for r in plate_matches
                if (r.get("customer_group_id") or "").strip() == group_id
                or (r.get("customer_zalo_group_id") or "").strip() == group_id
            ]
            if group_matches:
                plate_matches = group_matches

        if len(plate_matches) == 1:
            return {
                "status": "matched",
                "order": plate_matches[0],
                "match_method": "plate_unique_open",
                "reason": "",
            }

        if len(plate_matches) > 1:
            slip_day = _parse_slip_date_ymd(extracted.get("slip_date"))
            if slip_day is not None:
                same_day = [
                    r for r in plate_matches
                    if (_coerce_datetime_to_vn(r.get("created_at")) or anchor_dt).date() == slip_day
                ]
                if len(same_day) == 1:
                    return {
                        "status": "matched",
                        "order": same_day[0],
                        "match_method": "plate_and_date",
                        "reason": "",
                    }
            codes = ", ".join(str(r.get("order_code") or f"#{r['id']}") for r in plate_matches[:5])
            return {
                "status": "ambiguous",
                "order": None,
                "match_method": "plate_multiple_open",
                "reason": (
                    f"Tìm thấy {len(plate_matches)} đơn đang mở cùng biển số {ocr_plate or ocr_trailer} "
                    f"({codes}), cần Điều phối xác nhận thủ công."
                ),
            }

    return {
        "status": "not_found",
        "order": None,
        "match_method": "none",
        "reason": "Không tìm thấy đơn hàng đang mở khớp mã đơn hoặc biển số xe trên phiếu.",
    }


def _save_zalo_slip_image_to_uploads(
    order_id: int,
    doc_kind: str,
    image_bytes: bytes,
    content_type: str = "image/jpeg",
) -> str:
    base_upload = globals().get("UPLOAD_DIR", "uploads")
    upload_dir = os.path.join(base_upload, "orders")
    os.makedirs(upload_dir, exist_ok=True)
    ext = ".png" if "png" in (content_type or "").lower() else ".jpg"
    filename = f"order_{order_id}_zalo_{doc_kind}_{int(time.time())}{ext}"
    filepath = os.path.join(upload_dir, filename)
    with open(filepath, "wb") as f:
        f.write(image_bytes)
    return f"/uploads/orders/{filename}"


def _persist_zalo_message_slip_check(
    cur,
    *,
    message_id: int,
    check_status: str,
    order_id: Optional[int] = None,
    order_code: Optional[str] = None,
    summary: str = "",
    detail_json: Optional[dict] = None,
) -> None:
    cur.execute(
        """UPDATE zalo_oa_group_messages
           SET slip_check_status = %s,
               slip_check_order_id = %s,
               slip_check_order_code = %s,
               slip_check_summary = %s,
               slip_check_json = %s::jsonb,
               slip_checked_at = CURRENT_TIMESTAMP
           WHERE id = %s""",
        (
            check_status[:32],
            order_id,
            (order_code or "").strip()[:64] or None,
            (summary or "").strip()[:600] or None,
            json.dumps(detail_json or {}, ensure_ascii=False, default=str),
            message_id,
        ),
    )


def _verify_and_complete_order_from_zalo_message(
    message_id: int,
    *,
    force: bool = False,
    actor: str = "Hệ thống Zalo OA",
) -> dict:
    """Đọc ảnh phiếu cân / phiếu giao trong 1 tin nhắn nhóm Zalo OA; nếu hợp lệ và khớp đơn -> chuyển Hoàn thành."""
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute(
            """SELECT m.*, g.name AS group_name
               FROM zalo_oa_group_messages m
               LEFT JOIN zalo_oa_chat_groups g ON g.group_id = m.group_id
               WHERE m.id = %s
               LIMIT 1""",
            (message_id,),
        )
        msg_row = cur.fetchone()
    finally:
        cur.close()
        conn.close()

    if not msg_row:
        return {
            "success": False,
            "message_id": message_id,
            "slip_check_status": "error",
            "summary": "Không tìm thấy tin nhắn nhóm Zalo OA.",
        }

    msg_dict = dict(msg_row)
    if (msg_dict.get("direction") or "").strip().lower() != "incoming":
        return {
            "success": True,
            "skipped": True,
            "message_id": message_id,
            "slip_check_status": "skipped_outgoing",
            "summary": "Bỏ qua tin nhắn do OA tự gửi ra.",
        }

    existing_status = (msg_dict.get("slip_check_status") or "").strip()
    if not force and existing_status in ("completed_order", "already_completed", "invalid_slip", "unmatched"):
        return {
            "success": True,
            "cached": True,
            "message_id": message_id,
            "slip_check_status": existing_status,
            "order_id": msg_dict.get("slip_check_order_id"),
            "order_code": msg_dict.get("slip_check_order_code"),
            "summary": msg_dict.get("slip_check_summary") or "",
        }

    img_urls = _zalo_extract_image_urls(msg_dict.get("attachments"))
    if not img_urls:
        return {
            "success": True,
            "skipped": True,
            "message_id": message_id,
            "slip_check_status": "no_image",
            "summary": "Tin nhắn không có tệp ảnh phiếu đính kèm.",
        }

    gid = (msg_dict.get("group_id") or "").strip()
    gname = (msg_dict.get("group_name") or gid).strip()
    sender_name = (msg_dict.get("sender_name") or msg_dict.get("sender_id") or "Tài xế").strip()
    text_content = str(msg_dict.get("text_content") or "").strip()
    msg_sent_at = _coerce_datetime_to_vn(msg_dict.get("sent_at") or msg_dict.get("received_at"))

    img_url = img_urls[0]
    try:
        dl = None
        for attempt in range(3):
            dl = requests.get(img_url, timeout=20)
            if dl.status_code == 200 and dl.content and len(dl.content) >= 1024:
                break
            if (dl.status_code == 202 or (dl.status_code == 200 and len(dl.content or b"") == 0)) and attempt < 2:
                time.sleep(2 + attempt)
                continue
            break
        if dl is None or dl.status_code != 200 or not dl.content or len(dl.content) < 1024:
            status_code = dl.status_code if dl is not None else 0
            byte_len = len(dl.content or b"") if dl is not None else 0
            raise RuntimeError(f"Không tải được ảnh từ Zalo (HTTP {status_code}, {byte_len} bytes).")
        if len(dl.content) > 15 * 1024 * 1024:
            raise RuntimeError("Ảnh phiếu vượt quá giới hạn 15 MB.")
        image_bytes = dl.content
        content_type = (dl.headers.get("Content-Type") or "image/jpeg").split(";", 1)[0].strip() or "image/jpeg"
    except Exception as dl_err:
        err_msg = f"Lỗi tải ảnh phiếu từ Zalo: {dl_err}"
        c2 = get_db()
        cur2 = c2.cursor()
        try:
            _persist_zalo_message_slip_check(
                cur2,
                message_id=message_id,
                check_status="error",
                summary=err_msg,
                detail_json={"image_url": img_url, "error": str(dl_err)},
            )
            c2.commit()
        finally:
            cur2.close()
            c2.close()
        return {
            "success": False,
            "message_id": message_id,
            "slip_check_status": "error",
            "summary": err_msg,
        }

    ocr_res = run_order_slip_ocr(
        get_db=get_db,
        upload_dir=UPLOAD_DIR,
        photo_url=img_url,
        image_bytes=image_bytes,
        image_mime_type=content_type,
        image_filename=f"zalo_msg_{message_id}.jpg",
        plate_number=f"ZALO_{gid[-6:]}" if gid else "ZALO",
        step_label=f"Phiếu Zalo nhóm {gname}",
        triggered_by=actor,
    )
    if not ocr_res.get("success"):
        err_msg = ocr_res.get("message") or "Không gọi được AI đọc phiếu."
        c2 = get_db()
        cur2 = c2.cursor()
        try:
            _persist_zalo_message_slip_check(
                cur2,
                message_id=message_id,
                check_status="error",
                summary=err_msg,
                detail_json={"image_url": img_url, "ocr_result": ocr_res},
            )
            c2.commit()
        finally:
            cur2.close()
            c2.close()
        return {
            "success": False,
            "message_id": message_id,
            "slip_check_status": "error",
            "summary": err_msg,
        }

    extracted = ocr_res.get("extracted") or {}
    is_valid, doc_kind, invalid_reasons = _validate_zalo_slip_ocr(extracted)
    if not is_valid:
        summary_txt = " ".join(invalid_reasons).strip()
        c2 = get_db()
        cur2 = c2.cursor()
        try:
            _persist_zalo_message_slip_check(
                cur2,
                message_id=message_id,
                check_status="invalid_slip",
                summary=summary_txt,
                detail_json={
                    "image_url": img_url,
                    "valid": False,
                    "reasons": invalid_reasons,
                    "extracted": extracted,
                },
            )
            c2.commit()
        finally:
            cur2.close()
            c2.close()
        return {
            "success": True,
            "message_id": message_id,
            "slip_check_status": "invalid_slip",
            "order_id": None,
            "order_code": None,
            "summary": summary_txt,
            "extracted": extracted,
        }

    # Phiếu hợp lệ -> đối chiếu tìm đúng đơn hàng và chuyển Hoàn thành
    c2 = get_db()
    cur2 = c2.cursor()
    emitted_order_event = None
    carrier_names = []
    forward_result = None
    try:
        carrier_names = _lookup_carrier_names_for_zalo_group(cur2, gid)
        match_res = _find_matching_order_for_zalo_slip(
            cur2,
            group_id=gid,
            extracted=extracted,
            text_content=text_content,
            msg_sent_at=msg_sent_at,
            carrier_names=carrier_names,
        )
        m_status = match_res["status"]
        matched_ord = match_res.get("order")

        if m_status != "matched" or not matched_ord:
            summary_txt = match_res.get("reason") or "Phiếu hợp lệ nhưng chưa đối chiếu được đơn hàng."
            ord_id = matched_ord.get("id") if isinstance(matched_ord, dict) else None
            ord_code = matched_ord.get("order_code") if isinstance(matched_ord, dict) else None
            _persist_zalo_message_slip_check(
                cur2,
                message_id=message_id,
                check_status="unmatched",
                order_id=ord_id,
                order_code=ord_code,
                summary=summary_txt,
                detail_json={
                    "image_url": img_url,
                    "doc_kind": doc_kind,
                    "match_status": m_status,
                    "match_method": match_res.get("match_method"),
                    "reason": summary_txt,
                    "extracted": extracted,
                },
            )
            c2.commit()
            return {
                "success": True,
                "message_id": message_id,
                "slip_check_status": "unmatched",
                "order_id": ord_id,
                "order_code": ord_code,
                "summary": summary_txt,
                "extracted": extracted,
            }

        ord_id = int(matched_ord["id"])
        ord_code = str(matched_ord.get("order_code") or f"#{ord_id}")
        ord_plate = str(matched_ord.get("assigned_vehicle_plate") or "").strip()
        ord_status_cur = str(matched_ord.get("status") or "").strip().lower()
        doc_label_vi = extracted.get("document_type") or ("Phiếu cân" if doc_kind == "weigh_slip" else "Phiếu giao hàng")
        net_tons = extracted.get("net_weight_tons")
        weight_txt = f", KL {net_tons:g} tấn" if net_tons is not None and float(net_tons) > 0 else ""

        if ord_status_cur == "cancelled":
            summary_txt = f"Phiếu hợp lệ khớp đơn {ord_code} nhưng đơn hàng đã bị Hủy nên không chuyển Hoàn thành."
            _persist_zalo_message_slip_check(
                cur2,
                message_id=message_id,
                check_status="unmatched",
                order_id=ord_id,
                order_code=ord_code,
                summary=summary_txt,
                detail_json={
                    "image_url": img_url,
                    "doc_kind": doc_kind,
                    "match_method": match_res.get("match_method"),
                    "order_status": ord_status_cur,
                    "extracted": extracted,
                },
            )
            c2.commit()
            return {
                "success": True,
                "message_id": message_id,
                "slip_check_status": "unmatched",
                "order_id": ord_id,
                "order_code": ord_code,
                "order_status": ord_status_cur,
                "summary": summary_txt,
                "extracted": extracted,
            }

        saved_photo_url = _save_zalo_slip_image_to_uploads(ord_id, doc_kind or "delivery_slip", image_bytes, content_type)
        ocr_summary_txt = str(ocr_res.get("summary") or "").strip()[:500] or None
        auto_note = (
            f"Tự động xác thực từ {doc_label_vi} trên nhóm Zalo OA \"{gname}\" "
            f"(người gửi: {sender_name}{weight_txt})"
        )
        slip_ts = msg_sent_at or datetime.now(VN_TIMEZONE)

        if ord_status_cur in ("completed", "delivered"):
            # Đơn đã Hoàn thành trước đó -> rà soát & bổ sung đầy đủ các trường đang thiếu / chuẩn hóa kg->tấn, giữ nguyên trạng thái
            reconcile_res = apply_slip_ocr_to_order(
                cur2,
                matched_ord,
                extracted,
                doc_kind=doc_kind or "delivery_slip",
                ocr_summary=ocr_summary_txt,
                photo_url=saved_photo_url,
                fallback_time=slip_ts,
                base_note=None,
                set_completed=False,
                force_overwrite_ocr=False,
                find_vehicle_fn=_find_vehicle,
            )
            reconcile_note = reconcile_res.get("reconcile_summary") or ""
            summary_txt = (
                f"{doc_label_vi} hợp lệ khớp đơn {ord_code} (xe {ord_plate or extracted.get('plate_number') or '--'}{weight_txt}) "
                f"— đơn đã ở trạng thái Hoàn thành."
            )
            if reconcile_note:
                summary_txt = f"{summary_txt} {reconcile_note}"
            if reconcile_res.get("updated_fields") or reconcile_res.get("warnings"):
                try:
                    log_driver_activity(
                        cur2,
                        user_id=None,
                        username="zalo_oa_auto",
                        full_name=actor,
                        role_code="system",
                        action="ORDER_ZALO_SLIP_RECONCILE",
                        action_detail=f"{summary_txt} (Nhóm Zalo: {gname}, người gửi: {sender_name})",
                        plate=ord_plate or (extracted.get("plate_number") or ""),
                    )
                except Exception:
                    pass
            _persist_zalo_message_slip_check(
                cur2,
                message_id=message_id,
                check_status="already_completed",
                order_id=ord_id,
                order_code=ord_code,
                summary=summary_txt,
                detail_json={
                    "image_url": img_url,
                    "saved_photo_url": saved_photo_url,
                    "doc_kind": doc_kind,
                    "match_method": match_res.get("match_method"),
                    "reconciled_fields": reconcile_res.get("updated_fields") or [],
                    "reconcile_warnings": reconcile_res.get("warnings") or [],
                    "extracted": extracted,
                },
            )
            c2.commit()
            forward_result = _maybe_forward_carrier_delivery_slip_to_customer(
                order_id=ord_id,
                source_group_id=gid,
                source_group_name=gname,
                carrier_names=carrier_names,
                doc_kind=doc_kind,
                saved_photo_url=saved_photo_url,
                ocr_extracted=extracted,
                sender_name=sender_name,
                actor=actor,
                force=force,
            )
            if forward_result.get("status") in ("queued", "skipped_no_group"):
                fwd_note = forward_result.get("summary") or ""
                if fwd_note:
                    summary_txt = f"{summary_txt} {fwd_note}"
                c3 = get_db()
                cur3 = c3.cursor()
                try:
                    _persist_zalo_message_slip_check(
                        cur3,
                        message_id=message_id,
                        check_status="already_completed",
                        order_id=ord_id,
                        order_code=ord_code,
                        summary=summary_txt,
                        detail_json={
                            "image_url": img_url,
                            "saved_photo_url": saved_photo_url,
                            "doc_kind": doc_kind,
                            "match_method": match_res.get("match_method"),
                            "carrier_names": carrier_names,
                            "reconciled_fields": reconcile_res.get("updated_fields") or [],
                            "reconcile_warnings": reconcile_res.get("warnings") or [],
                            "customer_forward": forward_result,
                            "extracted": extracted,
                        },
                    )
                    c3.commit()
                finally:
                    cur3.close()
                    c3.close()
            if reconcile_res.get("updated_fields"):
                try:
                    _emit_event(
                        "order_updated",
                        {
                            "order_id": ord_id,
                            "order_code": ord_code,
                            "plate_number": ord_plate or (extracted.get("plate_number") or ""),
                            "status": ord_status_cur,
                            "source": "zalo_oa_group_slip_reconcile",
                            "updated_fields": reconcile_res.get("updated_fields") or [],
                            "group_id": gid,
                            "message_id": message_id,
                        },
                    )
                except Exception:
                    pass
            return {
                "success": True,
                "message_id": message_id,
                "slip_check_status": "already_completed",
                "order_id": ord_id,
                "order_code": ord_code,
                "order_status": ord_status_cur,
                "summary": summary_txt,
                "reconciled_fields": reconcile_res.get("updated_fields") or [],
                "reconcile_warnings": reconcile_res.get("warnings") or [],
                "customer_forward": forward_result,
                "extracted": extracted,
            }

        # Chuyển trạng thái đơn hàng -> Hoàn thành ('completed') và rà soát / đồng bộ toàn bộ thông tin phiếu
        reconcile_res = apply_slip_ocr_to_order(
            cur2,
            matched_ord,
            extracted,
            doc_kind=doc_kind or "delivery_slip",
            ocr_summary=ocr_summary_txt,
            photo_url=saved_photo_url,
            fallback_time=slip_ts,
            base_note=auto_note,
            set_completed=True,
            force_overwrite_ocr=True,
            find_vehicle_fn=_find_vehicle,
        )
        effective_plate = (
            reconcile_res.get("changes", {}).get("assigned_vehicle_plate", {}).get("after")
            or ord_plate
            or extracted.get("plate_number")
            or ""
        )
        summary_txt = (
            f"Đã xác thực {doc_label_vi} hợp lệ (xe {effective_plate or '--'}{weight_txt}) "
            f"-> Chuyển đơn {ord_code} sang Hoàn thành."
        )
        reconcile_note = reconcile_res.get("reconcile_summary") or ""
        if reconcile_note:
            summary_txt = f"{summary_txt} {reconcile_note}"
        _persist_zalo_message_slip_check(
            cur2,
            message_id=message_id,
            check_status="completed_order",
            order_id=ord_id,
            order_code=ord_code,
            summary=summary_txt,
            detail_json={
                "image_url": img_url,
                "saved_photo_url": saved_photo_url,
                "doc_kind": doc_kind,
                "match_method": match_res.get("match_method"),
                "previous_status": ord_status_cur,
                "new_status": "completed",
                "reconciled_fields": reconcile_res.get("updated_fields") or [],
                "reconcile_warnings": reconcile_res.get("warnings") or [],
                "extracted": extracted,
            },
        )
        try:
            log_driver_activity(
                cur2,
                user_id=None,
                username="zalo_oa_auto",
                full_name=actor,
                role_code="system",
                action="ORDER_ZALO_SLIP_AUTO_COMPLETE",
                action_detail=f"{summary_txt} (Nhóm Zalo: {gname}, người gửi: {sender_name})",
                plate=effective_plate,
            )
        except Exception:
            pass
        c2.commit()
        invalidate_microcache("orders", "reports_summary")
        emitted_order_event = {
            "order_id": ord_id,
            "order_code": ord_code,
            "plate_number": effective_plate,
            "status": "completed",
            "source": "zalo_oa_group_slip",
            "updated_fields": reconcile_res.get("updated_fields") or [],
            "group_id": gid,
            "message_id": message_id,
        }
    except Exception as exc:
        try:
            c2.rollback()
        except Exception:
            pass
        err_msg = f"Lỗi cập nhật đơn hàng từ phiếu Zalo: {exc}"
        return {
            "success": False,
            "message_id": message_id,
            "slip_check_status": "error",
            "summary": err_msg,
        }
    finally:
        cur2.close()
        c2.close()

    if emitted_order_event is not None:
        try:
            _emit_event("order_updated", emitted_order_event)
        except Exception:
            pass
        print(
            f"[zalo_oa_slip] Tự động hoàn thành đơn #{emitted_order_event['order_id']} "
            f"({emitted_order_event['order_code']}) từ tin nhắn #{message_id} nhóm {gid}"
        )

    forward_result = _maybe_forward_carrier_delivery_slip_to_customer(
        order_id=ord_id,
        source_group_id=gid,
        source_group_name=gname,
        carrier_names=carrier_names,
        doc_kind=doc_kind,
        saved_photo_url=saved_photo_url,
        ocr_extracted=extracted,
        sender_name=sender_name,
        actor=actor,
        force=force,
    )
    if forward_result.get("status") in ("queued", "skipped_no_group"):
        fwd_note = forward_result.get("summary") or ""
        if fwd_note:
            summary_txt = f"{summary_txt} {fwd_note}"
        c3 = get_db()
        cur3 = c3.cursor()
        try:
            _persist_zalo_message_slip_check(
                cur3,
                message_id=message_id,
                check_status="completed_order",
                order_id=ord_id,
                order_code=ord_code,
                summary=summary_txt,
                detail_json={
                    "image_url": img_url,
                    "saved_photo_url": saved_photo_url,
                    "doc_kind": doc_kind,
                    "match_method": match_res.get("match_method"),
                    "carrier_names": carrier_names,
                    "previous_status": ord_status_cur,
                    "new_status": "completed",
                    "reconciled_fields": reconcile_res.get("updated_fields") or [],
                    "reconcile_warnings": reconcile_res.get("warnings") or [],
                    "customer_forward": forward_result,
                    "extracted": extracted,
                },
            )
            c3.commit()
        finally:
            cur3.close()
            c3.close()

    return {
        "success": True,
        "message_id": message_id,
        "slip_check_status": "completed_order",
        "order_id": ord_id,
        "order_code": ord_code,
        "order_status": "completed",
        "summary": summary_txt,
        "customer_forward": forward_result,
        "extracted": extracted,
    }


def _maybe_forward_carrier_delivery_slip_to_customer(
    *,
    order_id: int,
    source_group_id: str,
    source_group_name: str,
    carrier_names: list,
    doc_kind: Optional[str],
    saved_photo_url: str,
    ocr_extracted: dict,
    sender_name: str,
    actor: str,
    force: bool = False,
) -> dict:
    """Chuyển tiếp ảnh Phiếu giao (Bước 4) từ nhóm Zalo OA Đơn vị vận chuyển sang nhóm khách hàng của đơn."""
    if not carrier_names:
        return {"status": "not_carrier_group"}
    if doc_kind != "delivery_slip":
        return {"status": "not_delivery_slip"}

    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute(
            """SELECT o.*, p.name AS product_name, u.full_name AS driver_name
               FROM orders o
               LEFT JOIN products p ON o.product_id = p.id
               LEFT JOIN users u ON o.assigned_driver_id = u.id
               WHERE o.id = %s
               LIMIT 1""",
            (order_id,),
        )
        ord_row = cur.fetchone()
        if not ord_row:
            return {"status": "order_not_found"}
        ord_dict = dict(ord_row)

        already_status = str(ord_dict.get("delivery_slip_zalo_status") or "").strip().lower()
        if not force and already_status == "sent":
            return {
                "status": "already_sent",
                "summary": "Phiếu giao B4 đã được gửi lên nhóm Zalo OA khách hàng trước đó.",
            }

        zalo_info = _resolve_order_zalo_group(cur, ord_dict)
        dest_group_id = (zalo_info.get("group_id") or "").strip()
        dest_group_name = (zalo_info.get("group_name") or dest_group_id).strip()
        if not dest_group_id:
            _update_order_zalo_push_result(
                order_id,
                "delivery_slip",
                "skipped_no_group",
                error_msg="Khách hàng của đơn chưa gắn Group ID Zalo OA để chuyển tiếp phiếu giao từ nhóm đơn vị vận chuyển.",
            )
            return {
                "status": "skipped_no_group",
                "summary": "Khách hàng của đơn chưa gắn nhóm Zalo OA nên chưa thể chuyển tiếp phiếu giao B4.",
            }
        if dest_group_id == (source_group_id or "").strip():
            return {
                "status": "skipped_same_group",
                "group_id": dest_group_id,
                "group_name": dest_group_name,
            }

        effective_photo_path = (ord_dict.get("delivery_slip_photo_url") or saved_photo_url or "").strip()
        if not effective_photo_path:
            return {"status": "missing_photo"}

        carrier_label = ", ".join(carrier_names)
        driver_disp = (ord_dict.get("driver_name") or "").strip() or (
            f"{sender_name} (Xe thuê ngoài - {carrier_label})" if sender_name else f"Xe thuê ngoài ({carrier_label})"
        )
        note_parts = [
            f"Tiếp nhận từ nhóm Zalo OA đơn vị vận chuyển \"{source_group_name}\" ({carrier_label})"
        ]
        msg_text = _format_order_step_zalo_message(
            ord_dict,
            "delivery_slip",
            driver_disp,
            customer_name=zalo_info.get("customer_name") or "",
            product_name=ord_dict.get("product_name") or "",
            note="; ".join(note_parts),
            event_time=ord_dict.get("delivery_slip_time"),
        )
        public_img = _build_public_upload_url(effective_photo_path)
        ord_plate = (ord_dict.get("assigned_vehicle_plate") or "").strip()
        ord_code = (ord_dict.get("order_code") or f"#{order_id}").strip()

        try:
            log_driver_activity(
                cur,
                user_id=None,
                username="zalo_oa_auto",
                full_name=actor,
                role_code="system",
                action="ORDER_ZALO_CARRIER_SLIP_FORWARD",
                action_detail=(
                    f"Chuyển tiếp phiếu giao B4 đơn {ord_code} từ nhóm đơn vị vận chuyển "
                    f"\"{source_group_name}\" sang nhóm khách hàng \"{dest_group_name}\" ({dest_group_id})."
                ),
                plate=ord_plate,
            )
            conn.commit()
        except Exception:
            try:
                conn.rollback()
            except Exception:
                pass
    finally:
        cur.close()
        conn.close()

    _dispatch_order_step_zalo_background(
        order_id=order_id,
        ptype="delivery_slip",
        group_id=dest_group_id,
        group_name=dest_group_name,
        message_text=msg_text,
        image_url=public_img,
        photo_path=effective_photo_path,
        plate_number=ord_plate,
        order_code=ord_code,
        actor=actor,
        existing_ocr_json=ocr_extracted if isinstance(ocr_extracted, dict) else None,
        is_test_override=bool(zalo_info.get("is_test_override")),
    )
    return {
        "status": "queued",
        "group_id": dest_group_id,
        "group_name": dest_group_name,
        "summary": f"Đã chuyển tiếp phiếu giao B4 sang nhóm khách hàng \"{dest_group_name}\".",
    }


def _dispatch_zalo_group_slip_verify_background(message_id: int) -> None:
    """Chạy kiểm tra AI phiếu cân / phiếu giao của tin nhắn nhóm Zalo OA ở luồng nền, không chặn webhook."""
    def _worker():
        acquired = _ZALO_SLIP_VERIFY_SEM.acquire(timeout=180)
        if not acquired:
            print(f"[zalo_oa_slip] Hàng đợi AI quá bận, bỏ qua tự kiểm tra tin nhắn #{message_id}")
            return
        try:
            _verify_and_complete_order_from_zalo_message(
                message_id,
                force=False,
                actor="Zalo OA Webhook (Tự động)",
            )
        except Exception as e:
            print(f"[zalo_oa_slip] Lỗi nền khi kiểm tra phiếu tin nhắn #{message_id}: {e}")
        finally:
            _ZALO_SLIP_VERIFY_SEM.release()

    threading.Thread(
        target=_worker,
        name=f"zalo-slip-verify-{message_id}",
        daemon=True,
    ).start()


class ZaloVerifySlipIn(BaseModel):
    force: bool = True


class ZaloVerifyGroupSlipsIn(BaseModel):
    limit: int = Field(default=10, ge=1, le=30)
    force: bool = False


@app.post("/api/v1/zalo-oa/chat-groups/{group_id}/messages/{message_id}/verify-slip")
def zalo_oa_verify_group_message_slip(
    group_id: str,
    message_id: int,
    body: Optional[ZaloVerifySlipIn] = Body(default=None),
    current_user: dict = Depends(require_dispatch_staff),
):
    """Kiểm tra 1 ảnh phiếu cân / phiếu giao trên nhóm Zalo OA; nếu hợp lệ và khớp đơn thì chuyển Hoàn thành."""
    gid = (group_id or "").strip()
    if not gid:
        raise HTTPException(status_code=400, detail="Thiếu mã nhóm Zalo OA")
    req = body if isinstance(body, ZaloVerifySlipIn) else ZaloVerifySlipIn()
    actor = current_user.get("full_name") or current_user.get("username") or "Điều phối"

    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute(
            "SELECT id, group_id FROM zalo_oa_group_messages WHERE id = %s AND group_id = %s LIMIT 1",
            (message_id, gid),
        )
        found = cur.fetchone()
    finally:
        cur.close()
        conn.close()
    if not found:
        raise HTTPException(status_code=404, detail="Không tìm thấy tin nhắn trong nhóm Zalo OA này")

    return _verify_and_complete_order_from_zalo_message(
        message_id,
        force=req.force,
        actor=actor,
    )


@app.post("/api/v1/zalo-oa/chat-groups/{group_id}/verify-slips")
def zalo_oa_verify_group_slips(
    group_id: str,
    body: Optional[ZaloVerifyGroupSlipsIn] = Body(default=None),
    current_user: dict = Depends(require_dispatch_staff),
):
    """Quét và kiểm tra các ảnh phiếu cân / phiếu giao gần đây trong 1 nhóm Zalo OA để tự động chốt Hoàn thành đơn."""
    gid = (group_id or "").strip()
    if not gid:
        raise HTTPException(status_code=400, detail="Thiếu mã nhóm Zalo OA")
    req = body if isinstance(body, ZaloVerifyGroupSlipsIn) else ZaloVerifyGroupSlipsIn()
    actor = current_user.get("full_name") or current_user.get("username") or "Điều phối"

    conn = get_db()
    cur = conn.cursor()
    try:
        if req.force:
            cur.execute(
                """SELECT id
                   FROM zalo_oa_group_messages
                   WHERE group_id = %s
                     AND direction = 'incoming'
                     AND (msg_type IN ('image', 'photo') OR jsonb_array_length(COALESCE(attachments, '[]'::jsonb)) > 0)
                   ORDER BY sent_at DESC, id DESC
                   LIMIT %s""",
                (gid, req.limit),
            )
        else:
            cur.execute(
                """SELECT id
                   FROM zalo_oa_group_messages
                   WHERE group_id = %s
                     AND direction = 'incoming'
                     AND (msg_type IN ('image', 'photo') OR jsonb_array_length(COALESCE(attachments, '[]'::jsonb)) > 0)
                     AND COALESCE(TRIM(slip_check_status), '') IN ('', 'error')
                   ORDER BY sent_at DESC, id DESC
                   LIMIT %s""",
                (gid, req.limit),
            )
        msg_ids = [int(r["id"]) for r in cur.fetchall()]
    finally:
        cur.close()
        conn.close()

    results = []
    completed_orders = []
    already_completed = 0
    invalid_count = 0
    unmatched_count = 0
    error_count = 0

    for mid in msg_ids:
        res = _verify_and_complete_order_from_zalo_message(
            mid,
            force=True,
            actor=actor,
        )
        st = res.get("slip_check_status")
        if st in ("skipped_outgoing", "no_image"):
            continue
        results.append(res)
        if st == "completed_order":
            completed_orders.append({
                "message_id": mid,
                "order_id": res.get("order_id"),
                "order_code": res.get("order_code"),
                "summary": res.get("summary"),
            })
        elif st == "already_completed":
            already_completed += 1
        elif st == "invalid_slip":
            invalid_count += 1
        elif st == "unmatched":
            unmatched_count += 1
        elif st == "error":
            error_count += 1

    if completed_orders:
        codes = ", ".join(str(x.get("order_code") or f"#{x.get('order_id')}") for x in completed_orders)
        summary_msg = (
            f"Đã kiểm tra {len(results)} ảnh phiếu: tự động chuyển {len(completed_orders)} đơn sang Hoàn thành ({codes})."
        )
    elif results:
        summary_msg = (
            f"Đã kiểm tra {len(results)} ảnh phiếu: {already_completed} đơn đã hoàn thành trước đó, "
            f"{unmatched_count} chưa khớp đơn, {invalid_count} không phải phiếu hợp lệ."
        )
    else:
        summary_msg = "Không có ảnh phiếu mới nào cần kiểm tra trong nhóm này."

    return {
        "success": True,
        "group_id": gid,
        "checked": len(results),
        "completed_count": len(completed_orders),
        "completed_orders": completed_orders,
        "already_completed": already_completed,
        "invalid_count": invalid_count,
        "unmatched_count": unmatched_count,
        "error_count": error_count,
        "results": results,
        "message": summary_msg,
    }


class ZaloGroupRenameIn(BaseModel):
    name: str = Field(min_length=1, max_length=255)


@app.post("/api/v1/zalo-oa/chat-groups/{group_id}/rename")
def zalo_oa_chat_group_rename(group_id: str, body: ZaloGroupRenameIn, current_user: dict = Depends(require_dispatch_staff)):
    """Đặt hoặc chỉnh sửa tên hiển thị cho nhóm hội thoại Zalo OA."""
    name = body.name.strip()
    if not name:
        raise HTTPException(status_code=400, detail="Tên nhóm không được để trống")
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute(
            "UPDATE zalo_oa_chat_groups SET name = %s, updated_at = CURRENT_TIMESTAMP WHERE group_id = %s",
            (name, group_id),
        )
        if cur.rowcount == 0:
            raise HTTPException(status_code=404, detail="Không tìm thấy nhóm hội thoại")
        cur.execute(
            "UPDATE customers SET zalo_group_name = %s WHERE zalo_group_id = %s",
            (name, group_id),
        )
        conn.commit()
    except HTTPException:
        conn.rollback()
        raise
    finally:
        cur.close()
        conn.close()
    return {"success": True, "group_id": group_id, "name": name}


class ZaloGroupMessageIn(BaseModel):
    text: str = Field(min_length=1, max_length=2000)


def _zalo_fetch_oa_chat_groups(token: str) -> list:
    """Lấy toàn bộ danh sách nhóm hội thoại (GMF) thực tế của Zalo OA qua OpenAPI v3.0."""
    proof = _zalo_appsecret_proof(token)
    headers = {"access_token": token, "appsecret_proof": proof}
    all_groups = []
    seen_ids = set()
    offset = 0
    while True:
        payload = None
        for attempt in range(_ZALO_RATE_MAX_RETRIES + 1):
            try:
                res = requests.get(
                    f"{ZALO_OPENAPI_BASE}/v3.0/oa/group/getgroupsofoa",
                    headers=headers,
                    params={"count": 50, "offset": offset},
                    timeout=20,
                )
                payload = res.json()
            except Exception as e:
                raise RuntimeError(f"Không kết nối được Zalo OpenAPI: {e}")

            err = int(payload.get("error") or 0)
            if err == -32 and attempt < _ZALO_RATE_MAX_RETRIES:
                time.sleep(_ZALO_RATE_WAIT)
                continue
            break

        err = int((payload or {}).get("error") or 0)
        if err != 0:
            msg = (payload or {}).get("message") or f"Mã lỗi {err}"
            if err in (-216, -124, -201, -14014, 401):
                raise ZaloAuthRequired(f"Token Zalo OA hết hiệu lực ({msg})")
            if err in (-32, -205) or "quota" in str(msg).lower() or "rate" in str(msg).lower():
                raise ZaloRateLimited(msg)
            raise RuntimeError(f"Zalo trả lỗi khi lấy danh sách nhóm: {msg} (mã {err})")

        data = (payload or {}).get("data") or {}
        batch = data.get("groups") or []
        total = int(data.get("total") or data.get("group_count") or 0)
        for g in batch:
            gid = str(g.get("group_id") or "").strip()
            if not gid or gid in seen_ids:
                continue
            seen_ids.add(gid)
            all_groups.append({
                "group_id": gid,
                "name": _clean(g.get("name")) or gid,
                "avatar": _clean(g.get("avatar")) or "",
                "group_link": _clean(g.get("group_link")) or "",
                "description": _clean(g.get("group_description")) or "",
                "member_count": int(g.get("total_member") or 0),
                "status": _clean(g.get("status")) or "enabled",
            })
        if not batch:
            break
        offset += len(batch)
        if (total > 0 and offset >= total) or len(all_groups) >= 2000:
            break
    return all_groups


@app.post("/api/v1/zalo-oa/chat-groups/refresh")
def zalo_oa_chat_groups_refresh(current_user: dict = Depends(require_dispatch_staff)):
    """Kết nối Zalo OA và đồng bộ trực tiếp danh sách nhóm Zalo OA thực tế về phần mềm."""
    _require_zalo_oa_enabled()
    if not _zalo_configured():
        raise HTTPException(status_code=503, detail="Máy chủ chưa cấu hình ZALO_APP_ID / ZALO_APP_SECRET")

    def _clear_dead_token():
        c_del = get_db()
        cur_del = c_del.cursor()
        try:
            cur_del.execute("DELETE FROM zalo_oa_tokens WHERE id = 1")
            c_del.commit()
        finally:
            cur_del.close()
            c_del.close()

    token = None
    try:
        token = _zalo_access_token()
    except ZaloAuthRequired:
        if _zalo_try_heal_from_crm():
            token = _zalo_access_token()
        else:
            _clear_dead_token()
            raise HTTPException(status_code=409, detail="Zalo OA chưa được kết nối. Vui lòng cấp quyền kết nối Zalo OA.")

    oa_name = ""
    oa_id = ""
    try:
        oa_info = _zalo_get("/v2.0/oa/getoa", {}, token)
        oa_name = _clean(oa_info.get("name")) or ""
        oa_id = str(oa_info.get("oa_id") or "").strip()
    except ZaloAuthRequired:
        if _zalo_try_heal_from_crm():
            token = _zalo_access_token()
            oa_info = _zalo_get("/v2.0/oa/getoa", {}, token)
            oa_name = _clean(oa_info.get("name")) or ""
            oa_id = str(oa_info.get("oa_id") or "").strip()
        else:
            _clear_dead_token()
            raise HTTPException(status_code=409, detail="Phiên kết nối Zalo OA đã hết hạn. Vui lòng cấp quyền lại.")
    except ZaloRateLimited as rate_err:
        raise HTTPException(status_code=503, detail=f"Zalo OA đang giới hạn lượt gọi API ({rate_err}). Vui lòng thử lại sau ít phút.")
    except Exception as e:
        raise HTTPException(status_code=502, detail=f"Không kiểm tra được kết nối Zalo OA: {e}")

    try:
        live_groups = _zalo_fetch_oa_chat_groups(token)
    except ZaloAuthRequired:
        _clear_dead_token()
        raise HTTPException(status_code=409, detail="Cần cấp quyền kết nối Zalo OA để đọc danh sách nhóm.")
    except ZaloRateLimited as rate_err:
        raise HTTPException(status_code=503, detail=f"Zalo OA đang giới hạn lượt gọi API ({rate_err}).")
    except Exception as e:
        raise HTTPException(status_code=502, detail=str(e))

    conn = get_db()
    cur = conn.cursor()
    try:
        live_ids = []
        total_members = 0
        for g in live_groups:
            live_ids.append(g["group_id"])
            total_members += int(g.get("member_count") or 0)
            cur.execute(
                """INSERT INTO zalo_oa_chat_groups
                       (group_id, name, type, member_count, avatar, group_link, description, status, updated_at)
                   VALUES (%s, %s, 'oa_group', %s, %s, %s, %s, %s, CURRENT_TIMESTAMP)
                   ON CONFLICT (group_id) DO UPDATE SET
                       name = EXCLUDED.name,
                       type = 'oa_group',
                       member_count = EXCLUDED.member_count,
                       avatar = EXCLUDED.avatar,
                       group_link = EXCLUDED.group_link,
                       description = EXCLUDED.description,
                       status = EXCLUDED.status,
                       updated_at = CURRENT_TIMESTAMP""",
                (
                    g["group_id"],
                    g["name"],
                    g["member_count"],
                    g["avatar"],
                    g["group_link"],
                    g["description"],
                    g["status"],
                ),
            )
            # Giữ nguyên tên nhóm đã lưu cho khách (từ Excel / nhập tay), chỉ điền khi đang trống
            cur.execute(
                """UPDATE customers SET zalo_group_name = %s
                   WHERE zalo_group_id = %s AND COALESCE(TRIM(zalo_group_name), '') = ''""",
                (g["name"], g["group_id"]),
            )
            if g["name"] and g["name"] != g["group_id"]:
                cur.execute(
                    """UPDATE customers
                       SET zalo_group_id = %s, zalo_group_name = %s
                       WHERE COALESCE(TRIM(zalo_group_id), '') = ''
                         AND LOWER(TRIM(COALESCE(zalo_group_name, ''))) = LOWER(TRIM(%s))""",
                    (g["group_id"], g["name"], g["name"]),
                )

        # Đồng bộ chuẩn danh sách nhóm Zalo OA: dọn các nhóm cũ không còn thuộc OA và không gắn khách hàng / ĐVVC nào
        if live_ids:
            cur.execute(
                """DELETE FROM zalo_oa_chat_groups
                   WHERE NOT (group_id = ANY(%s))
                     AND NOT EXISTS (
                         SELECT 1 FROM customers c
                         WHERE c.zalo_group_id = zalo_oa_chat_groups.group_id AND c.is_active = TRUE
                     )
                     AND NOT EXISTS (
                         SELECT 1 FROM carrier_zalo_groups cz
                         WHERE cz.group_id = zalo_oa_chat_groups.group_id
                     )""",
                (live_ids,),
            )
        else:
            cur.execute(
                """DELETE FROM zalo_oa_chat_groups
                   WHERE NOT EXISTS (
                       SELECT 1 FROM customers c
                       WHERE c.zalo_group_id = zalo_oa_chat_groups.group_id AND c.is_active = TRUE
                   )
                     AND NOT EXISTS (
                         SELECT 1 FROM carrier_zalo_groups cz
                         WHERE cz.group_id = zalo_oa_chat_groups.group_id
                     )"""
            )
        cur.execute(
            """SELECT COUNT(*) AS cnt FROM customers
               WHERE is_active = TRUE
                 AND COALESCE(source, 'manual') <> 'zalo_oa'
                 AND zalo_group_id IS NOT NULL
                 AND TRIM(zalo_group_id) <> ''"""
        )
        linked_customers = int((cur.fetchone() or {}).get("cnt") or 0)
        conn.commit()
        saved_groups = _zalo_query_saved_chat_groups(cur)
        stats = {
            "groups": len(live_groups),
            "named": sum(1 for g in live_groups if g.get("name")),
            "members": total_members,
            "linked_customers": linked_customers,
        }
        return {
            "success": True,
            "oa_id": oa_id,
            "oa_name": oa_name,
            "stats": stats,
            "groups": saved_groups,
        }
    except Exception as e:
        conn.rollback()
        raise HTTPException(status_code=500, detail=f"Lỗi lưu danh sách nhóm Zalo OA: {e}")
    finally:
        cur.close()
        conn.close()


def _public_base_url() -> str:
    explicit = os.getenv("PUBLIC_BASE_URL", "").strip().rstrip("/")
    if explicit:
        return explicit
    parsed = urlsplit(ZALO_REDIRECT_URI or "")
    if parsed.scheme and parsed.netloc:
        return f"{parsed.scheme}://{parsed.netloc}".rstrip("/")
    return "https://saomai-api.type.vn"


def _build_public_upload_url(path: Optional[str]) -> str:
    raw = (path or "").strip()
    if not raw:
        return ""
    if raw.startswith("http://") or raw.startswith("https://"):
        return raw
    return f"{_public_base_url()}/{raw.lstrip('/')}"


def _normalize_order_photo_type(raw_type: Optional[str]) -> str:
    ptype = (raw_type or "").strip().lower()
    if ptype in ("pump_before", "pump_slip_before", "factory_in", "enter_factory", "vao_nha_may", "b1"):
        return "pump_slip_before"
    if ptype in ("weigh", "weigh_slip", "factory_out", "leave_factory", "ra_nha_may", "b2"):
        return "weigh_slip"
    if ptype in ("arrival", "arrival_photo", "site_arrival", "arrive_site", "den_cong_trinh", "b3"):
        return "arrival_photo"
    if ptype in ("delivery", "delivery_slip", "delivery_done", "handover", "giao_hang_xong", "b4"):
        return "delivery_slip"
    return ptype


def _validate_delivery_step_sequence(existing: dict, ptype: str) -> Optional[str]:
    """Kiểm tra bắt buộc trình tự 4 bước giao hàng: B1 -> B2 -> B3 -> B4.
    Trả về thông báo lỗi tiếng Việt nếu tài xế bỏ qua bước trước đó, ngược lại trả None.
    Cho phép chụp lại bước đã hoàn thành hoặc bước kế tiếp hợp lệ.
    """
    if ptype not in DELIVERY_STEP_SEQUENCE:
        return None
    step_idx = DELIVERY_STEP_SEQUENCE.index(ptype)
    if step_idx == 0:
        return None
    for prev_idx in range(step_idx):
        prev_type = DELIVERY_STEP_SEQUENCE[prev_idx]
        prev_meta = DELIVERY_STEP_META[prev_type]
        if not (existing.get(prev_meta["photo_col"]) or "").strip():
            cur_meta = DELIVERY_STEP_META[ptype]
            return (
                f"Vui lòng hoàn thành {prev_meta['title']} (chụp {prev_meta['doc_label']}) "
                f"trước khi thực hiện {cur_meta['title']} (chụp {cur_meta['doc_label']})."
            )
    return None


def _evaluate_order_photo_geo_warning(
    existing: dict,
    ptype: str,
    gps_lat: float,
    gps_lng: float,
) -> Optional[str]:
    """Đánh giá khoảng cách GPS lúc chụp so với bán kính Nơi nhận / Điểm giao.
    KHÔNG chặn tài xế gửi ảnh hay chuyển bước; chỉ trả về chuỗi cảnh báo nếu vượt quá bán kính
    hoặc đơn chưa khai báo tọa độ điểm để app thông báo và Điều phối theo dõi.
    """
    if ptype not in DELIVERY_STEP_SEQUENCE:
        return None

    pickup_lat = _as_float(existing.get("pickup_lat"))
    pickup_lng = _as_float(existing.get("pickup_lng"))
    pickup_radius = max(int(existing.get("pickup_radius_m") or DEFAULT_ORDER_POINT_RADIUS_M), 1000)

    delivery_lat = _as_float(existing.get("delivery_lat"))
    delivery_lng = _as_float(existing.get("delivery_lng"))
    delivery_radius = max(int(existing.get("delivery_radius_m") or DEFAULT_ORDER_POINT_RADIUS_M), 1000)

    p_label = ORDER_PHOTO_GEO_LABELS.get(ptype, ptype)

    if ptype == "pump_slip_before":
        if pickup_lat is None or pickup_lng is None:
            return "Đơn hàng chưa có tọa độ Nơi nhận hàng để đối chiếu bán kính GPS."
        dist_to_target = round(haversine_distance(gps_lat, gps_lng, pickup_lat, pickup_lng))
        if dist_to_target > pickup_radius:
            return (
                f"Vị trí chụp ảnh ({p_label}) cách Nơi nhận hàng {dist_to_target}m, "
                f"vượt quá bán kính cho phép ({pickup_radius}m)."
            )
        return None

    if ptype in ("arrival_photo", "delivery_slip"):
        if delivery_lat is None or delivery_lng is None:
            return "Đơn hàng chưa có tọa độ Điểm giao hàng để đối chiếu bán kính GPS."
        dist_to_target = round(haversine_distance(gps_lat, gps_lng, delivery_lat, delivery_lng))
        if dist_to_target > delivery_radius:
            return (
                f"Vị trí chụp ảnh ({p_label}) cách Điểm giao hàng {dist_to_target}m, "
                f"vượt quá bán kính cho phép ({delivery_radius}m)."
            )
        return None

    if ptype == "weigh_slip":
        has_pickup = pickup_lat is not None and pickup_lng is not None
        has_delivery = delivery_lat is not None and delivery_lng is not None
        if not has_pickup and not has_delivery:
            return "Đơn hàng chưa có tọa độ Nơi nhận hàng hoặc Điểm giao hàng để đối chiếu Phiếu cân."

        dist_pickup = round(haversine_distance(gps_lat, gps_lng, pickup_lat, pickup_lng)) if has_pickup else None
        dist_delivery = round(haversine_distance(gps_lat, gps_lng, delivery_lat, delivery_lng)) if has_delivery else None
        matched_pickup = has_pickup and (dist_pickup <= pickup_radius)
        matched_delivery = has_delivery and (dist_delivery <= delivery_radius)

        if not matched_pickup and not matched_delivery:
            err_parts = []
            if has_pickup:
                err_parts.append(f"cách Nơi nhận hàng {dist_pickup}m (cho phép {pickup_radius}m)")
            if has_delivery:
                err_parts.append(f"cách Điểm giao hàng {dist_delivery}m (cho phép {delivery_radius}m)")
            return f"Vị trí chụp ảnh ({p_label}) {', và '.join(err_parts)}, vượt quá bán kính cho phép."
        return None

    return None


def _lookup_customer_zalo_info(cur, customer_code: Optional[str]) -> dict:
    code_clean = (customer_code or "").strip()
    if not code_clean:
        return {"group_id": "", "group_name": "", "customer_name": ""}
    cur.execute(
        """SELECT code, name, zalo_group_id, zalo_group_name
           FROM customers
           WHERE is_active = TRUE
             AND (
                 LOWER(TRIM(COALESCE(code, ''))) = LOWER(TRIM(%s))
                 OR LOWER(TRIM(COALESCE(name, ''))) = LOWER(TRIM(%s))
             )
           ORDER BY
             (CASE WHEN NULLIF(TRIM(COALESCE(zalo_group_id, '')), '') IS NOT NULL THEN 0 ELSE 1 END),
             (CASE WHEN LOWER(TRIM(COALESCE(code, ''))) = LOWER(TRIM(%s)) THEN 0 ELSE 1 END),
             id ASC
           LIMIT 1""",
        (code_clean, code_clean, code_clean),
    )
    row = cur.fetchone()
    if not row:
        return {"group_id": "", "group_name": "", "customer_name": ""}
    gid = (row.get("zalo_group_id") or "").strip()
    gname = (row.get("zalo_group_name") or "").strip()
    cname = (row.get("name") or row.get("code") or "").strip()
    if not gid and gname:
        cur.execute(
            """SELECT group_id, name FROM zalo_oa_chat_groups
               WHERE LOWER(TRIM(COALESCE(name, ''))) = LOWER(TRIM(%s))
               LIMIT 1""",
            (gname,),
        )
        g_row = cur.fetchone()
        if g_row:
            gid = (g_row.get("group_id") or "").strip()
            gname = (g_row.get("name") or gname).strip()
    return {"group_id": gid, "group_name": gname, "customer_name": cname}


def _resolve_order_zalo_group(cur, order_row: dict) -> dict:
    """Xác định nhóm Zalo OA (group_id, group_name, customer_name) của đơn hàng."""
    explicit_gid = (order_row.get("customer_group_id") or "").strip()
    cust_code = (order_row.get("customer_code") or "").strip()
    cust_info = _lookup_customer_zalo_info(cur, cust_code)
    customer_name = cust_info.get("customer_name") or cust_code

    test_gid = (ZALO_OA_ORDER_TEST_GROUP_ID or "").strip()
    if test_gid:
        test_gname = (ZALO_OA_ORDER_TEST_GROUP_NAME or "").strip()
        if not test_gname:
            try:
                cur.execute(
                    "SELECT name FROM zalo_oa_chat_groups WHERE group_id = %s LIMIT 1",
                    (test_gid,),
                )
                g_row = cur.fetchone()
                if g_row:
                    test_gname = (g_row.get("name") or "").strip()
            except Exception:
                pass
        return {
            "group_id": test_gid,
            "group_name": test_gname or test_gid,
            "customer_name": customer_name,
            "is_test_override": True,
        }

    if explicit_gid:
        gname = cust_info.get("group_name") or ""
        if not gname:
            try:
                cur.execute(
                    "SELECT name FROM zalo_oa_chat_groups WHERE group_id = %s LIMIT 1",
                    (explicit_gid,),
                )
                g_row = cur.fetchone()
                if g_row:
                    gname = (g_row.get("name") or "").strip()
            except Exception:
                pass
        return {
            "group_id": explicit_gid,
            "group_name": gname,
            "customer_name": customer_name,
        }

    return {
        "group_id": cust_info.get("group_id") or "",
        "group_name": cust_info.get("group_name") or "",
        "customer_name": customer_name,
    }


def _format_odo_display(val: Optional[float]) -> str:
    if val is None:
        return ""
    try:
        f = float(val)
        if f <= 0:
            return ""
        if abs(f - round(f)) < 1e-6:
            return f"{int(round(f)):,}".replace(",", ".")
        return f"{f:,.1f}".replace(",", ".")
    except Exception:
        return ""


VN_TIMEZONE = timezone(timedelta(hours=7))


def _get_local_timezone():
    return datetime.now().astimezone().tzinfo or VN_TIMEZONE


def _coerce_datetime_to_vn(
    value,
    *,
    naive_tz=None,
) -> Optional[datetime]:
    """Chuẩn hóa datetime (hoặc chuỗi ISO) về múi giờ Việt Nam (UTC+7).

    - Giá trị đã có tzinfo (TIMESTAMPTZ từ PostgreSQL hoặc ISO có offset): quy đổi thẳng về UTC+7.
    - Giá trị naive (không có tzinfo, VD cột TIMESTAMP cũ hoặc datetime cục bộ):
      gắn múi giờ cục bộ của máy chủ trước khi quy đổi về UTC+7 để tránh cộng dồn +7 giờ.
    """
    if value is None:
        return None
    dt = value
    if isinstance(dt, str):
        raw = dt.strip()
        if not raw:
            return None
        try:
            dt = datetime.fromisoformat(raw.replace("Z", "+00:00"))
        except Exception:
            return None
    if not isinstance(dt, datetime):
        return None
    if dt.tzinfo is None:
        assumed_tz = naive_tz or _get_local_timezone()
        return dt.replace(tzinfo=assumed_tz).astimezone(VN_TIMEZONE)
    return dt.astimezone(VN_TIMEZONE)


def _format_order_step_zalo_message(
    order_row: dict,
    ptype: str,
    actor: str,
    *,
    customer_name: str = "",
    product_name: str = "",
    odo_km: Optional[float] = None,
    tonnage: Optional[float] = None,
    slip_code: Optional[str] = None,
    note: Optional[str] = None,
    event_time: Optional[datetime] = None,
) -> str:
    """Tạo nội dung bản tin chuẩn thống nhất đẩy về nhóm Zalo OA cho cả 4 bước giao hàng."""
    meta = DELIVERY_STEP_META.get(ptype) or {
        "title": ORDER_PHOTO_GEO_LABELS.get(ptype, ptype),
        "doc_label": "Ảnh chứng từ",
    }
    ts = _coerce_datetime_to_vn(event_time) or datetime.now(VN_TIMEZONE)
    time_str = ts.strftime("%H:%M %d/%m/%Y")

    order_code = (order_row.get("order_code") or f"#{order_row.get('id', '')}").strip()
    plate = (order_row.get("assigned_vehicle_plate") or "").strip() or "Chưa gắn xe"
    driver = (actor or "").strip() or "Tài xế"
    cust_disp = (customer_name or order_row.get("customer_code") or "").strip()
    prod_parts = [
        p for p in (
            (product_name or "").strip(),
            (order_row.get("product_detail") or "").strip(),
        )
        if p
    ]
    prod_disp = " - ".join(dict.fromkeys(prod_parts))
    pickup_addr = (order_row.get("pickup_address") or "").strip()
    delivery_addr = (order_row.get("delivery_address") or "").strip()

    lines = [
        f"[CẬP NHẬT GIAO HÀNG - {meta['title']}]",
        f"- Mã lệnh: {order_code}",
        f"- Xe / Tài xế: {plate} | {driver}",
    ]
    if cust_disp:
        lines.append(f"- Khách hàng: {cust_disp}")
    if prod_disp:
        lines.append(f"- Hàng hóa: {prod_disp}")
    if pickup_addr:
        lines.append(f"- Nơi nhận: {pickup_addr}")
    if delivery_addr:
        lines.append(f"- Công trình / Điểm giao: {delivery_addr}")
    lines.append(f"- Chứng từ: {meta['doc_label']}")

    if ptype in ("pump_slip_before", "arrival_photo"):
        odo_text = _format_odo_display(odo_km)
        if odo_text:
            lines.append(f"- Chỉ số Km đồng hồ taplo (ODO): {odo_text} km")
    elif ptype == "weigh_slip":
        if tonnage is not None:
            try:
                t_val = float(tonnage)
                if t_val >= 500:
                    tons_conv = round(t_val / 1000.0, 3)
                    kg_str = f"{int(round(t_val)):,}".replace(",", ".")
                    lines.append(f"- Khối lượng phiếu cân: {tons_conv:g} tấn ({kg_str} kg)")
                elif t_val > 0:
                    lines.append(f"- Khối lượng phiếu cân: {t_val:g} tấn")
            except Exception:
                pass
        if (slip_code or "").strip():
            lines.append(f"- Mã phiếu cân: {(slip_code or '').strip()}")

    if (note or "").strip():
        lines.append(f"- Ghi chú: {(note or '').strip()}")
    lines.append(f"- Thời gian ghi nhận: {time_str}")
    return "\n".join(lines)


def _zalo_send_group_photo_message(
    group_id: str,
    text: str,
    image_url: Optional[str] = None,
) -> dict:
    """Gửi tin nhắn kèm ảnh chứng từ từ Zalo OA vào nhóm chat GMF (/v3.0/oa/group/message)."""
    if not _is_zalo_oa_enabled():
        return {
            "ok": False,
            "disabled": True,
            "error": "Tính năng kết nối Zalo OA đang tắt, không thể gửi tin nhắn lên nhóm Zalo OA.",
        }
    token = _zalo_access_token()
    headers = {
        "access_token": token,
        "appsecret_proof": _zalo_appsecret_proof(token),
        "Content-Type": "application/json",
    }
    clean_text = (text or "").strip()[:2000]
    clean_img = (image_url or "").strip()

    msg_obj: dict = {"text": clean_text}
    if clean_img.startswith("https://") or clean_img.startswith("http://"):
        msg_obj["attachment"] = {
            "type": "template",
            "payload": {
                "template_type": "media",
                "elements": [
                    {
                        "media_type": "image",
                        "url": clean_img,
                    }
                ],
            },
        }

    res = requests.post(
        f"{ZALO_OPENAPI_BASE}/v3.0/oa/group/message",
        headers=headers,
        data=json.dumps({"recipient": {"group_id": group_id}, "message": msg_obj}),
        timeout=25,
    )
    data = res.json()
    err_code = data.get("error", 0)
    if err_code in (-216, -124, -14014):
        raise ZaloAuthRequired(data.get("message") or "Access token Zalo không hợp lệ")
    if err_code == 0:
        try:
            sent_msg_id = str((data.get("data") or {}).get("message_id") or "").strip() or None
            atts = (
                [{"type": "image", "url": clean_img, "thumbnail": clean_img}]
                if "attachment" in msg_obj and clean_img
                else []
            )
            _save_zalo_group_message(
                group_id=group_id,
                event_name="oa_send_group_image" if atts else "oa_send_group_text",
                direction="outgoing",
                zalo_msg_id=sent_msg_id,
                sender_name="Zalo OA Sao Mai",
                msg_type="image" if atts else "text",
                text_content=clean_text,
                attachments=atts,
                sent_at=datetime.now(VN_TIMEZONE),
                raw_payload={"api_response": data, "mode": "media" if atts else "text"},
            )
        except Exception:
            pass
        return {"ok": True, "mode": "media" if "attachment" in msg_obj else "text", "data": data}

    # Nếu gửi media attachment lỗi (ví dụ URL nội bộ không public), thử fallback kèm đường dẫn ảnh
    if "attachment" in msg_obj:
        fallback_text = f"{clean_text}\n- Ảnh chứng từ: {clean_img}"[:2000]
        res_fb = requests.post(
            f"{ZALO_OPENAPI_BASE}/v3.0/oa/group/message",
            headers=headers,
            data=json.dumps({"recipient": {"group_id": group_id}, "message": {"text": fallback_text}}),
            timeout=20,
        )
        data_fb = res_fb.json()
        if data_fb.get("error", 0) == 0:
            try:
                sent_msg_id = str((data_fb.get("data") or {}).get("message_id") or "").strip() or None
                _save_zalo_group_message(
                    group_id=group_id,
                    event_name="oa_send_group_text",
                    direction="outgoing",
                    zalo_msg_id=sent_msg_id,
                    sender_name="Zalo OA Sao Mai",
                    msg_type="text",
                    text_content=fallback_text,
                    attachments=[],
                    sent_at=datetime.now(VN_TIMEZONE),
                    raw_payload={"api_response": data_fb, "mode": "text_fallback"},
                )
            except Exception:
                pass
            return {
                "ok": True,
                "mode": "text_fallback",
                "warning": f"Gửi ảnh dạng liên kết (Zalo media mã {err_code}: {data.get('message')})",
                "data": data_fb,
            }
    return {
        "ok": False,
        "error": f"Zalo trả lỗi: {data.get('message')} (mã {err_code})",
        "data": data,
    }


def _update_order_zalo_push_result(
    order_id: int,
    ptype: str,
    status_val: str,
    error_msg: Optional[str] = None,
    sent_now: bool = False,
) -> None:
    if ptype not in DELIVERY_STEP_SEQUENCE:
        return
    conn = None
    cur = None
    try:
        conn = get_db()
        cur = conn.cursor()
        if sent_now:
            cur.execute(
                f"""UPDATE orders
                    SET {ptype}_zalo_status = %s,
                        {ptype}_zalo_sent_at = CURRENT_TIMESTAMP,
                        {ptype}_zalo_error = %s
                    WHERE id = %s""",
                (status_val, error_msg, order_id),
            )
        else:
            cur.execute(
                f"""UPDATE orders
                    SET {ptype}_zalo_status = %s,
                        {ptype}_zalo_error = %s
                    WHERE id = %s""",
                (status_val, error_msg, order_id),
            )
        conn.commit()
    except Exception as e:
        print(f"[zalo_oa] Không cập nhật được trạng thái đẩy Zalo đơn #{order_id} ({ptype}): {e}")
        if conn:
            try:
                conn.rollback()
            except Exception:
                pass
    finally:
        if cur:
            cur.close()
        if conn:
            conn.close()


ORDER_SLIP_OCR_STEP_TYPES = ("weigh_slip", "delivery_slip")


def _save_order_slip_ocr_result(
    order_id: int,
    ptype: str,
    ocr_result: dict,
    *,
    actor: str = "AI OCR Phiếu giao hàng",
) -> None:
    if ptype not in ORDER_SLIP_OCR_STEP_TYPES:
        return
    extracted = ocr_result.get("extracted")
    if not isinstance(extracted, dict):
        return
    summary_txt = str(ocr_result.get("summary") or "").strip()[:500]
    conn = None
    cur = None
    emitted_event = None
    try:
        conn = get_db()
        cur = conn.cursor()
        if ptype == "weigh_slip":
            ai_slip_code = (extracted.get("slip_number") or "").strip()[:100] or None
            ai_net_tons = (
                normalize_tonnage_to_tons(extracted.get("net_weight_tons"))
                if extracted.get("readable")
                else None
            )
            cur.execute(
                """UPDATE orders
                   SET weigh_slip_ocr_json = %s::jsonb,
                       weigh_slip_ocr_summary = %s,
                       weigh_slip_code = COALESCE(NULLIF(TRIM(COALESCE(weigh_slip_code, '')), ''), %s),
                       weigh_slip_tonnage = COALESCE(NULLIF(weigh_slip_tonnage, 0), %s),
                       updated_at = CURRENT_TIMESTAMP
                   WHERE id = %s""",
                (
                    json.dumps(extracted, ensure_ascii=False),
                    summary_txt or None,
                    ai_slip_code,
                    ai_net_tons,
                    order_id,
                ),
            )
        else:
            cur.execute("SELECT * FROM orders WHERE id = %s LIMIT 1", (order_id,))
            ord_row = cur.fetchone()
            if isinstance(ord_row, dict):
                reconcile_res = apply_slip_ocr_to_order(
                    cur,
                    ord_row,
                    extracted,
                    doc_kind="delivery_slip",
                    ocr_summary=summary_txt or None,
                    force_overwrite_ocr=True,
                    find_vehicle_fn=_find_vehicle,
                )
                if reconcile_res.get("updated_fields") or reconcile_res.get("warnings"):
                    ord_code = str(ord_row.get("order_code") or f"#{order_id}")
                    plate_val = str(
                        reconcile_res.get("changes", {}).get("assigned_vehicle_plate", {}).get("after")
                        or ord_row.get("assigned_vehicle_plate")
                        or ""
                    )
                    detail_txt = (
                        f"Rà soát phiếu giao hàng B4 đơn {ord_code}: "
                        f"{reconcile_res.get('reconcile_summary') or 'đã đối chiếu'}"
                    )
                    try:
                        log_driver_activity(
                            cur,
                            user_id=None,
                            username="slip_ocr_auto",
                            full_name=actor,
                            role_code="system",
                            action="ORDER_SLIP_OCR_RECONCILE",
                            action_detail=detail_txt,
                            plate=plate_val,
                        )
                    except Exception:
                        pass
                    if reconcile_res.get("updated_fields"):
                        emitted_event = {
                            "order_id": order_id,
                            "order_code": ord_code,
                            "plate_number": plate_val,
                            "status": ord_row.get("status"),
                            "source": "app_step4_slip_ocr",
                            "updated_fields": reconcile_res.get("updated_fields") or [],
                        }
            else:
                cur.execute(
                    f"""UPDATE orders
                        SET {ptype}_ocr_json = %s::jsonb,
                            {ptype}_ocr_summary = %s,
                            updated_at = CURRENT_TIMESTAMP
                        WHERE id = %s""",
                    (
                        json.dumps(extracted, ensure_ascii=False),
                        summary_txt or None,
                        order_id,
                    ),
                )
        conn.commit()
        invalidate_microcache("orders", "reports_summary")
    except Exception as e:
        print(f"[order_slip_ocr] Không lưu được kết quả OCR {ptype} đơn #{order_id}: {e}")
        if conn:
            try:
                conn.rollback()
            except Exception:
                pass
    finally:
        if cur:
            cur.close()
        if conn:
            conn.close()

    if emitted_event is not None:
        try:
            _emit_event("order_updated", emitted_event)
        except Exception:
            pass


def _compose_zalo_message_with_ocr(base_message: str, ocr_section: str) -> str:
    clean_base = (base_message or "").strip()
    clean_ocr = (ocr_section or "").strip()
    if not clean_ocr:
        return clean_base[:2000]
    combined = f"{clean_base}\n{clean_ocr}" if clean_base else clean_ocr
    if len(combined) <= 2000:
        return combined
    # Bảo toàn tối đa nội dung gốc + phần OCR không vượt giới hạn 2000 ký tự của Zalo OA
    allowed_ocr = max(120, 2000 - len(clean_base) - 4)
    return f"{clean_base}\n{clean_ocr[:allowed_ocr].rstrip()}..."[:2000]


def _enrich_order_zalo_message_with_slip_ocr(
    *,
    order_id: int,
    ptype: str,
    base_message: str,
    photo_path: Optional[str],
    plate_number: Optional[str] = None,
    order_code: Optional[str] = None,
    actor: Optional[str] = None,
    existing_ocr_json: Optional[dict] = None,
) -> tuple[str, Optional[dict]]:
    """
    Chạy AI Vision OCR đọc ảnh Phiếu cân / Biên bản giao hàng (B2 & B4)
    rồi nối nội dung trích xuất vào tin nhắn Zalo gửi nhóm cho khách hàng đối chiếu.
    Luôn fallback an toàn về base_message nếu AI lỗi để không cản trở gửi ảnh.
    """
    if ptype not in ORDER_SLIP_OCR_STEP_TYPES:
        return base_message, None

    # Tái sử dụng kết quả OCR đã lưu nếu có (dùng khi bấm Gửi lại Zalo)
    if isinstance(existing_ocr_json, dict) and existing_ocr_json.get("readable"):
        cached_section = format_slip_ocr_for_zalo(existing_ocr_json)
        if cached_section:
            return _compose_zalo_message_with_ocr(base_message, cached_section), existing_ocr_json

    if not (photo_path or "").strip():
        return base_message, None

    meta = DELIVERY_STEP_META.get(ptype) or {}
    step_label = f"{meta.get('title', ptype)} ({meta.get('doc_label', 'Phiếu cân')})"
    try:
        ocr_res = run_order_slip_ocr(
            get_db=get_db,
            upload_dir=UPLOAD_DIR,
            photo_url=photo_path,
            plate_number=plate_number,
            order_code=order_code,
            step_label=step_label,
            triggered_by=actor or "Hệ thống tự động",
        )
        if ocr_res.get("success"):
            _save_order_slip_ocr_result(order_id, ptype, ocr_res)
            zalo_section = (ocr_res.get("zalo_section") or "").strip()
            if zalo_section:
                print(
                    f"[order_slip_ocr] Đã đọc AI OCR {ptype} đơn #{order_id} "
                    f"(readable={ocr_res.get('readable')}, summary={ocr_res.get('summary')})"
                )
                return _compose_zalo_message_with_ocr(base_message, zalo_section), ocr_res.get("extracted")
            extracted = ocr_res.get("extracted")
            if isinstance(extracted, dict):
                return base_message, extracted
        else:
            print(
                f"[order_slip_ocr] AI OCR {ptype} đơn #{order_id} không thành công: "
                f"{ocr_res.get('message')}"
            )
    except Exception as ocr_err:
        print(f"[order_slip_ocr] Lỗi ngoại lệ khi AI OCR {ptype} đơn #{order_id}: {ocr_err}")

    return base_message, None


def _dispatch_order_slip_ocr_only_background(
    *,
    order_id: int,
    ptype: str,
    photo_path: str,
    plate_number: Optional[str] = None,
    order_code: Optional[str] = None,
    actor: Optional[str] = None,
) -> None:
    """Chạy OCR rà soát phiếu giao hàng B4 ở luồng nền kể cả khi Zalo OA tắt hoặc chưa gắn group_id."""
    if ptype not in ORDER_SLIP_OCR_STEP_TYPES or not (photo_path or "").strip():
        return

    def _ocr_worker():
        try:
            meta = DELIVERY_STEP_META.get(ptype) or {}
            step_label = f"{meta.get('title', ptype)} ({meta.get('doc_label', 'Phiếu giao')})"
            ocr_res = run_order_slip_ocr(
                get_db=get_db,
                upload_dir=UPLOAD_DIR,
                photo_url=photo_path,
                plate_number=plate_number,
                order_code=order_code,
                step_label=step_label,
                triggered_by=actor or "Hệ thống tự động",
            )
            if ocr_res.get("success"):
                _save_order_slip_ocr_result(order_id, ptype, ocr_res)
                print(
                    f"[order_slip_ocr] Đã rà soát OCR độc lập {ptype} đơn #{order_id} "
                    f"(readable={ocr_res.get('readable')}, summary={ocr_res.get('summary')})"
                )
        except Exception as ocr_err:
            print(f"[order_slip_ocr] Lỗi OCR độc lập {ptype} đơn #{order_id}: {ocr_err}")

    threading.Thread(
        target=_ocr_worker,
        name=f"order-slip-ocr-{order_id}",
        daemon=True,
    ).start()


def _prepare_delivery_slip_zalo_image_url(
    *,
    order_id: int,
    photo_path: Optional[str],
    fallback_image_url: str,
    ocr_extracted: Optional[dict] = None,
    order_row: Optional[dict] = None,
) -> str:
    """
    Tạo bản sao ảnh phiếu giao hàng Bước 4 có đóng dấu watermark (Số tấn, Thời điểm giao, GPS, Địa chỉ)
    ngay trước khi gửi lên nhóm Zalo OA. Giữ nguyên tệp ảnh gốc để phục vụ OCR lại & lưu trữ.
    Luôn fallback an toàn về fallback_image_url nếu thiếu tệp hoặc có lỗi xử lý ảnh.
    """
    src_file = resolve_local_upload_file(UPLOAD_DIR, photo_path)
    if not src_file:
        return fallback_image_url

    row = order_row if isinstance(order_row, dict) else None
    if row is None:
        conn = None
        cur = None
        try:
            conn = get_db()
            cur = conn.cursor()
            cur.execute(
                """SELECT delivery_slip_time, delivery_slip_gps_captured_at,
                          delivery_slip_gps_lat, delivery_slip_gps_lng, delivery_slip_gps_accuracy,
                          delivery_address, weigh_slip_tonnage, cargo_weight_tons, delivery_slip_ocr_json
                   FROM orders
                   WHERE id = %s
                   LIMIT 1""",
                (order_id,),
            )
            fetched = cur.fetchone()
            if isinstance(fetched, dict):
                row = fetched
        except Exception as db_err:
            print(f"[slip_watermark] Không đọc được thông tin đơn #{order_id} để watermark: {db_err}")
        finally:
            if cur:
                cur.close()
            if conn:
                conn.close()

    eff_ocr = ocr_extracted
    if not isinstance(eff_ocr, dict) and isinstance((row or {}).get("delivery_slip_ocr_json"), dict):
        eff_ocr = row["delivery_slip_ocr_json"]

    tonnage_tons = resolve_delivery_slip_tonnage_tons(
        ocr_extracted=eff_ocr if isinstance(eff_ocr, dict) else None,
        weigh_slip_tonnage=(row or {}).get("weigh_slip_tonnage"),
        cargo_weight_tons=(row or {}).get("cargo_weight_tons"),
    )
    delivered_at_vn = _coerce_datetime_to_vn(
        (row or {}).get("delivery_slip_time") or (row or {}).get("delivery_slip_gps_captured_at")
    )
    gps_lat = (row or {}).get("delivery_slip_gps_lat")
    gps_lng = (row or {}).get("delivery_slip_gps_lng")
    gps_acc = (row or {}).get("delivery_slip_gps_accuracy")
    delivery_address = (row or {}).get("delivery_address")

    try:
        wm_info = watermark_delivery_slip_image(
            src_file,
            tonnage_tons=tonnage_tons,
            delivered_at=delivered_at_vn,
            gps_lat=gps_lat,
            gps_lng=gps_lng,
            gps_accuracy=gps_acc,
            delivery_address=delivery_address,
            ocr_extracted=eff_ocr if isinstance(eff_ocr, dict) else None,
        )
        wm_abs = os.path.realpath(wm_info["output_path"])
        upload_base = os.path.realpath(UPLOAD_DIR)
        rel_path = os.path.relpath(wm_abs, upload_base).replace(os.sep, "/")
        if rel_path.startswith(".."):
            return fallback_image_url
        wm_url = f"{_build_public_upload_url(f'/uploads/{rel_path}')}?v={int(time.time())}"
        print(
            f"[slip_watermark] Đã đóng dấu ảnh B4 đơn #{order_id}: "
            f"Số tấn={wm_info['tonnage_label']} | TG={wm_info['delivered_at_label']} | "
            f"GPS={wm_info['gps_label']} | Địa chỉ={wm_info['address_label']} -> {rel_path}"
        )
        return wm_url
    except Exception as wm_err:
        print(f"[slip_watermark] Lỗi watermark ảnh B4 đơn #{order_id}: {wm_err}")
        return fallback_image_url


def _validate_delivery_slip_for_customer_zalo(
    *,
    group_id: str,
    ocr_extracted: Optional[dict],
    order_code: Optional[str] = None,
    plate_number: Optional[str] = None,
    is_test_override: bool = False,
) -> tuple[bool, str, str]:
    """Chặn tuyệt đối gửi phiếu giao Bước 4 lên bất kỳ nhóm Zalo OA nào nếu không xác định chắc chắn đơn hàng / khách hàng đích."""
    gid = (group_id or "").strip()
    if not gid:
        return (
            False,
            "skipped_no_group",
            "Đơn hàng / Khách hàng chưa gắn Group ID Zalo OA.",
        )

    test_gid = (ZALO_OA_TEST_GROUP_ID or "").strip()
    explicit_test_override = bool(is_test_override or (ZALO_OA_ORDER_TEST_GROUP_ID or "").strip())
    if test_gid and gid == test_gid and not explicit_test_override:
        return (
            False,
            "skipped_test_group",
            "Không gửi phiếu giao Bước 4 vào nhóm test nội bộ; vui lòng gắn đúng nhóm Zalo OA của khách hàng.",
        )

    if not isinstance(ocr_extracted, dict):
        return (
            False,
            "skipped_unverified_slip",
            "Chưa xác minh được phiếu giao hàng thuộc đơn hàng nào (AI OCR chưa đọc được), tuyệt đối không gửi lên nhóm Zalo OA.",
        )

    if ocr_extracted.get("readable") is not True:
        reason = str(ocr_extracted.get("summary") or "").strip()
        suffix = f" ({reason[:180]})" if reason else ""
        return (
            False,
            "skipped_unreadable_slip",
            f"Ảnh phiếu giao Bước 4 không hợp lệ hoặc không đọc được thông tin{suffix}; tuyệt đối không gửi lên nhóm Zalo OA.",
        )

    ocr_plate = str(ocr_extracted.get("plate_number") or "").strip()
    ocr_trailer = str(ocr_extracted.get("trailer_number") or "").strip()
    ocr_slip_no = str(ocr_extracted.get("slip_number") or "").strip()
    ocr_do = str(ocr_extracted.get("delivery_order_no") or "").strip()
    ocr_receiver = str(ocr_extracted.get("receiver_name") or "").strip()

    if not any((ocr_plate, ocr_trailer, ocr_slip_no, ocr_do, ocr_receiver)):
        return (
            False,
            "skipped_unidentified_slip",
            "Phiếu giao Bước 4 thiếu toàn bộ thông tin nhận diện (số phiếu, mã DO, biển số, bên nhận); tuyệt đối không gửi lên nhóm Zalo OA.",
        )

    ord_plate = str(plate_number or "").strip()
    is_placeholder_plate = ord_plate.upper().startswith("ZALO_")
    if ord_plate and not is_placeholder_plate and (ocr_plate or ocr_trailer):
        if not _plates_match(ocr_plate, ocr_trailer, ord_plate):
            ord_label = str(order_code or "").strip() or "đơn hàng"
            return (
                False,
                "skipped_order_mismatch",
                f"Biển số trên phiếu giao ({ocr_plate or ocr_trailer}) không khớp xe gán trên {ord_label} ({ord_plate}); không gửi lên nhóm Zalo OA.",
            )

    return True, "ok", ""


def _dispatch_order_step_zalo_background(
    *,
    order_id: int,
    ptype: str,
    group_id: str,
    group_name: str,
    message_text: str,
    image_url: str,
    photo_path: Optional[str] = None,
    plate_number: Optional[str] = None,
    order_code: Optional[str] = None,
    actor: Optional[str] = None,
    existing_ocr_json: Optional[dict] = None,
    is_test_override: bool = False,
) -> None:
    if not ZALO_OA_ORDER_PUSH_ENABLED or not _is_zalo_oa_enabled():
        _update_order_zalo_push_result(
            order_id,
            ptype,
            "skipped_disabled",
            error_msg="Tính năng kết nối Zalo OA đang tắt, không thể gửi tin nhắn lên nhóm Zalo OA.",
        )
        if ptype == "delivery_slip" and (photo_path or "").strip():
            _dispatch_order_slip_ocr_only_background(
                order_id=order_id,
                ptype=ptype,
                photo_path=photo_path,
                plate_number=plate_number,
                order_code=order_code,
                actor=actor,
            )
        return

    def _worker():
        try:
            final_message_text = message_text
            ocr_extracted = None
            if ptype in ORDER_SLIP_OCR_STEP_TYPES and (photo_path or "").strip():
                final_message_text, ocr_extracted = _enrich_order_zalo_message_with_slip_ocr(
                    order_id=order_id,
                    ptype=ptype,
                    base_message=message_text,
                    photo_path=photo_path,
                    plate_number=plate_number,
                    order_code=order_code,
                    actor=actor,
                    existing_ocr_json=existing_ocr_json,
                )
            if ptype == "delivery_slip":
                allowed, block_status, block_msg = _validate_delivery_slip_for_customer_zalo(
                    group_id=group_id,
                    ocr_extracted=ocr_extracted,
                    order_code=order_code,
                    plate_number=plate_number,
                    is_test_override=is_test_override,
                )
                if not allowed:
                    _update_order_zalo_push_result(
                        order_id,
                        ptype,
                        block_status,
                        error_msg=block_msg[:500],
                    )
                    print(
                        f"[zalo_oa] Chặn gửi delivery_slip đơn #{order_id} ({block_status}): {block_msg}"
                    )
                    return
            target_image_url = image_url
            if ptype == "delivery_slip" and (photo_path or "").strip():
                target_image_url = _prepare_delivery_slip_zalo_image_url(
                    order_id=order_id,
                    photo_path=photo_path,
                    fallback_image_url=image_url,
                    ocr_extracted=ocr_extracted,
                )
            result = _zalo_send_group_photo_message(group_id, final_message_text, image_url=target_image_url)
            if result.get("ok"):
                _update_order_zalo_push_result(
                    order_id,
                    ptype,
                    "sent",
                    error_msg=result.get("warning"),
                    sent_now=True,
                )
                print(
                    f"[zalo_oa] Đã đẩy thông báo {ptype} đơn #{order_id} về nhóm {group_id} ({group_name}) [{result.get('mode')}]"
                )
            else:
                err_txt = str(result.get("error") or "Lỗi không xác định khi đẩy Zalo OA")[:500]
                _update_order_zalo_push_result(order_id, ptype, "failed", error_msg=err_txt)
                print(f"[zalo_oa] Đẩy {ptype} đơn #{order_id} thất bại: {err_txt}")
        except ZaloAuthRequired as e:
            _update_order_zalo_push_result(
                order_id,
                ptype,
                "skipped_no_auth",
                error_msg=str(e)[:500],
            )
            print(f"[zalo_oa] Chưa ủy quyền Zalo OA khi đẩy {ptype} đơn #{order_id}: {e}")
        except Exception as e:
            _update_order_zalo_push_result(
                order_id,
                ptype,
                "failed",
                error_msg=str(e)[:500],
            )
            print(f"[zalo_oa] Lỗi đẩy Zalo OA {ptype} đơn #{order_id}: {e}")

    threading.Thread(target=_worker, daemon=True).start()


def _record_vehicle_odo_history(
    cur,
    *,
    plate_number: Optional[str],
    source_type: str,
    source_id: Optional[int],
    order_code: Optional[str],
    odo_km: Optional[float],
    photo_url: Optional[str],
    recorded_by: Optional[str],
    note: Optional[str] = None,
    km_ocr: Optional[float] = None,
    liters_filled: Optional[float] = None,
    extra_photo_url: Optional[str] = None,
    anomaly_flag: bool = False,
    anomaly_note: Optional[str] = None,
) -> None:
    plate = (plate_number or "").strip()
    if not plate or odo_km is None:
        return
    try:
        val = float(odo_km)
        if val <= 0:
            return
        ocr_val = float(km_ocr) if km_ocr is not None and float(km_ocr) > 0 else None
        liters_val = (
            float(liters_filled)
            if liters_filled is not None and float(liters_filled) > 0
            else None
        )
        cur.execute(
            """INSERT INTO vehicle_odo_history
                   (plate_number, source_type, source_id, order_code, odo_km,
                    km_ocr, liters_filled, photo_url, extra_photo_url,
                    recorded_by, note, anomaly_flag, anomaly_note)
               VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)""",
            (
                plate,
                source_type,
                source_id,
                (order_code or "").strip() or None,
                val,
                ocr_val,
                liters_val,
                (photo_url or "").strip() or None,
                (extra_photo_url or "").strip() or None,
                (recorded_by or "").strip() or None,
                (note or "").strip() or None,
                bool(anomaly_flag),
                (anomaly_note or "").strip() or None,
            ),
        )
    except Exception as e:
        print(f"[odo_history] Không ghi được lịch sử ODO xe {plate}: {e}")


def _fill_order_taplo_odo_background(
    *,
    order_id: int,
    ptype: str,
    plate_number: str,
    order_code: str,
    photo_url: str,
    actor: str,
) -> None:
    """Chạy AI OCR đọc số Km Taplo trên nền khi tài xế chụp B1/B3 mà chưa nhập tay ODO."""
    meta = DELIVERY_STEP_META.get(ptype) or {}
    odo_col = meta.get("odo_col")
    if not odo_col or not (plate_number or "").strip() or not (photo_url or "").strip():
        return

    def _worker():
        try:
            res = resolve_or_run_verified_taplo_odo(
                get_db=get_db,
                upload_dir=UPLOAD_DIR,
                plate_number=plate_number,
                photo_url=photo_url,
                context_label=meta.get("title") or ptype,
                triggered_by=actor,
            ) or {}
            odo_val = res.get("odo_km")
            if not res.get("success") or not odo_val or float(odo_val) <= 0:
                return
            val = float(odo_val)
            conn = get_db()
            cur = conn.cursor()
            try:
                cur.execute(
                    f"""UPDATE orders
                        SET {odo_col} = COALESCE({odo_col}, %s)
                        WHERE id = %s""",
                    (val, order_id),
                )
                _record_vehicle_odo_history(
                    cur,
                    plate_number=plate_number,
                    source_type=f"order_{ptype}",
                    source_id=order_id,
                    order_code=order_code,
                    odo_km=val,
                    photo_url=photo_url,
                    recorded_by=f"AI OCR ({actor})",
                    note=meta.get("title"),
                )
                conn.commit()
            finally:
                cur.close()
                conn.close()
        except Exception as e:
            print(f"[order_taplo_ocr] Lỗi OCR nền {ptype} đơn #{order_id}: {e}")

    threading.Thread(target=_worker, daemon=True).start()


class OrderZaloResendRequest(BaseModel):
    photo_type: str


# Bật tính năng gửi chứng từ bước cuối (B4. Giao hàng xong / Phiếu giao) lên nhóm Zalo OA.
# Các bước B1, B2, B3 chỉ lưu chứng từ nội bộ, KHÔNG tự động gửi lên nhóm Zalo OA.
# ZALO_OA_TEST_GROUP_ID chỉ dùng để ghim nhóm test nội bộ trong Hội thoại Zalo OA & thống kê,
# KHÔNG dùng để ép chuyển hướng ảnh đơn hàng.
# Mặc định ZALO_OA_ORDER_TEST_GROUP_ID để rỗng để gửi thẳng vào đúng nhóm Zalo OA của khách hàng;
# chỉ khi cấu hình tường minh biến môi trường này mới chuyển hướng sang nhóm test.
ZALO_OA_ORDER_PUSH_ENABLED = True
ZALO_OA_AUTO_PUSH_STEP_TYPES = ("delivery_slip",)
ZALO_OA_TEST_GROUP_ID = os.getenv(
    "ZALO_OA_TEST_GROUP_ID",
    "614a90dc56b3bfede6a2",
).strip()
ZALO_OA_TEST_GROUP_NAME = os.getenv(
    "ZALO_OA_TEST_GROUP_NAME",
    "TEST GỬI ẢNH",
).strip()
ZALO_OA_ORDER_TEST_GROUP_ID = os.getenv(
    "ZALO_OA_ORDER_TEST_GROUP_ID",
    "",
).strip()
ZALO_OA_ORDER_TEST_GROUP_NAME = os.getenv(
    "ZALO_OA_ORDER_TEST_GROUP_NAME",
    "TEST GỬI ẢNH",
).strip()


@app.post("/api/v1/orders/{order_id}/zalo-resend")
def resend_order_step_to_zalo(
    order_id: int,
    body: OrderZaloResendRequest,
    current_user: dict = Depends(require_dispatch_staff),
):
    """Gửi lại thông báo kèm ảnh chứng từ của một bước giao hàng lên nhóm Zalo OA."""
    _require_zalo_oa_enabled("gửi tin nhắn lên nhóm Zalo OA")
    if not ZALO_OA_ORDER_PUSH_ENABLED:
        raise HTTPException(
            status_code=403,
            detail="Chức năng gửi ảnh/thông báo đơn hàng lên nhóm Zalo OA hiện đang tắt.",
        )
    ptype = _normalize_order_photo_type(body.photo_type)
    if ptype not in DELIVERY_STEP_SEQUENCE:
        raise HTTPException(status_code=400, detail=f"Bước giao hàng không hợp lệ: {body.photo_type}")

    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute(
            """SELECT o.*, p.name AS product_name, u.full_name AS driver_name
               FROM orders o
               LEFT JOIN products p ON o.product_id = p.id
               LEFT JOIN users u ON o.assigned_driver_id = u.id
               WHERE o.id = %s""",
            (order_id,),
        )
        ord_row = cur.fetchone()
        if not ord_row:
            raise HTTPException(status_code=404, detail="Không tìm thấy đơn hàng")
        meta = DELIVERY_STEP_META[ptype]
        photo_url = (ord_row.get(meta["photo_col"]) or "").strip()
        if not photo_url:
            raise HTTPException(
                status_code=400,
                detail=f"Đơn hàng chưa có ảnh {meta['title']} ({meta['doc_label']}) để đẩy về Zalo OA.",
            )
        zalo_info = _resolve_order_zalo_group(cur, ord_row)
        group_id = zalo_info.get("group_id") or ""
        if not group_id:
            raise HTTPException(
                status_code=400,
                detail="Đơn hàng / Khách hàng chưa gắn Group ID Zalo OA.",
            )
        odo_val = ord_row.get(meta["odo_col"]) if meta.get("odo_col") else None
        note_val = ord_row.get(meta["note_col"]) if meta.get("note_col") else None
        driver_disp = ord_row.get("driver_name") or current_user.get("full_name") or "Tài xế"
        msg_text = _format_order_step_zalo_message(
            ord_row,
            ptype,
            driver_disp,
            customer_name=zalo_info.get("customer_name") or "",
            product_name=ord_row.get("product_name") or "",
            odo_km=odo_val,
            tonnage=ord_row.get("weigh_slip_tonnage") if ptype == "weigh_slip" else None,
            slip_code=ord_row.get("weigh_slip_code") if ptype == "weigh_slip" else None,
            note=note_val,
            event_time=ord_row.get(meta["time_col"]),
        )
        existing_ocr_json = (
            ord_row.get(f"{ptype}_ocr_json")
            if ptype in ORDER_SLIP_OCR_STEP_TYPES
            else None
        )
        ord_plate = (ord_row.get("assigned_vehicle_plate") or "").strip()
        ord_code_val = (ord_row.get("order_code") or f"#{order_id}").strip()
        public_img = _build_public_upload_url(photo_url)
    finally:
        cur.close()
        conn.close()

    ocr_extracted = None
    if ptype in ORDER_SLIP_OCR_STEP_TYPES:
        msg_text, ocr_extracted = _enrich_order_zalo_message_with_slip_ocr(
            order_id=order_id,
            ptype=ptype,
            base_message=msg_text,
            photo_path=photo_url,
            plate_number=ord_plate,
            order_code=ord_code_val,
            actor=current_user.get("full_name") or current_user.get("username") or "Điều phối",
            existing_ocr_json=existing_ocr_json if isinstance(existing_ocr_json, dict) else None,
        )

    target_img_url = public_img
    if ptype == "delivery_slip":
        allowed, block_status, block_msg = _validate_delivery_slip_for_customer_zalo(
            group_id=group_id,
            ocr_extracted=ocr_extracted,
            order_code=ord_code_val,
            plate_number=ord_plate,
            is_test_override=bool(zalo_info.get("is_test_override")),
        )
        if not allowed:
            _update_order_zalo_push_result(order_id, ptype, block_status, error_msg=block_msg[:500])
            raise HTTPException(status_code=400, detail=block_msg)
        target_img_url = _prepare_delivery_slip_zalo_image_url(
            order_id=order_id,
            photo_path=photo_url,
            fallback_image_url=public_img,
            ocr_extracted=ocr_extracted,
            order_row=ord_row,
        )

    try:
        res = _zalo_send_group_photo_message(group_id, msg_text, image_url=target_img_url)
    except ZaloAuthRequired as e:
        _update_order_zalo_push_result(order_id, ptype, "skipped_no_auth", error_msg=str(e)[:500])
        raise HTTPException(status_code=409, detail=str(e))
    except Exception as e:
        _update_order_zalo_push_result(order_id, ptype, "failed", error_msg=str(e)[:500])
        raise HTTPException(status_code=502, detail=f"Không gọi được Zalo OA: {e}")

    if not res.get("ok"):
        err_txt = str(res.get("error") or "Zalo OA trả lỗi")[:500]
        _update_order_zalo_push_result(order_id, ptype, "failed", error_msg=err_txt)
        raise HTTPException(status_code=502, detail=err_txt)

    _update_order_zalo_push_result(order_id, ptype, "sent", error_msg=res.get("warning"), sent_now=True)
    return {
        "success": True,
        "order_id": order_id,
        "photo_type": ptype,
        "group_id": group_id,
        "group_name": zalo_info.get("group_name") or "",
        "mode": res.get("mode"),
        "warning": res.get("warning"),
        "slip_ocr_included": bool(ocr_extracted is not None),
        "slip_ocr": ocr_extracted,
    }


@app.post("/api/v1/zalo-oa/chat-groups/{group_id}/message")
def zalo_oa_send_group_message(group_id: str, body: ZaloGroupMessageIn, current_user: dict = Depends(require_dispatch_staff)):
    """Gửi tin nhắn văn bản từ OA vào nhóm chat GMF (Zalo API /v3.0/oa/group/message)."""
    _require_zalo_oa_enabled("gửi tin nhắn lên nhóm Zalo OA")
    try:
        token = _zalo_access_token()
    except ZaloAuthRequired as e:
        raise HTTPException(status_code=409, detail=str(e))
    try:
        res = requests.post(
            f"{ZALO_OPENAPI_BASE}/v3.0/oa/group/message",
            headers={"access_token": token, "appsecret_proof": _zalo_appsecret_proof(token),
                     "Content-Type": "application/json"},
            data=json.dumps({"recipient": {"group_id": group_id}, "message": {"text": body.text}}),
            timeout=20,
        )
        data = res.json()
    except Exception as e:
        raise HTTPException(status_code=502, detail=f"Không gọi được Zalo: {e}")
    if data.get("error") and data.get("error") != 0:
        raise HTTPException(status_code=502, detail=f"Zalo trả lỗi: {data.get('message')} (mã {data.get('error')})")
    try:
        sent_msg_id = str((data.get("data") or {}).get("message_id") or "").strip() or None
        sender_label = (current_user.get("full_name") or current_user.get("username") or "Zalo OA Sao Mai").strip()
        _save_zalo_group_message(
            group_id=group_id,
            event_name="oa_send_group_text",
            direction="outgoing",
            zalo_msg_id=sent_msg_id,
            sender_name=f"Zalo OA ({sender_label})",
            msg_type="text",
            text_content=body.text,
            attachments=[],
            sent_at=datetime.now(VN_TIMEZONE),
            raw_payload={"api_response": data, "sent_by": current_user.get("username")},
        )
    except Exception:
        pass
    return {"success": True, "data": data}


# 4. Quản lý Roles & Permissions (Dynamic RBAC - Chỉ Admin tối cao)
@app.get("/api/v1/rbac/roles")
def get_roles(current_user: dict = Depends(require_admin_or_manager)):
    conn = get_db()
    cur = conn.cursor()
    cur.execute("""
        SELECT r.*,
               COALESCE(ARRAY_AGG(p.code) FILTER (WHERE p.code IS NOT NULL), '{}') as permission_codes,
               COALESCE(ARRAY_AGG(p.name) FILTER (WHERE p.name IS NOT NULL), '{}') as permission_names
        FROM roles r
        LEFT JOIN role_permissions rp ON r.id = rp.role_id
        LEFT JOIN permissions p ON rp.permission_id = p.id
        GROUP BY r.id
        ORDER BY r.id ASC
    """)
    roles = cur.fetchall()
    cur.close()
    conn.close()
    return roles

@app.get("/api/v1/rbac/permissions")
def get_permissions(current_user: dict = Depends(require_admin)):
    conn = get_db()
    cur = conn.cursor()
    cur.execute("SELECT * FROM permissions ORDER BY module, id ASC")
    permissions = cur.fetchall()
    cur.close()
    conn.close()
    return permissions

@app.post("/api/v1/rbac/roles", status_code=status.HTTP_201_CREATED)
def create_role(role: RoleCreate, current_user: dict = Depends(require_admin)):
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute(
            "INSERT INTO roles (code, name, description, is_system) VALUES (%s, %s, %s, FALSE) RETURNING *",
            (role.code.strip(), role.name.strip(), role.description)
        )
        created = cur.fetchone()
        role_id = created["id"]

        if role.permission_codes:
            for p_code in role.permission_codes:
                # Quyền user:manage chỉ dành riêng cho vai trò admin
                if p_code == "user:manage" and role.code.strip() != "admin":
                    continue
                cur.execute("SELECT id FROM permissions WHERE code = %s", (p_code,))
                p_row = cur.fetchone()
                if p_row:
                    cur.execute(
                        "INSERT INTO role_permissions (role_id, permission_id) VALUES (%s, %s) ON CONFLICT DO NOTHING",
                        (role_id, p_row["id"])
                    )

        conn.commit()
        cur.close()
        conn.close()
        return created
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))

@app.put("/api/v1/rbac/roles/{role_id}")
def update_role(role_id: int, req: RoleUpdate, current_user: dict = Depends(require_admin)):
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT * FROM roles WHERE id = %s", (role_id,))
        role = cur.fetchone()
        if not role:
            raise HTTPException(status_code=404, detail="Không tìm thấy vai trò")

        fields = []
        values = []
        if req.name is not None:
            fields.append("name = %s")
            values.append(req.name.strip())
        if req.description is not None:
            fields.append("description = %s")
            values.append(req.description)

        if fields:
            values.append(role_id)
            cur.execute(f"UPDATE roles SET {', '.join(fields)} WHERE id = %s", tuple(values))

        if req.permission_codes is not None:
            cur.execute("DELETE FROM role_permissions WHERE role_id = %s", (role_id,))
            for p_code in req.permission_codes:
                # Quyền user:manage chỉ dành riêng cho vai trò admin
                if p_code == "user:manage" and role["code"] != "admin":
                    continue
                cur.execute("SELECT id FROM permissions WHERE code = %s", (p_code,))
                p_row = cur.fetchone()
                if p_row:
                    cur.execute(
                        "INSERT INTO role_permissions (role_id, permission_id) VALUES (%s, %s) ON CONFLICT DO NOTHING",
                        (role_id, p_row["id"])
                    )

        conn.commit()
        cur.close()
        conn.close()
        return {"status": "success", "message": "Cập nhật vai trò và quyền thành công"}
    except HTTPException:
        conn.rollback()
        conn.close()
        raise
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))

@app.delete("/api/v1/rbac/roles/{role_id}")
def delete_role(role_id: int, current_user: dict = Depends(require_admin)):
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT * FROM roles WHERE id = %s", (role_id,))
        role = cur.fetchone()
        if not role:
            raise HTTPException(status_code=404, detail="Không tìm thấy vai trò")

        if role["is_system"] is True or role["code"] in ['admin', 'driver', 'dispatcher', 'gas_station', 'mechanic', 'manager']:
            raise HTTPException(status_code=400, detail="Không thể xóa vai trò hệ thống cốt lõi")

        # Kiểm tra xem có người dùng nào đang giữ role này không
        cur.execute("SELECT COUNT(*) as count FROM user_roles WHERE role_id = %s", (role_id,))
        cnt = cur.fetchone()["count"]
        if cnt > 0:
            raise HTTPException(status_code=400, detail=f"Không thể xóa vai trò đang được gán cho {cnt} người dùng")

        cur.execute("DELETE FROM role_permissions WHERE role_id = %s", (role_id,))
        cur.execute("DELETE FROM roles WHERE id = %s", (role_id,))
        conn.commit()
        cur.close()
        conn.close()
        return {"status": "success", "message": "Đã xóa vai trò thành công"}
    except HTTPException:
        conn.rollback()
        conn.close()
        raise
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))

# 5. Quản lý Phương tiện & Cây dầu
def _validate_vehicle_driver(cur, driver_id: int, plate_number: Optional[str]):
    """Tài khoản phải có vai trò Tài xế, đang hoạt động và chưa gắn với xe khác."""
    cur.execute("""
        SELECT u.id, u.full_name, u.is_active FROM users u
        JOIN user_roles ur ON ur.user_id = u.id
        JOIN roles r ON r.id = ur.role_id
        WHERE u.id = %s AND r.code = 'driver'
    """, (driver_id,))
    drv = cur.fetchone()
    if not drv:
        raise HTTPException(status_code=400, detail="Tài khoản được chọn không phải tài khoản Tài xế")
    if drv.get("is_active") is False:
        raise HTTPException(status_code=400, detail="Tài khoản Tài xế này đang bị khóa")
    cur.execute(
        "SELECT plate_number FROM vehicles WHERE default_driver_id = %s AND plate_number <> %s",
        (driver_id, plate_number or ""),
    )
    other = cur.fetchone()
    if other:
        raise HTTPException(
            status_code=409,
            detail=f"Tài xế {drv['full_name']} đã được gắn với xe {other['plate_number']}. "
                   f"Mỗi tài xế chỉ đi kèm 1 phương tiện, hãy bỏ gán ở xe đó trước.",
        )

@app.get("/api/v1/vehicles")
def get_vehicles(include_inactive: bool = False, current_user: dict = Depends(get_current_user)):
    # Đội xe = đúng các xe trên Vietmap + Bình Anh (đồng bộ nền để không chặn HTTP request).
    # include_inactive=true (màn Đội xe): trả thêm xe Tạm ngừng hoạt động. Mặc định chỉ trả xe đang hoạt động.
    _dispatch_fleet_sync_background()
    conn = get_db()
    cur = conn.cursor()
    # include_inactive=true: trả TOÀN BỘ đội xe (đang hoạt động + báo nghỉ + ngừng hoạt động),
    # không lọc theo gps_provider vì xe báo nghỉ thường đã bị gỡ gps_provider (NULL).
    where = (
        "TRUE"
        if include_inactive
        else "COALESCE(v.in_fleet, TRUE) = TRUE AND COALESCE(v.status, 'ready') NOT IN ('inactive', 'stopped', 'maintenance')"
    )
    cur.execute(f"""
        SELECT v.*, u.full_name as driver_name, u.username as driver_username, u.phone as driver_phone 
        FROM vehicles v 
        LEFT JOIN users u ON v.default_driver_id = u.id 
        WHERE {where}
        ORDER BY COALESCE(v.in_fleet, TRUE) DESC, v.plate_number ASC
    """)
    vehicles = cur.fetchall()
    cur.close()
    conn.close()
    return vehicles

@app.post("/api/v1/vehicles/sync")
def sync_vehicles_now(current_user: dict = Depends(get_current_user)):
    """Nút "Tải lại danh sách": gọi ngay Vietmap + Bình Anh để đối chiếu, đồng bộ đội xe
    và tự tạo account Tài xế cho xe mới phát hiện được."""
    roles = current_user.get("roles") or []
    if current_user["username"] != "admin" and not any(r in ("admin", "manager") for r in roles):
        raise HTTPException(status_code=403, detail="Chỉ Admin và Quản lý được đồng bộ đội xe")
    stats = sync_fleet_vehicles(force=True)
    if stats is None:
        raise HTTPException(status_code=409, detail="Đang có lượt đồng bộ khác, vui lòng thử lại sau ít giây")
    if not any(p.get("ok") for p in stats["providers"].values()):
        raise HTTPException(status_code=502, detail="Không kết nối được Vietmap và Bình Anh, danh sách xe giữ nguyên")
    return stats

@app.post("/api/v1/vehicles", status_code=status.HTTP_201_CREATED)
def create_vehicle(v: VehicleCreate, current_user: dict = Depends(get_current_user)):
    conn = get_db()
    cur = conn.cursor()
    try:
        if v.default_driver_id and v.default_driver_id > 0:
            _validate_vehicle_driver(cur, v.default_driver_id, v.plate_number)
        else:
            v.default_driver_id = None
        cur.execute(
            "INSERT INTO vehicles (plate_number, vehicle_type, ownership_type, default_driver_id, owner_company, status) VALUES (%s, %s, %s, %s, %s, %s) RETURNING *",
            (v.plate_number, v.vehicle_type, v.ownership_type, v.default_driver_id, v.owner_company or "Sao Mai Logistics", v.status or "ready")
        )
        conn.commit()
        created = cur.fetchone()
        cur.close()
        conn.close()
        return created
    except HTTPException:
        conn.rollback()
        conn.close()
        raise
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))

# ----------------- LỊCH SỬ HOẠT ĐỘNG TÀI XẾ (Ghi nhận tự động) -----------------
# Bảng driver_activity_logs ghi nhận toàn bộ hoạt động của Tài xế (Báo nghỉ, hủy báo nghỉ,
# nhận ca, hoàn thành chuyến...) để Điều phối / Quản lý tra cứu lại sau này.

def log_driver_activity(
    cur,
    user_id: Optional[int],
    username: Optional[str],
    full_name: Optional[str],
    role_code: str,
    action: str,
    action_detail: str,
    plate: Optional[str] = None,
):
    """Ghi 1 dòng lịch sử hoạt động vào bảng driver_activity_logs (dùng cursor hiện có)."""
    cur.execute(
        """INSERT INTO driver_activity_logs
               (user_id, username, full_name, role_code, action, action_detail, plate)
           VALUES (%s, %s, %s, %s, %s, %s, %s)""",
        (user_id, username, full_name, role_code, action, action_detail, plate),
    )


def ensure_driver_activity_logs_table():
    """Tạo bảng driver_activity_logs nếu chưa tồn tại (chạy khi khởi động server)."""
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute(
            """CREATE TABLE IF NOT EXISTS driver_activity_logs (
                id SERIAL PRIMARY KEY,
                user_id INT REFERENCES users(id),
                username VARCHAR(100),
                full_name VARCHAR(150),
                role_code VARCHAR(50),
                action VARCHAR(100) NOT NULL,
                action_detail TEXT,
                plate VARCHAR(20),
                created_at TIMESTAMP WITH TIME ZONE DEFAULT CURRENT_TIMESTAMP
            )"""
        )
        cur.execute(
            "CREATE INDEX IF NOT EXISTS idx_driver_activity_logs_user_time "
            "ON driver_activity_logs(user_id, created_at DESC)"
        )
        conn.commit()
    except Exception as e:
        conn.rollback()
        print(f"[driver_activity_logs] Không tạo được bảng lịch sử hoạt động: {e}")
    finally:
        cur.close()
        conn.close()


@app.get("/api/v1/driver-activity-logs")
def get_driver_activity_logs(
    user_id: Optional[int] = None,
    username: Optional[str] = None,
    plate: Optional[str] = None,
    action: Optional[str] = None,
    date_from: Optional[str] = None,
    date_to: Optional[str] = None,
    limit: int = 100,
    current_user: dict = Depends(get_current_user),
):
    """Lấy lịch sử hoạt động của Tài xế (lọc theo tài khoản, xe, loại hoạt động, khoảng thời gian)."""
    conn = get_db()
    cur = conn.cursor()
    try:
        query = "SELECT * FROM driver_activity_logs WHERE 1=1"
        params = []
        if user_id:
            query += " AND user_id = %s"
            params.append(user_id)
        if username:
            query += " AND username = %s"
            params.append(username)
        if plate:
            query += " AND plate = %s"
            params.append(plate)
        if action:
            query += " AND action = %s"
            params.append(action)
        if date_from:
            query += " AND created_at >= %s"
            params.append(date_from)
        if date_to:
            query += " AND created_at <= %s"
            params.append(date_to)
        query += " ORDER BY created_at DESC LIMIT %s"
        params.append(min(limit, 500))
        cur.execute(query, tuple(params))
        rows = cur.fetchall()
        cur.close()
        conn.close()
        return rows
    except Exception as e:
        cur.close()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))


@app.put("/api/v1/vehicles/{plate_number}")
def update_vehicle(plate_number: str, v: VehicleUpdate, current_user: dict = Depends(get_current_user)):
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT * FROM vehicles WHERE plate_number = %s", (plate_number,))
        exist = cur.fetchone()
        if not exist:
            cur.close()
            conn.close()
            raise HTTPException(status_code=404, detail="Không tìm thấy phương tiện")
        # Phân quyền: Quản lý/Điều phối/Admin được sửa mọi xe. Tài xế chỉ được đổi
        # trạng thái của xe mình đang phụ trách (luồng Báo nghỉ/Kích hoạt app Tài xế).
        _u_roles = [str(r).lower() for r in current_user.get("roles", [])]
        _is_staff = current_user.get("username") == "admin" or any(
            r in ("admin", "manager", "dispatcher") for r in _u_roles
        )
        if not _is_staff:
            _my_vehicle = exist.get("default_driver_id") is not None and exist.get("default_driver_id") == current_user.get("id")
            if not _my_vehicle:
                cur.close()
                conn.close()
                raise HTTPException(status_code=403, detail="Tài xế chỉ được đổi trạng thái phương tiện mình đang phụ trách")
            if v.status == VEHICLE_STATUS_INACTIVE:
                cur.close()
                conn.close()
                raise HTTPException(
                    status_code=403,
                    detail="Tài xế không thể tự chuyển trạng thái Báo nghỉ trực tiếp. Vui lòng chọn ngày nghỉ và ngày làm việc lại để gửi Điều phối hoặc Quản lý duyệt.",
                )

        updates = []
        params = []
        if v.vehicle_type is not None:
            updates.append("vehicle_type = %s")
            params.append(v.vehicle_type)
        if v.ownership_type is not None:
            updates.append("ownership_type = %s")
            params.append(v.ownership_type)
        if v.default_driver_id is not None:
            if v.default_driver_id == 0 or v.default_driver_id == -1:
                updates.append("default_driver_id = NULL")
            else:
                _validate_vehicle_driver(cur, v.default_driver_id, plate_number)
                updates.append("default_driver_id = %s")
                params.append(v.default_driver_id)
        if v.owner_company is not None:
            updates.append("owner_company = %s")
            params.append(v.owner_company)
        if v.status is not None:
            updates.append("status = %s")
            params.append(v.status)
            updates.append("vehicle_status_updated = NULL")

        if updates:
            updates.append("updated_at = CURRENT_TIMESTAMP")
            sql = f"UPDATE vehicles SET {', '.join(updates)} WHERE plate_number = %s RETURNING *"
            params.append(plate_number)
            cur.execute(sql, tuple(params))
            updated = cur.fetchone()
            # Ghi lịch sử hoạt động của Tài xế khi trạng thái phương tiện thay đổi
            # (Báo nghỉ / Hủy báo nghỉ từ app Tài xế, hoặc Điều phối đổi trạng thái thủ công)
            if v.status != exist.get("status"):
                status_labels = {
                    "ready": "Sẵn sàng hoạt động",
                    "inactive": "Báo nghỉ",
                    "stopped": "Ngừng hoạt động",
                    "maintenance": "Báo hỏng / Sửa chữa",
                }
                old_status = exist.get("status")
                old_lb = status_labels.get(old_status, old_status or "Không rõ")
                new_lb = status_labels.get(v.status, v.status or "Không rõ")
                # Nếu xe chuyển từ Báo hỏng (maintenance) sang Sẵn sàng (ready):
                # tự động đóng các bản ghi báo hỏng đang chờ xử lý của xe đó.
                if old_status == VEHICLE_STATUS_MAINTENANCE and v.status == VEHICLE_STATUS_READY:
                    cur.execute(
                        """UPDATE bao_hong
                           SET decision = 'resumed',
                               decided_by = %s,
                               decided_at = CURRENT_TIMESTAMP
                           WHERE plate_number = %s AND decision = 'pending'""",
                        (current_user.get("id"), plate_number),
                    )
                # Nếu xe chuyển từ Báo nghỉ (inactive) sang Sẵn sàng (ready):
                # tự động đóng các yêu cầu báo nghỉ đã duyệt của xe đó.
                if old_status == VEHICLE_STATUS_INACTIVE and v.status == VEHICLE_STATUS_READY:
                    cur.execute(
                        """UPDATE rest_requests
                           SET status = 'completed',
                               updated_at = CURRENT_TIMESTAMP
                           WHERE plate_number = %s AND status = 'approved'""",
                        (plate_number,),
                    )
                driver_id = updated.get("default_driver_id")
                driver_user = None
                if driver_id:
                    cur.execute("SELECT username, full_name FROM users WHERE id = %s", (driver_id,))
                    driver_user = cur.fetchone()
                if updated.get("default_driver_id") is None:
                    driver_id = None
                if v.status == VEHICLE_STATUS_STOPPED:
                    act_code = "NGUNG_HOAT_DONG"
                elif v.status == VEHICLE_STATUS_INACTIVE:
                    act_code = "BAO_NGHI"
                elif v.status == VEHICLE_STATUS_MAINTENANCE:
                    act_code = "BAO_HONG"
                elif old_status == VEHICLE_STATUS_MAINTENANCE and v.status == VEHICLE_STATUS_READY:
                    act_code = "CHAY_LAI"
                else:
                    act_code = "VEHOATDONG"
                log_driver_activity(
                    cur,
                    user_id=driver_id,
                    username=driver_user["username"] if driver_user else None,
                    full_name=driver_user["full_name"] if driver_user else None,
                    role_code="driver",
                    action=act_code,
                    action_detail=(
                        f"{current_user.get('full_name') or current_user.get('username')} ({', '.join(current_user.get('roles', [])) or 'không rõ vai trò'}) "
                        f"đã cập nhật trạng thái phương tiện {plate_number} từ '{old_lb}' sang '{new_lb}'"
                    ),
                    plate=plate_number,
                )
            conn.commit()
            if v.status is not None and v.status != exist.get("status"):
                _emit_event(
                    "vehicle_status_updated",
                    {
                        "plate_number": plate_number,
                        "status": v.status,
                        "old_status": exist.get("status"),
                    },
                )
        else:
            updated = exist

        cur.close()
        conn.close()
        return updated
    except HTTPException:
        raise
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))


class BreakdownReportCreate(BaseModel):
    plate_number: str
    category: str
    photo_url: str
    description: Optional[str] = None


@app.post("/api/v1/breakdowns", status_code=status.HTTP_201_CREATED)
def report_vehicle_breakdown(
    body: BreakdownReportCreate,
    current_user: dict = Depends(get_current_user),
):
    plate = _clean(body.plate_number)
    category = _clean(body.category) or "Sự cố khác"
    photo_url = _clean(body.photo_url)
    description = _clean(body.description) or ""
    if not plate:
        raise HTTPException(status_code=400, detail="Thiếu biển số phương tiện báo hỏng")
    if not photo_url:
        raise HTTPException(status_code=400, detail="Vui lòng đính kèm ảnh chụp hiện trường sự cố")

    conn = get_db()
    cur = conn.cursor()
    try:
        exist = _find_vehicle(cur, plate)
        if not exist:
            raise HTTPException(status_code=404, detail=f"Không tìm thấy phương tiện {plate}")
        canonical_plate = exist["plate_number"]

        _u_roles = [str(r).lower() for r in current_user.get("roles", [])]
        _is_staff = current_user.get("username") == "admin" or any(
            r in ("admin", "manager", "dispatcher") for r in _u_roles
        )
        if not _is_staff:
            _my_vehicle = (
                exist.get("default_driver_id") is not None
                and exist.get("default_driver_id") == current_user.get("id")
            )
            if not _my_vehicle:
                raise HTTPException(
                    status_code=403,
                    detail="Tài xế chỉ được báo hỏng phương tiện mình đang phụ trách",
                )

        cur.execute(
            """INSERT INTO bao_hong (plate_number, driver_id, category, img_url, description, decision)
               VALUES (%s, %s, %s, %s, %s, 'pending')
               RETURNING *""",
            (canonical_plate, current_user.get("id"), category, photo_url, description),
        )
        bh_row = cur.fetchone()

        cur.execute(
            """UPDATE vehicles
               SET status = %s, updated_at = CURRENT_TIMESTAMP
               WHERE plate_number = %s
               RETURNING *""",
            (VEHICLE_STATUS_MAINTENANCE, canonical_plate),
        )
        updated_vehicle = cur.fetchone()

        actor_name = current_user.get("full_name") or current_user.get("username") or "Tài xế"
        detail_msg = f"Tài xế {actor_name} báo hỏng xe {canonical_plate} [{category}]"
        if description:
            detail_msg += f": {description}"
        log_driver_activity(
            cur,
            user_id=current_user.get("id"),
            username=current_user.get("username"),
            full_name=actor_name,
            role_code="driver",
            action="BAO_HONG",
            action_detail=detail_msg,
            plate=canonical_plate,
        )
        conn.commit()
        _emit_event(
            "vehicle_breakdown_reported",
            {
                "breakdown_id": bh_row["id"],
                "plate_number": canonical_plate,
                "category": category,
                "description": description,
                "photo_url": photo_url,
                "status": VEHICLE_STATUS_MAINTENANCE,
                "driver_name": actor_name,
            },
        )
        return {
            "id": bh_row["id"],
            "plate_number": canonical_plate,
            "status": VEHICLE_STATUS_MAINTENANCE,
            "breakdown": bh_row,
            "vehicle": updated_vehicle,
        }
    except HTTPException:
        conn.rollback()
        raise
    except Exception as e:
        conn.rollback()
        raise HTTPException(status_code=400, detail=str(e))
    finally:
        cur.close()
        conn.close()


@app.get("/api/v1/breakdowns")
def get_vehicle_breakdowns(
    plate_number: Optional[str] = None,
    decision: Optional[str] = None,
    limit: int = 80,
    current_user: dict = Depends(get_current_user),
    request: Request = None,
):
    """Lấy danh sách báo hỏng xe (bao_hong) cho chuông thông báo realtime & bảng điều hành."""
    roles = [str(r).strip().lower() for r in current_user.get("roles", [])]
    username = (current_user.get("username") or "").strip().lower()
    is_mgr = username == "admin" or any(r in ("admin", "manager", "dispatcher") for r in roles)
    safe_limit = max(1, min(int(limit or 80), 300))
    cache_key = (
        bool(is_mgr),
        None if is_mgr else current_user.get("id"),
        _normalize_plate(plate_number) if (plate_number and plate_number.strip()) else "",
        (decision or "").strip().lower(),
        safe_limit,
    )

    def _build():
        conn = get_db()
        cur = conn.cursor()
        try:
            sql = """
                SELECT b.*,
                       COALESCE(u.full_name, u.username, 'Tài xế') AS driver_name,
                       u.username AS driver_username,
                       u.phone AS driver_phone,
                       COALESCE(du.full_name, du.username) AS decided_by_name,
                       v.status AS vehicle_status
                FROM bao_hong b
                LEFT JOIN users u ON b.driver_id = u.id
                LEFT JOIN users du ON b.decided_by = du.id
                LEFT JOIN vehicles v ON v.plate_number = b.plate_number
                WHERE 1=1
            """
            params = []
            if plate_number and plate_number.strip():
                norm = _normalize_plate(plate_number)
                sql += " AND REPLACE(REPLACE(REPLACE(UPPER(b.plate_number), '-', ''), '.', ''), ' ', '') = %s"
                params.append(norm)
            if decision and decision.strip().upper() != "ALL":
                sql += " AND LOWER(COALESCE(b.decision, 'pending')) = %s"
                params.append(decision.strip().lower())
            if not is_mgr:
                sql += " AND (b.driver_id = %s OR v.default_driver_id = %s)"
                params.append(current_user.get("id"))
                params.append(current_user.get("id"))
            sql += " ORDER BY COALESCE(b.decided_at, b.created_at) DESC, b.id DESC LIMIT %s"
            params.append(safe_limit)
            cur.execute(sql, tuple(params))
            return cur.fetchall()
        finally:
            cur.close()
            conn.close()

    return cached_json_response(request, "breakdowns", cache_key, _build)


# ----------------- YÊU CẦU BÁO NGHỈ TÀI XẾ (CHỜ ĐIỀU PHỐI / QUẢN LÝ DUYỆT) -----------------


class RestRequestCreate(BaseModel):
    plate_number: str
    rest_start_date: str
    return_work_date: str
    reason: Optional[str] = None


class RestRequestReview(BaseModel):
    action: str  # 'approve' | 'reject'
    note: Optional[str] = None


def _parse_iso_date(raw: Optional[str], field_label: str) -> date:
    val = _clean(raw)
    if not val:
        raise HTTPException(status_code=400, detail=f"Vui lòng chọn {field_label}")
    # Chấp nhận YYYY-MM-DD hoặc ISO timestamp (cắt 10 ký tự đầu)
    date_part = val[:10]
    try:
        return date.fromisoformat(date_part)
    except Exception:
        raise HTTPException(
            status_code=400,
            detail=f"{field_label} không đúng định dạng YYYY-MM-DD",
        )


def _format_vn_date(d: Any) -> str:
    if isinstance(d, datetime):
        return d.strftime("%d/%m/%Y")
    if isinstance(d, date):
        return d.strftime("%d/%m/%Y")
    raw = str(d or "").strip()
    if len(raw) >= 10:
        try:
            return date.fromisoformat(raw[:10]).strftime("%d/%m/%Y")
        except Exception:
            pass
    return raw


def _serialize_rest_request(row: Any) -> dict:
    if not isinstance(row, dict):
        return {}
    out = {}
    for k, v in row.items():
        if isinstance(v, datetime):
            out[k] = v.isoformat()
        elif isinstance(v, date):
            out[k] = v.isoformat()
        else:
            out[k] = v
    try:
        sd = date.fromisoformat(str(out.get("rest_start_date", ""))[:10])
        rd = date.fromisoformat(str(out.get("return_work_date", ""))[:10])
        out["rest_days"] = max(1, (rd - sd).days)
        out["rest_start_date_vn"] = sd.strftime("%d/%m/%Y")
        out["return_work_date_vn"] = rd.strftime("%d/%m/%Y")
    except Exception:
        out["rest_days"] = None
    return out


def _fetch_rest_requests(
    cur,
    *,
    request_id: Optional[int] = None,
    plate_number: Optional[str] = None,
    status_filter: Optional[str] = None,
    driver_id: Optional[int] = None,
    restrict_to_user_id: Optional[int] = None,
    limit: int = 80,
) -> list:
    sql = """
        SELECT r.*,
               COALESCE(u.full_name, r.driver_name, u.username, 'Tài xế') AS resolved_driver_name,
               COALESCE(u.username, r.driver_username) AS resolved_driver_username,
               u.phone AS driver_phone,
               v.status AS vehicle_status
        FROM rest_requests r
        LEFT JOIN users u ON r.driver_id = u.id
        LEFT JOIN vehicles v ON v.plate_number = r.plate_number
        WHERE 1=1
    """
    params = []
    if request_id is not None:
        sql += " AND r.id = %s"
        params.append(request_id)
    if plate_number and plate_number.strip():
        norm = _normalize_plate(plate_number)
        sql += " AND REPLACE(REPLACE(REPLACE(UPPER(r.plate_number), '-', ''), '.', ''), ' ', '') = %s"
        params.append(norm)
    if status_filter and status_filter.strip().upper() != "ALL":
        sql += " AND LOWER(COALESCE(r.status, 'pending')) = %s"
        params.append(status_filter.strip().lower())
    if driver_id is not None:
        sql += " AND r.driver_id = %s"
        params.append(driver_id)
    if restrict_to_user_id is not None:
        sql += " AND (r.driver_id = %s OR v.default_driver_id = %s)"
        params.append(restrict_to_user_id)
        params.append(restrict_to_user_id)
    sql += " ORDER BY COALESCE(r.reviewed_at, r.updated_at, r.created_at) DESC, r.id DESC LIMIT %s"
    params.append(max(1, min(int(limit or 80), 300)))
    cur.execute(sql, tuple(params))
    return [_serialize_rest_request(r) for r in cur.fetchall()]


@app.get("/api/v1/rest-requests")
def list_rest_requests(
    status_filter: Optional[str] = None,
    plate_number: Optional[str] = None,
    driver_id: Optional[int] = None,
    limit: int = 80,
    current_user: dict = Depends(get_current_user),
    request: Request = None,
):
    """Lấy danh sách yêu cầu Báo nghỉ (Điều phối / Quản lý xem tất cả; Tài xế chỉ xem của mình)."""
    roles = [str(r).strip().lower() for r in current_user.get("roles", [])]
    username = (current_user.get("username") or "").strip().lower()
    is_staff = username == "admin" or any(r in ("admin", "manager", "dispatcher") for r in roles)
    safe_limit = max(1, min(int(limit or 80), 300))
    cache_key = (
        bool(is_staff),
        None if is_staff else current_user.get("id"),
        (status_filter or "").strip().lower(),
        _normalize_plate(plate_number) if (plate_number and plate_number.strip()) else "",
        driver_id,
        safe_limit,
    )

    def _build():
        conn = get_db()
        cur = conn.cursor()
        try:
            return _fetch_rest_requests(
                cur,
                plate_number=plate_number,
                status_filter=status_filter,
                driver_id=driver_id,
                restrict_to_user_id=None if is_staff else current_user.get("id"),
                limit=safe_limit,
            )
        finally:
            cur.close()
            conn.close()

    return cached_json_response(request, "rest_requests", cache_key, _build)


@app.get("/api/v1/rest-requests/active/{plate_number}")
def get_active_rest_request(
    plate_number: str,
    current_user: dict = Depends(get_current_user),
):
    """Lấy yêu cầu Báo nghỉ đang hiệu lực (pending / approved) và yêu cầu gần nhất của phương tiện."""
    plate = _clean(plate_number)
    if not plate:
        raise HTTPException(status_code=400, detail="Thiếu biển số phương tiện")
    conn = get_db()
    cur = conn.cursor()
    try:
        rows = _fetch_rest_requests(cur, plate_number=plate, limit=15)
        active_req = None
        for r in rows:
            st = str(r.get("status") or "").lower()
            if st == "pending":
                active_req = r
                break
        if active_req is None:
            for r in rows:
                st = str(r.get("status") or "").lower()
                if st == "approved":
                    active_req = r
                    break
        latest_req = rows[0] if rows else None
        return {
            "plate_number": plate,
            "active_request": active_req,
            "latest_request": latest_req,
        }
    finally:
        cur.close()
        conn.close()


@app.post("/api/v1/rest-requests", status_code=status.HTTP_201_CREATED)
def create_rest_request(
    body: RestRequestCreate,
    current_user: dict = Depends(get_current_user),
):
    """Tài xế gửi yêu cầu Báo nghỉ (chọn ngày nghỉ và ngày làm việc lại) để Điều phối / Quản lý duyệt."""
    plate = _clean(body.plate_number)
    if not plate:
        raise HTTPException(status_code=400, detail="Thiếu biển số phương tiện báo nghỉ")

    start_dt = _parse_iso_date(body.rest_start_date, "ngày bắt đầu nghỉ")
    return_dt = _parse_iso_date(body.return_work_date, "ngày làm việc lại")
    if return_dt <= start_dt:
        raise HTTPException(
            status_code=400,
            detail="Ngày làm việc lại phải sau ngày bắt đầu nghỉ",
        )
    reason = _clean(body.reason) or ""

    conn = get_db()
    cur = conn.cursor()
    try:
        exist = _find_vehicle(cur, plate)
        if not exist:
            raise HTTPException(status_code=404, detail=f"Không tìm thấy phương tiện {plate}")
        canonical_plate = exist["plate_number"]

        roles = [str(r).strip().lower() for r in current_user.get("roles", [])]
        username = (current_user.get("username") or "").strip().lower()
        is_staff = username == "admin" or any(r in ("admin", "manager", "dispatcher") for r in roles)
        if not is_staff:
            my_vehicle = (
                exist.get("default_driver_id") is not None
                and exist.get("default_driver_id") == current_user.get("id")
            )
            if not my_vehicle:
                raise HTTPException(
                    status_code=403,
                    detail="Tài xế chỉ được gửi yêu cầu Báo nghỉ cho phương tiện mình đang phụ trách",
                )

        actor_name = current_user.get("full_name") or current_user.get("username") or "Tài xế"
        actor_username = current_user.get("username")

        # Nếu đã có yêu cầu pending cho cùng xe thì cập nhật lại ngày nghỉ & lý do để tránh trùng lặp
        cur.execute(
            """SELECT id FROM rest_requests
               WHERE plate_number = %s AND status = 'pending'
               ORDER BY id DESC LIMIT 1""",
            (canonical_plate,),
        )
        pending_exist = cur.fetchone()

        if pending_exist:
            req_id = pending_exist["id"]
            cur.execute(
                """UPDATE rest_requests
                   SET rest_start_date = %s,
                       return_work_date = %s,
                       reason = %s,
                       driver_id = %s,
                       driver_name = %s,
                       driver_username = %s,
                       updated_at = CURRENT_TIMESTAMP
                   WHERE id = %s""",
                (
                    start_dt,
                    return_dt,
                    reason,
                    current_user.get("id"),
                    actor_name,
                    actor_username,
                    req_id,
                ),
            )
        else:
            cur.execute(
                """INSERT INTO rest_requests (
                       plate_number, driver_id, driver_name, driver_username,
                       rest_start_date, return_work_date, reason, status
                   ) VALUES (%s, %s, %s, %s, %s, %s, %s, 'pending')
                   RETURNING id""",
                (
                    canonical_plate,
                    current_user.get("id"),
                    actor_name,
                    actor_username,
                    start_dt,
                    return_dt,
                    reason,
                ),
            )
            req_id = cur.fetchone()["id"]

        start_vn = _format_vn_date(start_dt)
        return_vn = _format_vn_date(return_dt)
        detail_msg = (
            f"{actor_name} gửi yêu cầu Báo nghỉ xe {canonical_plate}: "
            f"từ {start_vn} đến ngày làm việc lại {return_vn} (chờ duyệt)"
        )
        if reason:
            detail_msg += f" | Lý do: {reason}"

        log_driver_activity(
            cur,
            user_id=current_user.get("id"),
            username=actor_username,
            full_name=actor_name,
            role_code="driver",
            action="DE_XUAT_BAO_NGHI",
            action_detail=detail_msg,
            plate=canonical_plate,
        )
        conn.commit()

        rows = _fetch_rest_requests(cur, request_id=req_id, limit=1)
        result = rows[0] if rows else {"id": req_id, "status": "pending"}
        _emit_event("rest_request_created", result)
        return result
    except HTTPException:
        conn.rollback()
        raise
    except Exception as e:
        conn.rollback()
        raise HTTPException(status_code=400, detail=str(e))
    finally:
        cur.close()
        conn.close()



@app.post("/api/v1/rest-requests/{request_id}/review")
def review_rest_request(
    request_id: int,
    body: RestRequestReview,
    current_user: dict = Depends(get_current_user),
):
    """Điều phối hoặc Quản lý đồng ý (duyệt) hoặc từ chối yêu cầu Báo nghỉ của tài xế."""
    roles = [str(r).strip().lower() for r in current_user.get("roles", [])]
    username = (current_user.get("username") or "").strip().lower()
    is_staff = username == "admin" or any(r in ("admin", "manager", "dispatcher") for r in roles)
    if not is_staff:
        raise HTTPException(
            status_code=403,
            detail="Chỉ Điều phối hoặc Quản lý mới được duyệt yêu cầu Báo nghỉ",
        )

    act = (body.action or "").strip().lower()
    if act not in ("approve", "approved", "reject", "rejected"):
        raise HTTPException(
            status_code=400,
            detail="Hành động phê duyệt phải là 'approve' hoặc 'reject'",
        )

    review_note = _clean(body.note) or ""
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT * FROM rest_requests WHERE id = %s", (request_id,))
        rr = cur.fetchone()
        if not rr:
            raise HTTPException(status_code=404, detail="Không tìm thấy yêu cầu Báo nghỉ")
        if str(rr.get("status") or "").lower() != "pending":
            raise HTTPException(
                status_code=400,
                detail="Yêu cầu Báo nghỉ này đã được xử lý trước đó",
            )

        approver_id = current_user.get("id")
        approver_name = current_user.get("full_name") or current_user.get("username") or "Quản lý"
        plate = rr["plate_number"]
        start_vn = _format_vn_date(rr.get("rest_start_date"))
        return_vn = _format_vn_date(rr.get("return_work_date"))

        rr_driver_id = rr.get("driver_id")
        rr_driver_user = None
        if rr_driver_id:
            cur.execute("SELECT username, full_name FROM users WHERE id = %s", (rr_driver_id,))
            rr_driver_user = cur.fetchone()

        if act in ("reject", "rejected"):
            cur.execute(
                """UPDATE rest_requests
                   SET status = 'rejected',
                       reviewed_by_id = %s,
                       reviewed_by_name = %s,
                       review_note = %s,
                       reviewed_at = CURRENT_TIMESTAMP,
                       updated_at = CURRENT_TIMESTAMP
                   WHERE id = %s""",
                (approver_id, approver_name, review_note, request_id),
            )
            rej_detail = (
                f"{approver_name} đã từ chối yêu cầu Báo nghỉ xe {plate} "
                f"(từ {start_vn} đến ngày làm việc lại {return_vn})"
            )
            if review_note:
                rej_detail += f" | Lý do: {review_note}"
            log_driver_activity(
                cur,
                user_id=rr_driver_id,
                username=rr_driver_user["username"] if rr_driver_user else rr.get("driver_username"),
                full_name=(rr_driver_user["full_name"] if rr_driver_user else None) or rr.get("driver_name"),
                role_code="driver",
                action="TU_CHOI_BAO_NGHI",
                action_detail=rej_detail,
                plate=plate,
            )
            conn.commit()
            rows = _fetch_rest_requests(cur, request_id=request_id, limit=1)
            result = rows[0] if rows else {"id": request_id, "status": "rejected"}
            _emit_event("rest_request_reviewed", result, target_user_id=rr_driver_id)
            return result

        # Đồng ý duyệt Báo nghỉ: chỉ phê duyệt yêu cầu, KHÔNG tự động đổi trạng thái xe.
        # Admin/Quản lý/Điều phối tự chọn trạng thái xe thủ công trong màn hình Đội xe & Phương tiện.
        cur.execute(
            """UPDATE rest_requests
               SET status = 'approved',
                   reviewed_by_id = %s,
                   reviewed_by_name = %s,
                   review_note = %s,
                   reviewed_at = CURRENT_TIMESTAMP,
                   updated_at = CURRENT_TIMESTAMP
               WHERE id = %s""",
            (approver_id, approver_name, review_note, request_id),
        )
        app_detail = (
            f"{approver_name} đã duyệt Báo nghỉ xe {plate}: "
            f"nghỉ từ {start_vn}, ngày làm việc lại {return_vn} "
            f"(giữ nguyên trạng thái xe để Admin/Quản lý tự chọn)"
        )
        if review_note:
            app_detail += f" | Ghi chú: {review_note}"
        log_driver_activity(
            cur,
            user_id=rr_driver_id,
            username=rr_driver_user["username"] if rr_driver_user else rr.get("driver_username"),
            full_name=(rr_driver_user["full_name"] if rr_driver_user else None) or rr.get("driver_name"),
            role_code="driver",
            action="BAO_NGHI",
            action_detail=app_detail,
            plate=plate,
        )
        conn.commit()

        rows = _fetch_rest_requests(cur, request_id=request_id, limit=1)
        result = rows[0] if rows else {"id": request_id, "status": "approved"}
        _emit_event("rest_request_reviewed", result, target_user_id=rr_driver_id)
        return result
    except HTTPException:
        conn.rollback()
        raise
    except Exception as e:
        conn.rollback()
        raise HTTPException(status_code=400, detail=str(e))
    finally:
        cur.close()
        conn.close()



@app.post("/api/v1/rest-requests/{request_id}/cancel")
def cancel_rest_request(
    request_id: int,
    current_user: dict = Depends(get_current_user),
):
    """Tài xế (hoặc Điều phối/Quản lý) hủy yêu cầu Báo nghỉ đang chờ duyệt."""
    roles = [str(r).strip().lower() for r in current_user.get("roles", [])]
    username = (current_user.get("username") or "").strip().lower()
    is_staff = username == "admin" or any(r in ("admin", "manager", "dispatcher") for r in roles)

    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT * FROM rest_requests WHERE id = %s", (request_id,))
        rr = cur.fetchone()
        if not rr:
            raise HTTPException(status_code=404, detail="Không tìm thấy yêu cầu Báo nghỉ")
        rr_status = str(rr.get("status") or "").lower()
        if rr_status in ("completed", "cancelled", "rejected"):
            raise HTTPException(
                status_code=400,
                detail="Yêu cầu Báo nghỉ này đã được xử lý xong, không thể hủy",
            )
        cancel_action = "HUY_DE_XUAT_BAO_NGHI"
        if rr_status == "approved":
            # Đã duyệt nhưng CHƯA đến ngày bắt đầu nghỉ thì vẫn cho phép hủy
            # (xe chưa từng bị chuyển Báo nghỉ nên không cần đổi trạng thái xe)
            _rs = rr.get("rest_start_date")
            try:
                _rs_d = (
                    _rs
                    if isinstance(_rs, date)
                    else date.fromisoformat(str(_rs or "")[:10])
                )
            except Exception:
                _rs_d = None
            _today = datetime.now(timezone(timedelta(hours=7))).date()
            if _rs_d is None or _rs_d <= _today:
                raise HTTPException(
                    status_code=400,
                    detail="Yêu cầu Báo nghỉ đã duyệt và đang hiệu lực, không thể hủy. Vui lòng bấm trở lại hoạt động trên app hoặc liên hệ Điều phối.",
                )
            cancel_action = "HUY_BAO_NGHI_DA_DUYET"
        if not is_staff and rr.get("driver_id") != current_user.get("id"):
            raise HTTPException(
                status_code=403,
                detail="Bạn không có quyền hủy yêu cầu Báo nghỉ này",
            )

        cur.execute(
            """UPDATE rest_requests
               SET status = 'cancelled',
                   updated_at = CURRENT_TIMESTAMP
               WHERE id = %s""",
            (request_id,),
        )
        actor_name = current_user.get("full_name") or current_user.get("username") or "Tài xế"
        log_driver_activity(
            cur,
            user_id=rr.get("driver_id"),
            username=rr.get("driver_username"),
            full_name=rr.get("driver_name"),
            role_code="driver",
            action=cancel_action,
            action_detail=(
                f"{actor_name} đã hủy yêu cầu Báo nghỉ xe {rr['plate_number']} "
                f"({_format_vn_date(rr.get('rest_start_date'))} -> {_format_vn_date(rr.get('return_work_date'))})"
            ),
            plate=rr["plate_number"],
        )
        conn.commit()
        rows = _fetch_rest_requests(cur, request_id=request_id, limit=1)
        result = rows[0] if rows else {"id": request_id, "status": "cancelled"}
        _emit_event("rest_request_cancelled", result)
        return result
    except HTTPException:
        conn.rollback()
        raise
    except Exception as e:
        conn.rollback()
        raise HTTPException(status_code=400, detail=str(e))
    finally:
        cur.close()
        conn.close()



# ----------------- DỊCH VỤ GPS BÌNH ANH -----------------
# Tài liệu: docs/Vintrans.pdf. Xác thực Basic Auth: CustomerCode / Key.
# Thông tin đăng nhập lấy từ biến môi trường, không ghi cứng trong code.
BINHANH_BASE_URL = os.getenv("BINHANH_BASE_URL", "https://apigps.binhanh.vn/apiwba/gps").rstrip("/")
BINHANH_CUSTOMER_CODE = os.getenv("BINHANH_CUSTOMER_CODE", "").strip()
BINHANH_KEY = os.getenv("BINHANH_KEY", "").strip()
BINHANH_TRACKING_CACHE_SECONDS = 20
_binhanh_tracking_cache = {"at": None, "data": None}
_binhanh_lock = threading.Lock()

BINHANH_STATE_LABELS = {
    0: "Không xác định",
    1: "Dừng đỗ tắt máy",
    2: "Dừng đỗ bật máy",
    3: "Di chuyển",
    4: "Quá tốc độ",
    5: "Mất GPS",
    6: "Mất tín hiệu",
}

def _normalize_plate(plate) -> str:
    # 50H-166.27 và 50H16627 được coi là cùng một xe
    return "".join(ch for ch in str(plate or "").upper() if ch.isalnum())

def _binhanh_post(path: str, payload: dict, timeout: int = 40) -> dict:
    if not BINHANH_CUSTOMER_CODE or not BINHANH_KEY:
        raise HTTPException(
            status_code=503,
            detail="Máy chủ chưa cấu hình tài khoản Bình Anh (BINHANH_CUSTOMER_CODE, BINHANH_KEY).",
        )
    try:
        res = requests.post(
            f"{BINHANH_BASE_URL}/{path}",
            json=payload,
            auth=(BINHANH_CUSTOMER_CODE, BINHANH_KEY),
            timeout=timeout,
        )
    except requests.RequestException as e:
        raise HTTPException(status_code=502, detail=f"Không kết nối được dịch vụ Bình Anh: {e}")
    if res.status_code != 200:
        raise HTTPException(status_code=502, detail=f"Dịch vụ Bình Anh trả về lỗi HTTP {res.status_code}")
    try:
        data = res.json()
    except ValueError:
        raise HTTPException(status_code=502, detail="Dịch vụ Bình Anh trả về dữ liệu không hợp lệ")
    message = str(data.get("MessageResult") or "").strip()
    # Bình Anh trả về các biến thể "Success", "Success!", "Success with no data"...
    if not message.lower().startswith("success"):
        raise HTTPException(status_code=502, detail=f"Bình Anh: {message or 'Lỗi không xác định'}")
    return data

def _fleet_plate_map() -> dict:
    # Biển số chuẩn hóa -> biển số trong bảng vehicles
    conn = get_db()
    cur = conn.cursor()
    cur.execute("SELECT plate_number FROM vehicles")
    rows = cur.fetchall()
    cur.close()
    conn.close()
    return {_normalize_plate(r["plate_number"]): r["plate_number"] for r in rows}

QUANLYXE_BASE_URL = os.getenv("QUANLYXE_BASE_URL", "https://client-api.quanlyxe.vn/v3/tracking").rstrip("/")
QUANLYXE_API_KEY = os.getenv("QUANLYXE_API_KEY", "").strip()

FLEET_SYNC_SECONDS = 60
_fleet_sync = {"at": None}
_fleet_sync_lock = threading.Lock()
_fleet_sync_bg_running = False
_fleet_sync_bg_guard = threading.Lock()


def _dispatch_fleet_sync_background():
    """Kích hoạt đồng bộ đội xe Vietmap + Bình Anh ở nền, không giữ HTTP request GET /vehicles."""
    global _fleet_sync_bg_running
    now = datetime.now(timezone.utc)
    last = _fleet_sync["at"]
    if last is not None and (now - last).total_seconds() < FLEET_SYNC_SECONDS:
        return
    with _fleet_sync_bg_guard:
        if _fleet_sync_bg_running:
            return
        _fleet_sync_bg_running = True

    def _worker():
        global _fleet_sync_bg_running
        try:
            sync_fleet_vehicles(force=False)
        except Exception as exc:
            print(f"[fleet] Lỗi đồng bộ nền đội xe: {exc}")
        finally:
            with _fleet_sync_bg_guard:
                _fleet_sync_bg_running = False

    threading.Thread(target=_worker, name="fleet-sync-bg", daemon=True).start()

def _format_binhanh_plate(plate: str) -> str:
    # 50H16627 -> 50H-166.27 (cùng kiểu biển số đang dùng trong Đội xe)
    p = _normalize_plate(plate)
    i = 0
    while i < len(p) and p[i].isdigit():
        i += 1
    j = i
    while j < len(p) and p[j].isalpha():
        j += 1
    head, digits = p[:j], p[j:]
    if i == 2 and j > i and digits.isdigit() and len(digits) == 5:
        return f"{head}-{digits[:3]}.{digits[3:]}"
    return p

def _fetch_vietmap_vehicles() -> list:
    """Danh sách xe trên Vietmap (quanlyxe.vn). Lỗi thì ném exception."""
    if not QUANLYXE_API_KEY:
        raise RuntimeError("chưa cấu hình QUANLYXE_API_KEY")
    res = requests.get(f"{QUANLYXE_BASE_URL}/getvehicles", params={"apikey": QUANLYXE_API_KEY}, timeout=6)
    res.raise_for_status()
    data = res.json()
    rows = data.get("Data")
    if not isinstance(rows, list) or not rows:
        raise RuntimeError("Vietmap trả về danh sách rỗng hoặc không hợp lệ")
    out = []
    for v in rows:
        plate = str(v.get("Plate") or "").strip()
        if not plate:
            continue
        out.append({
            "plate": plate,
            "vehicle_id": str(v.get("Id") or ""),
            "vehicle_type": (v.get("VehicleTypeName") or "").strip() or None,
            "driver_name": None,
            "lat": None,
            "lng": None,
            "gps_time": None,
        })
    return out

def _fetch_binhanh_vehicles() -> list:
    """Danh sách xe trên Bình Anh. Lỗi thì ném exception."""
    if not BINHANH_CUSTOMER_CODE or not BINHANH_KEY:
        raise RuntimeError("chưa cấu hình BINHANH_CUSTOMER_CODE / BINHANH_KEY")
    raw = _binhanh_post("tracking", {"IsFuel": True}, timeout=6).get("Vehicles") or []
    if not raw:
        raise RuntimeError("Bình Anh trả về danh sách rỗng")
    now = datetime.now(timezone.utc)
    with _binhanh_lock:
        _binhanh_tracking_cache["at"] = now
        _binhanh_tracking_cache["data"] = raw
    out = []
    for v in raw:
        provider_plate = v.get("VehiclePlate")
        if not provider_plate:
            continue
        gps_time = None
        if v.get("UTCTime"):
            try:
                gps_time = datetime.fromisoformat(str(v["UTCTime"])).replace(tzinfo=timezone.utc)
            except ValueError:
                gps_time = None
        out.append({
            "plate": _format_binhanh_plate(provider_plate),
            "vehicle_id": str(v.get("VehicleID") or ""),
            "vehicle_type": None,
            "driver_name": v.get("DriverName"),
            "lat": v.get("Latitude"),
            "lng": v.get("Longitude"),
            "gps_time": gps_time,
        })
    return out

VEHICLE_STATUS_READY = "ready"
VEHICLE_STATUS_INACTIVE = "inactive"  # Báo nghỉ / Tạm ngừng hoạt động
VEHICLE_STATUS_STOPPED = "stopped"    # Ngừng hoạt động
VEHICLE_STATUS_MAINTENANCE = "maintenance"  # Báo hỏng / Sửa chữa

DEFAULT_DRIVER_PASSWORD = "123456"  # Mật khẩu mặc định cho account Tài xế tự sinh (theo danh sách tài khoản dự án)

def _slug_username(text: str) -> str:
    """'Nguyễn Văn Thảo' -> 'nguyenvanthao': bỏ dấu tiếng Việt, đ->d, chỉ giữ chữ và số."""
    s = (text or "").strip().lower().replace("đ", "d")
    s = unicodedata.normalize("NFD", s)
    s = "".join(c for c in s if not unicodedata.combining(c))
    return "".join(c for c in s if c.isalnum())

def _create_driver_account_for_vehicle(cur, plate: str, driver_name: Optional[str], provider: str):
    """Xe mới đồng bộ từ Vietmap / Bình Anh: tự tạo account Tài xế đi kèm.
    - Có tên tài xế từ nhà cung cấp (Bình Anh): username = taixe_<tên không dấu>.
    - Không có tên (Vietmap): username = taixe_<biển số không dấu>.
    - Trùng username: thử thêm hậu tố biển số. Mật khẩu mặc định 123456, gán role 'driver'.
    Gán vehicles.default_driver_id để app Tài xế nhận xe thường trực ngay khi đăng nhập."""
    slug_name = _slug_username(driver_name or "")
    slug_plate = _slug_username(_format_binhanh_plate(plate))
    base = f"taixe_{slug_name or slug_plate}"
    candidates = [base]
    if slug_name and slug_plate and slug_plate != slug_name:
        candidates.append(f"{base}_{slug_plate}")
    username = None
    for cand in candidates:
        cur.execute("SELECT id FROM users WHERE username = %s", (cand,))
        if not cur.fetchone():
            username = cand
            break
    if username is None:
        return None
    full_name = (driver_name or "").strip() or f"Tài xế xe {plate}"
    cur.execute(
        """INSERT INTO users (username, password_hash, full_name, phone, driver_type)
           VALUES (%s, %s, %s, %s, 'INTERNAL')
           RETURNING id, username, full_name""",
        (username, get_password_hash(DEFAULT_DRIVER_PASSWORD), full_name, "0000000000"),
    )
    acc = cur.fetchone()
    cur.execute("SELECT id FROM roles WHERE code = 'driver'")
    role = cur.fetchone()
    if role:
        cur.execute(
            "INSERT INTO user_roles (user_id, role_id) VALUES (%s, %s) ON CONFLICT DO NOTHING",
            (acc["id"], role["id"]),
        )
    cur.execute(
        "UPDATE vehicles SET default_driver_id = %s WHERE plate_number = %s AND default_driver_id IS NULL",
        (acc["id"], plate),
    )
    return {"username": acc["username"], "full_name": acc["full_name"], "plate_number": plate, "provider": provider}

def sync_fleet_vehicles(force: bool = False):
    """Đối chiếu đội xe với Vietmap + Bình Anh.
    - Xe có trên nhà cung cấp mà chưa có trong bảng vehicles: thêm mới, đồng thời
      tự tạo account Tài xế đi kèm (mật khẩu mặc định 123456, gán làm tài xế phụ trách).
    - Xe không còn trên nhà cung cấp nào: in_fleet = FALSE, status = 'inactive'
      (Tạm ngừng hoạt động). Không xóa để giữ lịch sử đơn hàng, kiểm tra xe.
    - Xe đang Tạm ngừng mà xuất hiện lại: chuyển về 'ready'.
    - Nhà cung cấp nào lỗi thì giữ nguyên các xe của nhà cung cấp đó, không đổi nhầm.
    Tự động: tối đa 1 lần mỗi 60 giây. force=True (nút Tải lại danh sách): chạy ngay.
    Trả về thống kê, hoặc None nếu bỏ qua do chưa tới lượt / đang có lượt khác chạy."""
    if not _fleet_sync_lock.acquire(blocking=force, timeout=30 if force else -1):
        return None
    try:
        now = datetime.now(timezone.utc)
        last = _fleet_sync["at"]
        if not force and last is not None and (now - last).total_seconds() < FLEET_SYNC_SECONDS:
            return None
        _fleet_sync["at"] = now

        stats = {
            "providers": {},
            "added": [],
            "deactivated": [],
            "reactivated": [],
            "plate_mismatch": [],
            "drivers_created": [],
            "driver_errors": [],
            "total_active": 0,
            "total_inactive": 0,
        }
        fetched = {}
        for provider, fetch in (("vietmap", _fetch_vietmap_vehicles), ("binhanh", _fetch_binhanh_vehicles)):
            try:
                fetched[provider] = fetch()
                stats["providers"][provider] = {"ok": True, "count": len(fetched[provider])}
            except Exception as e:
                detail = getattr(e, "detail", None) or str(e)
                print(f"[fleet] Không lấy được xe {provider}: {detail}")
                stats["providers"][provider] = {"ok": False, "error": str(detail)}

        if not fetched:
            return stats  # cả hai nguồn đều lỗi: giữ nguyên danh sách hiện tại

        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute("SELECT plate_number, gps_provider, in_fleet, status, gps_vehicle_id FROM vehicles")
            existing = {_normalize_plate(r["plate_number"]): r for r in cur.fetchall()}
            # Map theo mã thiết bị GPS: nhận diện nhà cung cấp sửa/đổi biển số trên cùng thiết bị
            existing_by_device = {}
            for _r in existing.values():
                _dev = str(_r.get("gps_vehicle_id") or "").strip()
                if _dev:
                    existing_by_device[_dev] = _r
            seen = set()  # biển số chuẩn hóa đã có trên nhà cung cấp lấy được
            for provider in ("vietmap", "binhanh"):
                for v in fetched.get(provider, []):
                    key = _normalize_plate(v["plate"])
                    if not key or key in seen:
                        continue  # trùng biển giữa 2 nguồn: ưu tiên Vietmap
                    row = existing.get(key)
                    if row is None:
                        # Ưu tiên so khớp theo mã thiết bị GPS: cùng thiết bị nhưng khác biển
                        # => nhà cung cấp đã sửa/đổi biển trên thiết bị cũ, KHÔNG thêm xe mới.
                        # Giữ nguyên biển hệ thống (bảo vệ lịch sử đơn hàng) và ghi cảnh báo.
                        _dev_id = str(v.get("vehicle_id") or "").strip()
                        dev_row = existing_by_device.get(_dev_id)
                        if dev_row is not None:
                            row = dev_row
                            stats["plate_mismatch"].append({
                                "plate_number": dev_row["plate_number"],
                                "new_plate": v["plate"],
                                "device_id": _dev_id,
                                "provider": provider,
                            })
                    seen.add(key)
                    if row is not None:
                        seen.add(_normalize_plate(row["plate_number"]))
                    if row is None:
                        cur.execute(
                            """INSERT INTO vehicles (plate_number, vehicle_type, ownership_type, status)
                               VALUES (%s, %s, 'INTERNAL', 'ready')
                               ON CONFLICT (plate_number) DO NOTHING""",
                            (v["plate"], v["vehicle_type"] or "Chưa phân loại"),
                        )
                        plate = v["plate"]
                        if cur.rowcount:
                            stats["added"].append({"plate_number": plate, "provider": provider})
                            # Xe mới: tạo kèm account Tài xế để app Tài xế đăng nhập được ngay
                            try:
                                acc = _create_driver_account_for_vehicle(cur, plate, v.get("driver_name"), provider)
                                if acc:
                                    stats["drivers_created"].append(acc)
                            except Exception as acc_err:
                                stats["driver_errors"].append({"plate_number": plate, "error": str(acc_err)})
                        existing[key] = {"plate_number": plate, "gps_provider": provider,
                                         "in_fleet": True, "status": "ready"}
                    else:
                        plate = row["plate_number"]
                        if row.get("in_fleet") is False or row.get("status") == VEHICLE_STATUS_INACTIVE:
                            stats["reactivated"].append({"plate_number": plate, "provider": provider})
                    cur.execute(
                        """UPDATE vehicles SET in_fleet = TRUE, gps_provider = %s, gps_vehicle_id = %s,
                               status = CASE WHEN COALESCE(in_fleet, TRUE) = FALSE AND status = 'inactive' THEN 'ready' ELSE status END,
                               gps_driver_name = COALESCE(%s, gps_driver_name),
                               last_gps_lat = COALESCE(%s, last_gps_lat),
                               last_gps_lng = COALESCE(%s, last_gps_lng),
                               last_gps_time = COALESCE(%s, last_gps_time)
                           WHERE plate_number = %s""",
                        (provider, v["vehicle_id"], v["driver_name"], v["lat"], v["lng"], v["gps_time"], plate),
                    )

            # Xe không còn trên nhà cung cấp nào: Tạm ngừng hoạt động
            for key, row in existing.items():
                if key in seen:
                    continue
                prov = row.get("gps_provider")
                if len(fetched) == 2 or (prov in fetched):
                    # Đủ 2 nguồn: mọi xe thừa đều Tạm ngừng.
                    # Thiếu 1 nguồn: chỉ xét xe thuộc nguồn lấy được, xe của nguồn lỗi giữ nguyên.
                    if prov and (row.get("in_fleet") is not False or row.get("status") != VEHICLE_STATUS_INACTIVE):
                        stats["deactivated"].append({"plate_number": row["plate_number"], "provider": prov})
                    cur.execute(
                        """UPDATE vehicles SET in_fleet = FALSE,
                               status = CASE WHEN status IN ('stopped', 'maintenance') THEN status ELSE %s END
                           WHERE plate_number = %s""",
                        (VEHICLE_STATUS_INACTIVE, row["plate_number"]),
                    )
                    # Ghi lịch sử hoạt động: hệ thống tự Tạm ngừng xe khi mất tín hiệu GPS
                    cur.execute("SELECT default_driver_id FROM vehicles WHERE plate_number = %s", (row["plate_number"],))
                    _drv = cur.fetchone()
                    _drv_user = None
                    if _drv and _drv.get("default_driver_id"):
                        cur.execute("SELECT username, full_name FROM users WHERE id = %s", (_drv["default_driver_id"],))
                        _drv_user = cur.fetchone()
                    log_driver_activity(
                        cur,
                        user_id=_drv.get("default_driver_id") if _drv else None,
                        username=_drv_user["username"] if _drv_user else None,
                        full_name=_drv_user["full_name"] if _drv_user else None,
                        role_code="driver",
                        action="MAT_GPS",
                        action_detail=(
                            f"Hệ thống tự động Tạm ngừng hoạt động xe {row['plate_number']} "
                            f"do không còn tín hiệu GPS trên nhà cung cấp"
                        ),
                        plate=row["plate_number"],
                    )
            conn.commit()
            cur.execute(
                """SELECT COUNT(*) FILTER (WHERE in_fleet = TRUE) AS active,
                          COUNT(*) FILTER (WHERE in_fleet = FALSE) AS inactive
                   FROM vehicles WHERE gps_provider IS NOT NULL"""
            )
            cnt = cur.fetchone()
            stats["total_active"] = cnt["active"]
            stats["total_inactive"] = cnt["inactive"]
            return stats
        except Exception as e:
            conn.rollback()
            print(f"[fleet] Đồng bộ đội xe lỗi: {e}")
            stats["error"] = str(e)
            return stats
        finally:
            cur.close()
            conn.close()
    finally:
        _fleet_sync_lock.release()

def _parse_binhanh_range(from_date: str, to_date: str, max_hours: int):
    try:
        start = datetime.fromisoformat(from_date.strip())
        end = datetime.fromisoformat(to_date.strip())
    except (ValueError, AttributeError):
        raise HTTPException(status_code=400, detail="Thời gian không hợp lệ, dùng định dạng YYYY-MM-DDTHH:MM:SS")
    start = start.replace(tzinfo=None)
    end = end.replace(tzinfo=None)
    if start >= end:
        raise HTTPException(status_code=400, detail="Thời gian bắt đầu phải nhỏ hơn thời gian kết thúc")
    if end - start > timedelta(hours=max_hours):
        raise HTTPException(status_code=400, detail=f"Chỉ được lấy dữ liệu tối đa {max_hours} giờ liên tiếp")
    return start.strftime("%Y-%m-%dT%H:%M:%S"), end.strftime("%Y-%m-%dT%H:%M:%S")

FLEET_GPS_CACHE_SECONDS = 8
_fleet_gps_cache = {"at": None, "data": None}
_fleet_gps_lock = threading.Lock()
_vietmap_vehicles_cache = {"at": None, "plates": []}
_vietmap_vehicles_lock = threading.Lock()
VIETMAP_VEHICLES_CACHE_SECONDS = 60


def _get_vietmap_plates_cached(force: bool = False) -> list:
    now = datetime.now(timezone.utc)
    with _vietmap_vehicles_lock:
        cached_at = _vietmap_vehicles_cache["at"]
        if (
            not force
            and cached_at is not None
            and (now - cached_at).total_seconds() < VIETMAP_VEHICLES_CACHE_SECONDS
            and _vietmap_vehicles_cache["plates"]
        ):
            return list(_vietmap_vehicles_cache["plates"])
    rows = _fetch_vietmap_vehicles()
    plates = [r["plate"] for r in rows if r.get("plate")]
    with _vietmap_vehicles_lock:
        _vietmap_vehicles_cache["at"] = now
        _vietmap_vehicles_cache["plates"] = plates
    return list(plates)


def _fetch_one_vietmap_status(plate: str) -> dict | None:
    res = requests.get(
        f"{QUANLYXE_BASE_URL}/getvehiclestatus",
        params={"apikey": QUANLYXE_API_KEY, "plate": plate},
        timeout=6,
    )
    res.raise_for_status()
    data = res.json().get("Data")
    if not isinstance(data, list) or not data:
        return None
    item = dict(data[0])
    if not str(item.get("Plate") or "").strip():
        item["Plate"] = plate
    item["GpsProvider"] = "vietmap"
    return item


def _fetch_vietmap_gps_statuses(force: bool = False) -> list:
    plates = _get_vietmap_plates_cached(force=force)
    if not plates:
        return []
    out = []
    max_workers = min(8, max(1, len(plates)))
    with ThreadPoolExecutor(max_workers=max_workers) as ex:
        futures = {ex.submit(_fetch_one_vietmap_status, p): p for p in plates}
        for fut in as_completed(futures):
            try:
                st = fut.result()
                if st:
                    out.append(st)
            except Exception as e:
                print(f"[fleet-gps] Lỗi lấy trạng thái Vietmap ({futures[fut]}): {e}")
    return out


def _fetch_binhanh_gps_statuses(force: bool = False) -> list:
    if not BINHANH_CUSTOMER_CODE or not BINHANH_KEY:
        raise RuntimeError("chưa cấu hình BINHANH_CUSTOMER_CODE / BINHANH_KEY")
    now = datetime.now(timezone.utc)
    with _binhanh_lock:
        cached_at = _binhanh_tracking_cache["at"]
        if (
            not force
            and cached_at is not None
            and (now - cached_at).total_seconds() < BINHANH_TRACKING_CACHE_SECONDS
            and _binhanh_tracking_cache["data"]
        ):
            raw = list(_binhanh_tracking_cache["data"])
        else:
            raw = _binhanh_post("tracking", {"IsFuel": True}, timeout=8).get("Vehicles") or []
            _binhanh_tracking_cache["at"] = now
            _binhanh_tracking_cache["data"] = raw

    out = []
    for v in raw:
        provider_plate = str(v.get("VehiclePlate") or "").strip()
        if not provider_plate:
            continue
        formatted_plate = _format_binhanh_plate(provider_plate)
        lat = _as_float(v.get("Latitude"))
        lng = _as_float(v.get("Longitude"))
        spd = _as_float(v.get("Speed")) or 0.0
        state = int(_as_float(v.get("State")) or 0)
        direction = _as_float(v.get("Direction")) or 0.0
        heading = direction * 45.0 if 0 <= direction <= 8 else direction
        # Bình Anh State: 1=Đang chạy, 2=Dừng bật máy, 4=Quá tốc độ -> ACC ON
        is_acc_on = state in (1, 2, 4) or spd > 0
        gps_time_str = None
        if v.get("UTCTime"):
            ut = str(v["UTCTime"]).strip()
            gps_time_str = ut if ut.endswith("Z") or "+" in ut else f"{ut}Z"
        elif v.get("LocalTime"):
            gps_time_str = str(v["LocalTime"]).strip()
        total_km = int(round(_as_float(v.get("TotalKm")) or 0.0))
        driver_name = str(v.get("DriverName") or "").strip() or "Chưa gắn thẻ"
        out.append({
            "Id": int(_as_float(v.get("VehicleID")) or 0),
            "Plate": formatted_plate,
            "ActualPlate": _normalize_plate(provider_plate),
            "Y": lat or 0.0,
            "X": lng or 0.0,
            "Speed": spd,
            "Driver": driver_name,
            "Address": str(v.get("Address") or "").strip(),
            "IsAccOn": is_acc_on,
            "LastOdoMile": total_km,
            "GpsTime": gps_time_str,
            "Heading": heading,
            "Status": state,
            "StateLabel": BINHANH_STATE_LABELS.get(state, "Không xác định"),
            "Satellite": 0,
            "GpsProvider": "binhanh",
        })
    return out


@app.get("/api/v1/fleet/gps-status")
def get_fleet_gps_status(refresh: bool = False, current_user: dict = Depends(get_current_user)):
    """Lấy trạng thái GPS trực tuyến của toàn đội xe từ đúng 2 dịch vụ Vietmap và Bình Anh."""
    now = datetime.now(timezone.utc)
    if not refresh and _fleet_gps_cache["at"] is not None:
        if (now - _fleet_gps_cache["at"]).total_seconds() < FLEET_GPS_CACHE_SECONDS and _fleet_gps_cache["data"]:
            return _fleet_gps_cache["data"]

    with _fleet_gps_lock:
        now = datetime.now(timezone.utc)
        if not refresh and _fleet_gps_cache["at"] is not None:
            if (now - _fleet_gps_cache["at"]).total_seconds() < FLEET_GPS_CACHE_SECONDS and _fleet_gps_cache["data"]:
                return _fleet_gps_cache["data"]

        providers_info = {}
        merged_by_norm_plate = {}

        # Nguồn 1: Vietmap (quanlyxe.vn)
        try:
            vm_list = _fetch_vietmap_gps_statuses(force=refresh)
            for item in vm_list:
                norm = _normalize_plate(item.get("Plate"))
                if norm:
                    merged_by_norm_plate[norm] = item
            providers_info["vietmap"] = {"ok": True, "count": len(vm_list)}
        except Exception as e:
            detail = getattr(e, "detail", None) or str(e)
            print(f"[fleet-gps] Lỗi nguồn Vietmap: {detail}")
            providers_info["vietmap"] = {"ok": False, "error": str(detail), "count": 0}

        # Nguồn 2: Bình Anh (nếu trùng biển số thì giữ Vietmap)
        try:
            ba_list = _fetch_binhanh_gps_statuses(force=refresh)
            added_ba = 0
            for item in ba_list:
                norm = _normalize_plate(item.get("Plate"))
                if norm and norm not in merged_by_norm_plate:
                    merged_by_norm_plate[norm] = item
                    added_ba += 1
            providers_info["binhanh"] = {"ok": True, "count": len(ba_list), "merged": added_ba}
        except Exception as e:
            detail = getattr(e, "detail", None) or str(e)
            print(f"[fleet-gps] Lỗi nguồn Bình Anh: {detail}")
            providers_info["binhanh"] = {"ok": False, "error": str(detail), "count": 0}

        # Đối chiếu biển số chuẩn trong bảng vehicles nếu có để đồng nhất hiển thị
        try:
            fleet_map = _fleet_plate_map()
            for norm, item in merged_by_norm_plate.items():
                if norm in fleet_map:
                    item["Plate"] = fleet_map[norm]
        except Exception as e:
            print(f"[fleet-gps] Không đối chiếu được bảng vehicles: {e}")

        vehicles_sorted = sorted(merged_by_norm_plate.values(), key=lambda x: str(x.get("Plate") or ""))
        result = {
            "fetched_at": now.isoformat(),
            "total": len(vehicles_sorted),
            "providers": providers_info,
            "Data": vehicles_sorted,
        }
        _fleet_gps_cache["at"] = now
        _fleet_gps_cache["data"] = result
        return result


@app.get("/api/v1/binhanh/status")
def binhanh_status(current_user: dict = Depends(require_admin_or_manager)):
    return {
        "configured": bool(BINHANH_CUSTOMER_CODE and BINHANH_KEY),
        "customer_code": BINHANH_CUSTOMER_CODE or None,
    }

@app.get("/api/v1/binhanh/tracking")
def binhanh_tracking(refresh: bool = False, current_user: dict = Depends(require_admin_or_manager)):
    # 1. Dữ liệu trực tuyến của toàn bộ xe Bình Anh, gắn với xe trong Đội xe theo biển số
    now = datetime.now(timezone.utc)
    with _binhanh_lock:
        cached_at = _binhanh_tracking_cache["at"]
        if (
            not refresh
            and cached_at is not None
            and (now - cached_at).total_seconds() < BINHANH_TRACKING_CACHE_SECONDS
        ):
            raw = _binhanh_tracking_cache["data"]
        else:
            raw = _binhanh_post("tracking", {"IsFuel": True}).get("Vehicles") or []
            _binhanh_tracking_cache["at"] = now
            _binhanh_tracking_cache["data"] = raw
            cached_at = now

    fleet = _fleet_plate_map()
    vehicles = []
    for v in raw:
        state = v.get("State")
        vehicles.append({
            "provider_plate": v.get("VehiclePlate"),
            "fleet_plate": fleet.get(_normalize_plate(v.get("VehiclePlate"))),
            "vehicle_id": v.get("VehicleID"),
            "utc_time": v.get("UTCTime"),
            "local_time": v.get("LocalTime"),
            "latitude": v.get("Latitude"),
            "longitude": v.get("Longitude"),
            "speed": v.get("Speed"),
            "direction": v.get("Direction"),
            "address": v.get("Address"),
            "temperature": v.get("Temperature"),
            "total_km_today": v.get("TotalKm"),
            "state": state,
            "state_label": BINHANH_STATE_LABELS.get(state, "Không xác định"),
            "minutes_driving_continuous": v.get("MinutesOfDrivingTimeContinuous"),
            "minutes_driving_today": v.get("MinutesOfDrivingTimeInDay"),
            "driver_name": v.get("DriverName"),
            "driver_license": v.get("DriverLicense"),
            "fuels": v.get("Fuels") or [],
            "door_closed": v.get("DoorClosed"),
            "soc": v.get("SOC"),
            "soh": v.get("SOH"),
        })
    return {
        "fetched_at": cached_at.isoformat(),
        "total": len(vehicles),
        "matched": sum(1 for x in vehicles if x["fleet_plate"]),
        "vehicles": vehicles,
    }

@app.get("/api/v1/binhanh/route")
def binhanh_route(plate: str, from_date: str, to_date: str, current_user: dict = Depends(require_admin_or_manager)):
    # 2. Dữ liệu lộ trình của 1 xe, tối đa 24 giờ liên tiếp
    plate_code = _normalize_plate(plate)
    if not plate_code:
        raise HTTPException(status_code=400, detail="Thiếu biển số xe")
    start, end = _parse_binhanh_range(from_date, to_date, 24)
    routes = _binhanh_post("route", {"vehiclePlate": plate_code, "fromDate": start, "toDate": end}).get("Routes") or []
    points = [
        {
            "utc_time": r.get("UTCTime"),
            "local_time": r.get("LocalTime"),
            "latitude": r.get("Latitude"),
            "longitude": r.get("Longitude"),
            "speed": r.get("Speed"),
            "address": r.get("Address"),
            "km_gps": r.get("Kmgps"),
            "is_machine_on": r.get("IsMachineOn"),
        }
        for r in routes
    ]
    return {
        "plate": plate_code,
        "from_date": start,
        "to_date": end,
        "total_points": len(points),
        "total_km": points[-1]["km_gps"] if points else 0,
        "points": points,
    }

@app.get("/api/v1/binhanh/activity")
def binhanh_activity(
    plates: str,
    from_date: str,
    to_date: str,
    is_group_km: bool = False,
    min_time: int = 0,
    current_user: dict = Depends(require_admin_or_manager),
):
    # 3. Báo cáo chi tiết hoạt động (các cuốc xe) của 1 hoặc nhiều xe
    plate_list = [p for p in (_normalize_plate(x) for x in plates.split(",")) if p]
    if not plate_list:
        raise HTTPException(status_code=400, detail="Thiếu biển số xe")
    start, end = _parse_binhanh_range(from_date, to_date, 24 * 31)
    data = _binhanh_post(
        "rpactdetails",
        {
            "VehiclePlate": ",".join(plate_list),
            "fromDate": start,
            "toDate": end,
            "isGroupKm": is_group_km,
            "minTime": max(0, min_time),
        },
        timeout=90,
    )
    rows = data.get("BAReportActivityDetails") or []
    items = [
        {
            "vehicle_type_name": r.get("VehicleTypeName"),
            "plate": r.get("VehiclePlate"),
            "report_date": r.get("ReportDate"),
            "start_time": r.get("StartTime"),
            "end_time": r.get("EndTime"),
            "total_minutes": r.get("TotalTime"),
            "km_gps": r.get("KmGPS"),
            "km_mechanical": r.get("KmOfPulseMechanical"),
            "constant_norms": r.get("ConstantNorms"),
            "norms": r.get("Norms"),
            "start_address": r.get("StartAddress"),
            "end_address": r.get("EndAddress"),
            "is_supplemental": r.get("IsSupplemental"),
            "start_latitude": r.get("StartLatitude"),
            "start_longitude": r.get("StartLongitude"),
            "end_latitude": r.get("EndLatitude"),
            "end_longitude": r.get("EndLongitude"),
        }
        for r in rows
    ]
    return {
        "message": data.get("MessageResult"),
        "from_date": start,
        "to_date": end,
        "total": len(items),
        "items": items,
    }


# ----------------- ĐIỂM NHẬN / GIAO HÀNG -----------------
# Danh mục do người dùng quản lý (bảng locations) + gợi ý tự gom từ lịch sử dừng đỗ
# của Vietmap (GetVehicleStopReports) và Bình Anh (route, tự tính đoạn tốc độ 0).
LOCATION_KINDS = ("PICKUP", "DELIVERY", "BOTH")
LOCATION_CLUSTER_METERS = 250
_location_scan = {"running": False, "started_at": None, "finished_at": None,
                  "progress": "", "result": None, "error": None}
_location_scan_lock = threading.Lock()

def _clean_kind(kind: Optional[str]) -> str:
    k = (kind or "BOTH").strip().upper()
    if k not in LOCATION_KINDS:
        raise HTTPException(status_code=400, detail="Loại điểm phải là PICKUP, DELIVERY hoặc BOTH")
    return k

def _check_lat_lng(lat, lng):
    if (lat is None) != (lng is None):
        raise HTTPException(status_code=400, detail="Phải nhập đủ cả vĩ độ và kinh độ")
    if lat is not None and not (-90 <= lat <= 90 and -180 <= lng <= 180):
        raise HTTPException(status_code=400, detail="Tọa độ không hợp lệ")

@app.get("/api/v1/locations")
def get_locations(kind: Optional[str] = None, current_user: dict = Depends(require_dispatch_staff)):
    conn = get_db()
    cur = conn.cursor()
    if kind:
        k = _clean_kind(kind)
        cur.execute(
            """SELECT * FROM locations
               WHERE is_active = TRUE AND (kind = %s OR kind = 'BOTH')
               ORDER BY COALESCE(stt, 999999) ASC, id ASC""",
            (k,),
        )
    else:
        cur.execute(
            """SELECT * FROM locations
               WHERE is_active = TRUE
               ORDER BY COALESCE(stt, 999999) ASC, id ASC"""
        )
    rows = cur.fetchall()
    cur.close()
    conn.close()
    return rows

@app.get("/api/v1/locations/by-customer")
def get_locations_by_customer(
    customer_code: Optional[str] = None,
    kind: Optional[str] = None,
    current_user: dict = Depends(require_dispatch_staff),
):
    """Gợi ý điểm nhận / giao theo khách hàng: trả về các điểm liên kết trực tiếp
    với khách hàng (customer_ids) ưu tiên lên đầu, kèm điểm dùng chung."""
    conn = get_db()
    cur = conn.cursor()
    try:
        params: list = []
        cid_val: Optional[int] = None
        sql = "SELECT * FROM locations WHERE is_active = TRUE"
        if customer_code and str(customer_code).strip():
            code_val = str(customer_code).strip()
            cur.execute(
                "SELECT id FROM customers WHERE is_active = TRUE AND (LOWER(code) = LOWER(%s) OR LOWER(name) = LOWER(%s)) LIMIT 1",
                (code_val, code_val),
            )
            row = cur.fetchone()
            if row:
                cid_val = int(row["id"])
                sql += " AND (%s = ANY(customer_ids) OR cardinality(customer_ids) = 0 OR kind = 'PICKUP')"
                params.append(cid_val)
        if kind:
            k = _clean_kind(kind)
            sql += " AND (kind = %s OR kind = 'BOTH')"
            params.append(k)
        if cid_val is not None:
            sql += " ORDER BY (%s = ANY(customer_ids)) DESC, COALESCE(stt, 999999) ASC, name ASC, id ASC"
            params.append(cid_val)
        else:
            sql += " ORDER BY COALESCE(stt, 999999) ASC, name ASC, id ASC"
        cur.execute(sql, tuple(params))
        rows = cur.fetchall()
        cur.close()
        conn.close()
        return rows
    except HTTPException:
        conn.rollback(); conn.close(); raise
    except Exception as e:
        conn.rollback(); conn.close()
        raise HTTPException(status_code=400, detail=str(e))


LOCATION_EXCEL_COLUMN_ALIASES = {
    "stt": ("#", "stt", "so thu tu", "no"),
    "vietmap_id": ("id", "ma diem", "id vietmap", "vietmap id"),
    "category": ("danh muc", "phan loai", "nhom"),
    "name": ("ten", "ten diem", "diem", "ten tram"),
    "latitude": ("vi do", "lat", "latitude", "y"),
    "longitude": ("kinh do", "lng", "lon", "longitude", "x"),
    "address": ("dia chi", "address"),
    "phone": ("so dt", "sdt", "dien thoai", "phone"),
    "radius_m": ("ban kinh", "radius", "ban kinh m"),
    "contact_person": ("nguoi lien he", "lien he", "contact"),
    "mobile": ("di dong", "mobile"),
    "email": ("email", "mail"),
    "allow_stop": ("cho phep dung xe", "dung xe", "allow stop"),
    "note": ("ghi chu", "note"),
}


def _location_excel_header_key(text: Optional[str]) -> Optional[str]:
    if not text:
        return None
    raw = str(text).strip()
    if raw == "#":
        return "stt"
    norm = _import_excel_normalize_header(raw)
    if not norm:
        return None
    for key, aliases in LOCATION_EXCEL_COLUMN_ALIASES.items():
        if norm in aliases:
            return key
    return None


def _location_excel_find_header_row(ws):
    for r_idx in range(1, min(15, ws.max_row + 1)):
        mapping = {}
        for c_idx in range(1, min(25, ws.max_column + 1)):
            val = ws.cell(r_idx, c_idx).value
            key = _location_excel_header_key(str(val) if val is not None else None)
            if key and key not in mapping:
                mapping[key] = c_idx
        if "name" in mapping and ("latitude" in mapping or "address" in mapping or "vietmap_id" in mapping):
            return r_idx, mapping
    return None, None


def _is_excel_row_yellow(ws, row_idx: int, max_col: int = 14) -> bool:
    """Kiểm tra dòng trong file Excel có được tô nền màu vàng (Điểm nhận - PICKUP) hay không."""
    for c_idx in range(1, max_col + 1):
        cell = ws.cell(row_idx, c_idx)
        fill = getattr(cell, "fill", None)
        if not fill or getattr(fill, "fill_type", None) in (None, "none"):
            continue
        for color_attr in ("start_color", "fgColor"):
            col_obj = getattr(fill, color_attr, None)
            if not col_obj:
                continue
            rgb = str(getattr(col_obj, "rgb", "") or "").strip().upper()
            if rgb.endswith("FFFF00") or rgb in ("FFFFFF00", "00FFFF00", "FFFF00", "FFFFF200", "FFFFEB3B"):
                return True
    return False


def _parse_bool_cell(val) -> bool:
    if isinstance(val, bool):
        return val
    if val is None:
        return False
    s = str(val).strip().lower()
    return s in ("true", "1", "yes", "có", "co", "x", "cho phép", "cho phep")


def _import_locations_from_workbook(cur, wb, replace_all: bool = True) -> dict:
    ws = wb.active
    header_row, col_map = _location_excel_find_header_row(ws)
    if header_row is None:
        raise HTTPException(
            status_code=400,
            detail='Không tìm thấy dòng tiêu đề hợp lệ. File cần có các cột theo mẫu DS DIEM VIETMAP.xlsx: '
                   '"#", "Id", "Danh Mục", "Tên", "Vĩ Độ", "Kinh Độ", "Địa Chỉ", ...',
        )

    if replace_all:
        cur.execute("DELETE FROM location_suggestions")
        cur.execute("DELETE FROM locations")

    inserted = updated = skipped = pickup_count = delivery_count = 0
    errors: List[str] = []
    max_col = max(col_map.values()) if col_map else 14

    for r_idx in range(header_row + 1, ws.max_row + 1):
        def cell_val(key):
            c_idx = col_map.get(key)
            return ws.cell(r_idx, c_idx).value if c_idx else None

        name = _clean(cell_val("name"))
        if not name:
            continue

        cur.execute("SAVEPOINT loc_import_row")
        try:
            is_yellow = _is_excel_row_yellow(ws, r_idx, max_col=max_col)
            kind = "PICKUP" if is_yellow else "DELIVERY"

            stt_raw = cell_val("stt")
            try:
                stt = int(float(stt_raw)) if stt_raw is not None and str(stt_raw).strip() != "" else (r_idx - header_row)
            except Exception:
                stt = r_idx - header_row

            vietmap_id = _import_excel_cell_text(cell_val("vietmap_id"))
            category = _clean(cell_val("category"))
            lat = _as_float(cell_val("latitude"))
            lng = _as_float(cell_val("longitude"))
            address = _clean(cell_val("address"))
            phone = _import_excel_cell_text(cell_val("phone"))
            rad_raw = cell_val("radius_m")
            try:
                radius_m = max(0, int(float(rad_raw))) if rad_raw is not None and str(rad_raw).strip() != "" else 100
            except Exception:
                radius_m = 100
            contact_person = _clean(cell_val("contact_person"))
            mobile = _import_excel_cell_text(cell_val("mobile"))
            email = _clean(cell_val("email"))
            allow_stop = _parse_bool_cell(cell_val("allow_stop"))
            note = _clean(cell_val("note"))

            existing = None
            if not replace_all:
                if vietmap_id:
                    cur.execute("SELECT id FROM locations WHERE vietmap_id = %s LIMIT 1", (vietmap_id,))
                    existing = cur.fetchone()
                if not existing:
                    cur.execute("SELECT id FROM locations WHERE LOWER(name) = LOWER(%s) LIMIT 1", (name,))
                    existing = cur.fetchone()

            if existing:
                cur.execute(
                    """UPDATE locations
                       SET stt = %s, vietmap_id = %s, category = %s, name = %s,
                           latitude = %s, longitude = %s, address = %s, phone = %s,
                           radius_m = %s, contact_person = %s, mobile = %s, email = %s,
                           allow_stop = %s, note = %s, kind = %s, source = 'EXCEL',
                           is_active = TRUE, updated_at = CURRENT_TIMESTAMP
                       WHERE id = %s""",
                    (
                        stt, vietmap_id, category, name, lat, lng, address, phone,
                        radius_m, contact_person, mobile, email, allow_stop, note,
                        kind, existing["id"],
                    ),
                )
                updated += 1
            else:
                cur.execute(
                    """INSERT INTO locations (
                           stt, vietmap_id, category, name, latitude, longitude,
                           address, phone, radius_m, contact_person, mobile, email,
                           allow_stop, note, kind, source, is_active, customer_ids
                       ) VALUES (
                           %s, %s, %s, %s, %s, %s,
                           %s, %s, %s, %s, %s, %s,
                           %s, %s, %s, 'EXCEL', TRUE, '{}'
                       )""",
                    (
                        stt, vietmap_id, category, name, lat, lng,
                        address, phone, radius_m, contact_person, mobile, email,
                        allow_stop, note, kind,
                    ),
                )
                inserted += 1

            if kind == "PICKUP":
                pickup_count += 1
            else:
                delivery_count += 1
            cur.execute("RELEASE SAVEPOINT loc_import_row")
        except Exception as e:
            cur.execute("ROLLBACK TO SAVEPOINT loc_import_row")
            errors.append(f"Dòng {r_idx} ({name}): {str(e)[:120]}")

    link_stats = _auto_link_locations_and_customers(cur)
    return {
        "inserted": inserted,
        "updated": updated,
        "skipped": skipped,
        "pickup_count": pickup_count,
        "delivery_count": delivery_count,
        "linked_locations": link_stats.get("linked_locations", 0),
        "linked_customers": link_stats.get("linked_customers", 0),
        "errors": errors,
        "total": inserted + updated + skipped,
    }


@app.post("/api/v1/locations/import-excel")
def import_locations_excel(
    file: UploadFile = File(...),
    replace_all: bool = True,
    current_user: dict = Depends(require_dispatch_staff),
):
    """Import danh sách Điểm nhận/Giao hàng từ file Excel theo mẫu 'DS DIEM VIETMAP.xlsx'.
    - Dòng bôi vàng -> Điểm nhận (PICKUP).
    - Các dòng còn lại -> Điểm giao (DELIVERY).
    - Mặc định replace_all=True: xóa dữ liệu cũ của Điểm nhận/Giao và cập nhật dữ liệu mới đầy đủ các cột."""
    try:
        openpyxl = import_module("openpyxl")
    except ImportError:
        raise HTTPException(status_code=503, detail="Máy chủ chưa cài openpyxl. Chạy: pip install openpyxl")
    raw = file.file.read()
    if not raw:
        raise HTTPException(status_code=400, detail="File rỗng")
    try:
        wb = openpyxl.load_workbook(BytesIO(raw), data_only=True)
    except Exception:
        raise HTTPException(status_code=400, detail="Không đọc được file Excel. Yêu cầu file .xlsx theo mẫu DS DIEM VIETMAP.xlsx")

    conn = get_db()
    cur = conn.cursor(cursor_factory=RealDictCursor)
    try:
        stats = _import_locations_from_workbook(cur, wb, replace_all=replace_all)
        conn.commit()
        return stats
    except HTTPException:
        conn.rollback()
        raise
    except Exception as e:
        conn.rollback()
        raise HTTPException(status_code=400, detail=f"Lỗi import Điểm nhận/Giao: {str(e)[:200]}")
    finally:
        cur.close()
        conn.close()


@app.post("/api/v1/locations", status_code=status.HTTP_201_CREATED)
def create_location(loc: LocationCreate, current_user: dict = Depends(require_dispatch_staff)):
    name = _clean(loc.name)
    if not name:
        raise HTTPException(status_code=400, detail="Tên điểm là bắt buộc")
    kind = _clean_kind(loc.kind)
    _check_lat_lng(loc.latitude, loc.longitude)
    conn = get_db()
    cur = conn.cursor()
    try:
        cust_ids = sorted({int(i) for i in (loc.customer_ids or []) if int(i) > 0})
        stt_val = loc.stt
        if stt_val is None:
            cur.execute("SELECT COALESCE(MAX(stt), 0) + 1 AS next_stt FROM locations WHERE is_active = TRUE")
            stt_val = int((cur.fetchone() or {}).get("next_stt") or 1)
        radius_val = int(loc.radius_m) if loc.radius_m is not None else 100
        cur.execute(
            """INSERT INTO locations (
                   stt, vietmap_id, category, name, address, kind,
                   latitude, longitude, phone, radius_m, contact_person,
                   mobile, email, allow_stop, note, source, customer_ids
               )
               VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, 'MANUAL', %s)
               RETURNING *""",
            (
                stt_val,
                _clean(loc.vietmap_id),
                _clean(loc.category) or "Chưa phân loại",
                name,
                _clean(loc.address),
                kind,
                loc.latitude,
                loc.longitude,
                _clean(loc.phone),
                max(0, radius_val),
                _clean(loc.contact_person),
                _clean(loc.mobile),
                _clean(loc.email),
                bool(loc.allow_stop),
                _clean(loc.note),
                cust_ids,
            ),
        )
        row = cur.fetchone()
        conn.commit()
        cur.close()
        conn.close()
        return row
    except HTTPException:
        conn.rollback(); conn.close(); raise
    except Exception as e:
        conn.rollback(); conn.close()
        raise HTTPException(status_code=400, detail=str(e))

@app.put("/api/v1/locations/{location_id}")
def update_location(location_id: int, loc: LocationUpdate, current_user: dict = Depends(require_dispatch_staff)):
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT * FROM locations WHERE id = %s AND is_active = TRUE", (location_id,))
        current = cur.fetchone()
        if not current:
            raise HTTPException(status_code=404, detail="Không tìm thấy điểm")
        fields, params = [], []
        if loc.stt is not None:
            fields.append("stt = %s"); params.append(int(loc.stt))
        if loc.vietmap_id is not None:
            fields.append("vietmap_id = %s"); params.append(_clean(loc.vietmap_id))
        if loc.category is not None:
            fields.append("category = %s"); params.append(_clean(loc.category))
        if loc.name is not None:
            name = _clean(loc.name)
            if not name:
                raise HTTPException(status_code=400, detail="Tên điểm không được để trống")
            fields.append("name = %s"); params.append(name)
        if loc.address is not None:
            fields.append("address = %s"); params.append(_clean(loc.address))
        if loc.kind is not None:
            fields.append("kind = %s"); params.append(_clean_kind(loc.kind))
        lat = loc.latitude if loc.latitude is not None else current["latitude"]
        lng = loc.longitude if loc.longitude is not None else current["longitude"]
        if loc.latitude is not None or loc.longitude is not None:
            _check_lat_lng(lat, lng)
            fields.append("latitude = %s"); params.append(lat)
            fields.append("longitude = %s"); params.append(lng)
        if loc.phone is not None:
            fields.append("phone = %s"); params.append(_clean(loc.phone))
        if loc.radius_m is not None:
            fields.append("radius_m = %s"); params.append(max(0, int(loc.radius_m)))
        if loc.contact_person is not None:
            fields.append("contact_person = %s"); params.append(_clean(loc.contact_person))
        if loc.mobile is not None:
            fields.append("mobile = %s"); params.append(_clean(loc.mobile))
        if loc.email is not None:
            fields.append("email = %s"); params.append(_clean(loc.email))
        if loc.allow_stop is not None:
            fields.append("allow_stop = %s"); params.append(bool(loc.allow_stop))
        if loc.note is not None:
            fields.append("note = %s"); params.append(_clean(loc.note))
        if loc.customer_ids is not None:
            fields.append("customer_ids = %s"); params.append(sorted({int(i) for i in loc.customer_ids if int(i) > 0}))
        if fields:
            params.append(location_id)
            cur.execute(
                f"UPDATE locations SET {', '.join(fields)}, updated_at = CURRENT_TIMESTAMP WHERE id = %s RETURNING *",
                params,
            )
            current = cur.fetchone()
        conn.commit()
        cur.close()
        conn.close()
        return current
    except HTTPException:
        conn.rollback(); conn.close(); raise
    except Exception as e:
        conn.rollback(); conn.close()
        raise HTTPException(status_code=400, detail=str(e))

class LocationBulkDelete(BaseModel):
    ids: List[int]

@app.post("/api/v1/locations/bulk-delete")
def bulk_delete_locations(body: LocationBulkDelete, current_user: dict = Depends(require_dispatch_staff)):
    """Xóa nhiều điểm cùng lúc (giống nút Xóa từng dòng): ẩn điểm, gợi ý GPS đã duyệt thành điểm đó quay về Chờ duyệt."""
    ids = list(dict.fromkeys(int(i) for i in (body.ids or [])))
    if not ids:
        raise HTTPException(status_code=400, detail="Chưa chọn điểm nào")
    if len(ids) > 1000:
        raise HTTPException(status_code=400, detail="Mỗi lần xóa tối đa 1000 điểm")
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT id FROM locations WHERE is_active = TRUE AND id = ANY(%s)", (ids,))
        found = [r["id"] for r in cur.fetchall()]
        if found:
            cur.execute("UPDATE locations SET is_active = FALSE, updated_at = CURRENT_TIMESTAMP WHERE id = ANY(%s)", (found,))
            cur.execute(
                "UPDATE location_suggestions SET status = 'PENDING', location_id = NULL, updated_at = CURRENT_TIMESTAMP WHERE location_id = ANY(%s)",
                (found,),
            )
        conn.commit()
        cur.close()
        conn.close()
        return {"deleted": len(found), "skipped": len(ids) - len(found)}
    except HTTPException:
        conn.rollback(); conn.close(); raise
    except Exception as e:
        conn.rollback(); conn.close()
        raise HTTPException(status_code=400, detail=str(e))

@app.delete("/api/v1/locations/{location_id}")
def delete_location(location_id: int, current_user: dict = Depends(require_dispatch_staff)):
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT id, name FROM locations WHERE id = %s AND is_active = TRUE", (location_id,))
        existing = cur.fetchone()
        if not existing:
            raise HTTPException(status_code=404, detail="Không tìm thấy điểm")
        cur.execute("UPDATE locations SET is_active = FALSE, updated_at = CURRENT_TIMESTAMP WHERE id = %s", (location_id,))
        # Gợi ý đã duyệt thành điểm này được trả về hàng chờ để có thể duyệt lại
        cur.execute(
            "UPDATE location_suggestions SET status = 'PENDING', location_id = NULL, updated_at = CURRENT_TIMESTAMP WHERE location_id = %s",
            (location_id,),
        )
        conn.commit()
        cur.close()
        conn.close()
        return {"message": f"Đã xóa điểm '{existing['name']}'"}
    except HTTPException:
        conn.rollback(); conn.close(); raise
    except Exception as e:
        conn.rollback(); conn.close()
        raise HTTPException(status_code=400, detail=str(e))

def _vietmap_stops(days: int, min_stop_minutes: int, progress) -> list:
    """Các lần dừng đỗ của toàn bộ xe Vietmap trong `days` ngày gần nhất (tối đa 31 ngày)."""
    vehicles = _fetch_vietmap_vehicles()
    end = datetime.now(timezone(timedelta(hours=7))).date()
    start = end - timedelta(days=max(1, min(days, 31)) - 1)
    stops = []
    for i, v in enumerate(vehicles, 1):
        progress(f"Vietmap: xe {v['plate']} ({i}/{len(vehicles)})")
        try:
            # Lưu ý: from/to phải là YYYY-MM-DD, truyền kèm giờ sẽ nhận 204NoContent
            res = requests.get(
                f"{QUANLYXE_BASE_URL}/GetVehicleStopReports",
                params={"plate": v["plate"], "from": start.isoformat(), "to": end.isoformat(),
                        "duration": min_stop_minutes * 60, "apikey": QUANLYXE_API_KEY},
                timeout=60,
            )
            rows = res.json().get("Data") or []
        except Exception as e:
            print(f"[locations] Vietmap {v['plate']}: {e}")
            continue
        for r in rows:
            lat, lng = r.get("Y"), r.get("X")  # X = kinh độ, Y = vĩ độ
            if not lat or not lng:
                continue
            stops.append({
                "provider": "vietmap", "plate": v["plate"], "lat": float(lat), "lng": float(lng),
                "address": (r.get("Address") or "").strip(), "station": (r.get("Station") or "").strip(),
                "minutes": int((r.get("Duration") or 0) / 60),
                "from": r.get("FromTime"), "to": r.get("ToTime"),
            })
    return stops

def _binhanh_stops(days: int, min_stop_minutes: int, progress) -> list:
    """Tự tính các lần dừng từ lộ trình Bình Anh: chuỗi điểm liên tiếp có tốc độ 0, đứng gần nhau."""
    raw = _binhanh_post("tracking", {"IsFuel": True}, timeout=20).get("Vehicles") or []
    plates = [_normalize_plate(v.get("VehiclePlate")) for v in raw if v.get("VehiclePlate")]
    today = datetime.now(timezone(timedelta(hours=7))).replace(tzinfo=None, hour=0, minute=0, second=0, microsecond=0)
    n_days = max(1, min(days, 31))
    stops = []

    def flush(seg, plate):
        if not seg:
            return
        t0 = datetime.fromisoformat(seg[0]["LocalTime"])
        t1 = datetime.fromisoformat(seg[-1]["LocalTime"])
        minutes = int((t1 - t0).total_seconds() / 60)
        if minutes < min_stop_minutes:
            return
        mid = seg[len(seg) // 2]
        stops.append({
            "provider": "binhanh", "plate": _format_binhanh_plate(plate),
            "lat": float(mid["Latitude"]), "lng": float(mid["Longitude"]),
            "address": (mid.get("Address") or "").strip(), "station": "",
            "minutes": minutes, "from": seg[0]["LocalTime"], "to": seg[-1]["LocalTime"],
        })

    for i, plate in enumerate(plates, 1):
        for d in range(n_days):
            day = today - timedelta(days=d)
            progress(f"Bình Anh: xe {_format_binhanh_plate(plate)} ({i}/{len(plates)}), ngày {day:%d/%m}")
            try:
                routes = _binhanh_post("route", {
                    "vehiclePlate": plate,
                    "fromDate": day.strftime("%Y-%m-%dT00:00:00"),
                    "toDate": day.strftime("%Y-%m-%dT23:59:59"),
                }, timeout=90).get("Routes") or []
            except HTTPException as e:
                print(f"[locations] Bình Anh {plate} {day:%Y-%m-%d}: {e.detail}")
                continue
            seg = []
            for r in routes:
                if not r.get("Latitude") or not r.get("Longitude") or not r.get("LocalTime"):
                    continue
                still = (r.get("Speed") or 0) <= 2
                if still and (not seg or haversine_distance(
                        seg[0]["Latitude"], seg[0]["Longitude"], r["Latitude"], r["Longitude"]) <= 150):
                    seg.append(r)
                else:
                    flush(seg, plate)
                    seg = [r] if still else []
            flush(seg, plate)
    return stops

def _cluster_stops(stops: list) -> list:
    """Gom các lần dừng cách nhau không quá LOCATION_CLUSTER_METERS thành một cụm."""
    clusters = []
    for st in sorted(stops, key=lambda x: -x["minutes"]):
        target = None
        for c in clusters:
            if haversine_distance(c["lat"], c["lng"], st["lat"], st["lng"]) <= LOCATION_CLUSTER_METERS:
                target = c
                break
        if target is None:
            target = {"lat": st["lat"], "lng": st["lng"], "stops": []}
            clusters.append(target)
        target["stops"].append(st)
    out = []
    for c in clusters:
        ss = c["stops"]
        addr_count, station_count = {}, {}
        for s_ in ss:
            if s_["address"]:
                addr_count[s_["address"]] = addr_count.get(s_["address"], 0) + 1
            if s_["station"]:
                station_count[s_["station"]] = station_count.get(s_["station"], 0) + 1
        times = [t for s_ in ss for t in (s_["from"], s_["to"]) if t]
        out.append({
            "lat": c["lat"], "lng": c["lng"],
            "address": max(addr_count, key=addr_count.get) if addr_count else None,
            "station": max(station_count, key=station_count.get) if station_count else None,
            "visit_count": len(ss),
            "total_minutes": sum(s_["minutes"] for s_ in ss),
            "vehicles": sorted({s_["plate"] for s_ in ss}),
            "first_seen": min(times)[:19] if times else None,
            "last_seen": max(times)[:19] if times else None,
        })
    return out

def _address_key(value) -> str:
    """Khóa so trùng địa chỉ: chuẩn Unicode, chữ thường, bỏ dấu câu và khoảng trắng thừa."""
    if not value:
        return ""
    text = unicodedata.normalize("NFC", str(value)).lower()
    text = "".join(ch if ch.isalnum() else " " for ch in text)
    return " ".join(text.split())

def _merge_clusters_by_address(clusters: list) -> list:
    """Các cụm có cùng địa chỉ được gộp làm một, lấy tọa độ của cụm xe dừng nhiều nhất."""
    merged, order = {}, []
    for c in sorted(clusters, key=lambda x: (-x["visit_count"], -x["total_minutes"])):
        key = _address_key(c["address"])
        if not key:
            order.append(c)
            continue
        m = merged.get(key)
        if m is None:
            m = dict(c, vehicles=list(c["vehicles"]))
            merged[key] = m
            order.append(m)
            continue
        m["visit_count"] += c["visit_count"]
        m["total_minutes"] += c["total_minutes"]
        m["vehicles"] = sorted(set(m["vehicles"]) | set(c["vehicles"]))
        m["station"] = m["station"] or c["station"]
        firsts = [t for t in (m["first_seen"], c["first_seen"]) if t]
        lasts = [t for t in (m["last_seen"], c["last_seen"]) if t]
        m["first_seen"] = min(firsts) if firsts else None
        m["last_seen"] = max(lasts) if lasts else None
    return order

def _save_location_suggestions(clusters: list) -> dict:
    conn = get_db()
    cur = conn.cursor()
    try:
        # Địa chỉ / tên đã có trong danh mục điểm
        cur.execute("SELECT name, address, latitude, longitude, radius_m FROM locations WHERE is_active = TRUE")
        catalog = cur.fetchall()
        catalog_keys = {k for l in catalog for k in (_address_key(l["address"]), _address_key(l["name"])) if k}
        catalog_coords = [l for l in catalog if l["latitude"] is not None and l["longitude"] is not None]
        # Gợi ý đã từng lưu (mọi trạng thái: chờ duyệt, đã duyệt, đã bỏ qua)
        cur.execute("SELECT address, station_name, latitude, longitude FROM location_suggestions")
        existing = cur.fetchall()
        existing_keys = {_address_key(e["address"]) for e in existing if _address_key(e["address"])}
        existing_no_addr = [e for e in existing if not _address_key(e["address"])]
        inserted = skipped_catalog = skipped_existing = 0
        for c in _merge_clusters_by_address(clusters):
            key = _address_key(c["address"])
            if key and key in catalog_keys:
                skipped_catalog += 1
                continue
            if any(haversine_distance(l["latitude"], l["longitude"], c["lat"], c["lng"])
                   <= max(l["radius_m"] or DEFAULT_ORDER_POINT_RADIUS_M, LOCATION_CLUSTER_METERS) for l in catalog_coords):
                skipped_catalog += 1
                continue
            if key:
                if key in existing_keys:
                    skipped_existing += 1
                    continue
            elif any(haversine_distance(e["latitude"], e["longitude"], c["lat"], c["lng"])
                     <= LOCATION_CLUSTER_METERS for e in existing_no_addr):
                # Không có địa chỉ để so thì so theo tọa độ
                skipped_existing += 1
                continue
            cur.execute(
                """INSERT INTO location_suggestions (address, station_name, visit_count, total_minutes,
                   vehicle_count, vehicles, first_seen, last_seen, latitude, longitude)
                   VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s)""",
                (c["address"], c["station"], c["visit_count"], c["total_minutes"], len(c["vehicles"]),
                 ", ".join(c["vehicles"]), c["first_seen"], c["last_seen"], c["lat"], c["lng"]),
            )
            if key:
                existing_keys.add(key)
            else:
                existing_no_addr.append({"latitude": c["lat"], "longitude": c["lng"]})
            inserted += 1
        conn.commit()
        return {"inserted": inserted, "skipped_in_catalog": skipped_catalog, "skipped_existing": skipped_existing}
    finally:
        cur.close()
        conn.close()

def _run_location_scan(req: LocationScanRequest):
    def progress(msg):
        _location_scan["progress"] = msg
    result = {"stops": 0, "errors": []}
    try:
        stops = []
        if (req.vietmap_days or 0) > 0:
            try:
                vm = _vietmap_stops(req.vietmap_days, req.min_stop_minutes or 15, progress)
                stops += vm
            except Exception as e:
                result["errors"].append(f"Vietmap: {getattr(e, 'detail', e)}")
        if (req.binhanh_days or 0) > 0:
            try:
                ba = _binhanh_stops(req.binhanh_days, req.min_stop_minutes or 15, progress)
                stops += ba
            except Exception as e:
                result["errors"].append(f"Bình Anh: {getattr(e, 'detail', e)}")
        result["stops"] = len(stops)
        progress("Đang gom cụm và lưu gợi ý")
        clusters = _cluster_stops(stops)
        result["clusters"] = len(clusters)
        result.update(_save_location_suggestions(clusters))
        _location_scan["result"] = result
    except Exception as e:
        _location_scan["error"] = str(e)
        _location_scan["result"] = result
    finally:
        _location_scan["running"] = False
        _location_scan["finished_at"] = datetime.now(timezone.utc).isoformat()
        _location_scan["progress"] = "Hoàn tất" if not _location_scan["error"] else "Lỗi"

@app.post("/api/v1/locations/scan")
def start_location_scan(req: LocationScanRequest, current_user: dict = Depends(require_dispatch_staff)):
    with _location_scan_lock:
        if _location_scan["running"]:
            return {"started": False, "message": "Đang có một lượt quét chạy, vui lòng chờ", **_location_scan}
        _location_scan.update({"running": True, "started_at": datetime.now(timezone.utc).isoformat(),
                               "finished_at": None, "progress": "Bắt đầu quét", "result": None, "error": None})
    threading.Thread(target=_run_location_scan, args=(req,), daemon=True).start()
    return {"started": True, "message": "Đã bắt đầu quét lịch sử dừng đỗ", **_location_scan}

@app.get("/api/v1/locations/scan/status")
def location_scan_status(current_user: dict = Depends(require_dispatch_staff)):
    return dict(_location_scan)

@app.get("/api/v1/location-suggestions")
def get_location_suggestions(status_filter: Optional[str] = "PENDING", current_user: dict = Depends(require_dispatch_staff)):
    conn = get_db()
    cur = conn.cursor()
    st = (status_filter or "").strip().upper()
    if st in ("PENDING", "APPROVED", "IGNORED"):
        cur.execute("SELECT * FROM location_suggestions WHERE status = %s ORDER BY visit_count DESC, total_minutes DESC", (st,))
    else:
        cur.execute("SELECT * FROM location_suggestions ORDER BY visit_count DESC, total_minutes DESC")
    rows = cur.fetchall()
    cur.close()
    conn.close()
    return rows

@app.post("/api/v1/location-suggestions/bulk-approve")
def bulk_approve_location_suggestions(body: LocationSuggestionBulkApprove,
                                      current_user: dict = Depends(require_dispatch_staff)):
    """Duyệt nhiều gợi ý cùng lúc. Tên điểm = tên trạm hoặc địa chỉ GPS.
    Gợi ý nào lỗi (đã duyệt, trùng tên trong danh mục...) thì bỏ qua, các gợi ý khác vẫn được duyệt."""
    ids = list(dict.fromkeys(int(i) for i in (body.ids or [])))
    if not ids:
        raise HTTPException(status_code=400, detail="Chưa chọn gợi ý nào")
    if len(ids) > 1000:
        raise HTTPException(status_code=400, detail="Mỗi lần duyệt tối đa 1000 gợi ý")
    kind = _clean_kind(body.kind)
    conn = get_db()
    cur = conn.cursor()
    approved, skipped = [], []
    try:
        for sid in ids:
            cur.execute("SAVEPOINT bulk_item")
            try:
                cur.execute("SELECT * FROM location_suggestions WHERE id = %s", (sid,))
                sug = cur.fetchone()
                if not sug:
                    skipped.append({"id": sid, "reason": "Không tìm thấy gợi ý"}); cur.execute("RELEASE SAVEPOINT bulk_item"); continue
                if sug["status"] != "PENDING":
                    skipped.append({"id": sid, "reason": "Gợi ý không còn ở trạng thái chờ duyệt"}); cur.execute("RELEASE SAVEPOINT bulk_item"); continue
                name = _clean(sug["station_name"]) or _clean(sug["address"])
                if not name:
                    skipped.append({"id": sid, "reason": "Gợi ý không có tên hoặc địa chỉ"}); cur.execute("RELEASE SAVEPOINT bulk_item"); continue
                cur.execute("SELECT id FROM locations WHERE is_active = TRUE AND LOWER(name) = LOWER(%s)", (name,))
                if cur.fetchone():
                    skipped.append({"id": sid, "name": name, "reason": f"Điểm '{name}' đã có trong danh mục"}); cur.execute("RELEASE SAVEPOINT bulk_item"); continue
                cur.execute(
                    """INSERT INTO locations (name, address, kind, latitude, longitude, radius_m, note, source)
                       VALUES (%s, %s, %s, %s, %s, %s, NULL, %s) RETURNING id""",
                    (name, _clean(sug["address"]), kind, sug["latitude"], sug["longitude"], DEFAULT_ORDER_POINT_RADIUS_M, "GPS"),
                )
                loc_id = cur.fetchone()["id"]
                cur.execute(
                    "UPDATE location_suggestions SET status = 'APPROVED', location_id = %s, updated_at = CURRENT_TIMESTAMP WHERE id = %s",
                    (loc_id, sid),
                )
                cur.execute("RELEASE SAVEPOINT bulk_item")
                approved.append({"id": sid, "location_id": loc_id, "name": name})
            except Exception as e:
                cur.execute("ROLLBACK TO SAVEPOINT bulk_item")
                skipped.append({"id": sid, "reason": str(e)})
        conn.commit()
        cur.close()
        conn.close()
        return {"approved": len(approved), "skipped": len(skipped),
                "approved_items": approved, "skipped_items": skipped}
    except HTTPException:
        conn.rollback(); conn.close(); raise
    except Exception as e:
        conn.rollback(); conn.close()
        raise HTTPException(status_code=400, detail=str(e))

@app.post("/api/v1/location-suggestions/{suggestion_id}/approve", status_code=status.HTTP_201_CREATED)
def approve_location_suggestion(suggestion_id: int, body: LocationSuggestionApprove,
                                current_user: dict = Depends(require_dispatch_staff)):
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT * FROM location_suggestions WHERE id = %s", (suggestion_id,))
        sug = cur.fetchone()
        if not sug:
            raise HTTPException(status_code=404, detail="Không tìm thấy gợi ý")
        if sug["status"] == "APPROVED" and sug["location_id"]:
            raise HTTPException(status_code=400, detail="Gợi ý này đã được duyệt")
        name = _clean(body.name) or sug["station_name"] or sug["address"]
        if not name:
            raise HTTPException(status_code=400, detail="Tên điểm là bắt buộc")
        cur.execute("SELECT id FROM locations WHERE is_active = TRUE AND LOWER(name) = LOWER(%s)", (name,))
        if cur.fetchone():
            raise HTTPException(status_code=400, detail=f"Điểm '{name}' đã có trong danh mục")
        cust_ids = sorted({int(i) for i in (body.customer_ids or []) if int(i) > 0})
        cur.execute(
            """INSERT INTO locations (name, address, kind, latitude, longitude, radius_m, note, source, customer_ids)
               VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s) RETURNING *""",
            (name, _clean(body.address) or sug["address"], _clean_kind(body.kind),
             sug["latitude"], sug["longitude"], DEFAULT_ORDER_POINT_RADIUS_M, _clean(body.note), "GPS", cust_ids),
        )
        loc = cur.fetchone()
        cur.execute(
            "UPDATE location_suggestions SET status = 'APPROVED', location_id = %s, updated_at = CURRENT_TIMESTAMP WHERE id = %s",
            (loc["id"], suggestion_id),
        )
        conn.commit()
        cur.close()
        conn.close()
        return loc
    except HTTPException:
        conn.rollback(); conn.close(); raise
    except Exception as e:
        conn.rollback(); conn.close()
        raise HTTPException(status_code=400, detail=str(e))

@app.post("/api/v1/location-suggestions/{suggestion_id}/ignore")
def ignore_location_suggestion(suggestion_id: int, current_user: dict = Depends(require_dispatch_staff)):
    conn = get_db()
    cur = conn.cursor()
    cur.execute(
        "UPDATE location_suggestions SET status = 'IGNORED', updated_at = CURRENT_TIMESTAMP WHERE id = %s AND status = 'PENDING' RETURNING id",
        (suggestion_id,),
    )
    row = cur.fetchone()
    conn.commit()
    cur.close()
    conn.close()
    if not row:
        raise HTTPException(status_code=404, detail="Không tìm thấy gợi ý đang chờ duyệt")
    return {"message": "Đã bỏ qua gợi ý"}

@app.post("/api/v1/location-suggestions/{suggestion_id}/restore")
def restore_location_suggestion(suggestion_id: int, current_user: dict = Depends(require_dispatch_staff)):
    conn = get_db()
    cur = conn.cursor()
    cur.execute(
        "UPDATE location_suggestions SET status = 'PENDING', updated_at = CURRENT_TIMESTAMP WHERE id = %s AND status = 'IGNORED' RETURNING id",
        (suggestion_id,),
    )
    row = cur.fetchone()
    conn.commit()
    cur.close()
    conn.close()
    if not row:
        raise HTTPException(status_code=404, detail="Không tìm thấy gợi ý đã bỏ qua")
    return {"message": "Đã đưa gợi ý về hàng chờ duyệt"}

@app.get("/api/v1/gas-stations")
def get_gas_stations(current_user: dict = Depends(get_current_user)):
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("""
            SELECT gs.*,
                   COUNT(q.id) FILTER (WHERE q.is_active = TRUE) AS qr_count,
                   COALESCE(
                       ARRAY_AGG(q.plate_number ORDER BY q.plate_number ASC)
                       FILTER (WHERE q.id IS NOT NULL AND q.is_active = TRUE),
                       '{}'
                   ) AS qr_plates
            FROM gas_stations gs
            LEFT JOIN gas_station_vehicle_qr_codes q ON q.gas_station_id = gs.id
            GROUP BY gs.id
            ORDER BY gs.id ASC
        """)
        stations = cur.fetchall()
    except Exception:
        conn.rollback()
        cur.execute("SELECT * FROM gas_stations ORDER BY id ASC")
        stations = cur.fetchall()
    finally:
        cur.close()
        conn.close()
    return stations

@app.post("/api/v1/gas-stations", status_code=status.HTTP_201_CREATED)
def create_gas_station(gs: GasStationCreate, current_user: dict = Depends(get_current_user)):
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute(
            """INSERT INTO gas_stations (name, address, lat, lng, allowed_radius_meters, user_id)
               VALUES (%s, %s, %s, %s, %s, %s) RETURNING *""",
            (gs.name, gs.address, gs.lat, gs.lng, gs.allowed_radius_meters, gs.user_id)
        )
        conn.commit()
        created = cur.fetchone()
        cur.close()
        conn.close()
        return created
    except HTTPException:
        conn.rollback()
        conn.close()
        raise
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))

@app.put("/api/v1/gas-stations/{station_id}")
def update_gas_station(station_id: int, gs: GasStationCreate, current_user: dict = Depends(get_current_user)):
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute(
            """UPDATE gas_stations
               SET name = %s, address = %s, lat = %s, lng = %s, allowed_radius_meters = %s
               WHERE id = %s RETURNING *""",
            (gs.name, gs.address, gs.lat, gs.lng, gs.allowed_radius_meters, station_id)
        )
        conn.commit()
        updated = cur.fetchone()
        cur.close()
        conn.close()
        if not updated:
            raise HTTPException(status_code=404, detail="Khong tim thay cay dau")
        return updated
    except HTTPException:
        raise
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))


@app.delete("/api/v1/gas-stations/{station_id}")
def delete_gas_station(station_id: int, current_user: dict = Depends(get_current_user)):
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT * FROM gas_stations WHERE id = %s", (station_id,))
        existing = cur.fetchone()
        if not existing:
            cur.close()
            conn.close()
            raise HTTPException(status_code=404, detail="Khong tim thay cay dau")
        cur.execute("DELETE FROM gas_stations WHERE id = %s", (station_id,))
        conn.commit()
        cur.close()
        conn.close()
        return {"success": True, "deleted_id": station_id}
    except HTTPException:
        raise
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))


class GasStationQrUpsert(BaseModel):
    gas_station_id: int
    plate_number: str
    qr_image_url: str
    qr_code_label: Optional[str] = None
    note: Optional[str] = None
    is_active: bool = True


class GasStationQrUpdate(BaseModel):
    gas_station_id: Optional[int] = None
    plate_number: Optional[str] = None
    qr_image_url: Optional[str] = None
    qr_code_label: Optional[str] = None
    note: Optional[str] = None
    is_active: Optional[bool] = None


def _require_qr_manager(current_user: dict):
    roles = [str(r).strip().lower() for r in current_user.get("roles", [])]
    username = (current_user.get("username") or "").strip().lower()
    if username != "admin" and not any(r in ("admin", "manager", "dispatcher") for r in roles):
        raise HTTPException(
            status_code=403,
            detail="Chỉ tài khoản Quản lý, Điều phối hoặc Admin mới có quyền quản lý Mã QR Cây dầu",
        )


def _fetch_qr_rows(cur, gas_station_id: Optional[int] = None, plate_number: Optional[str] = None, active_only: bool = False):
    sql = """
        SELECT q.*,
               gs.name AS gas_station_name,
               gs.address AS gas_station_address,
               v.vehicle_type,
               v.ownership_type,
               v.default_driver_id,
               COALESCE(NULLIF(TRIM(u.full_name), ''), q.excel_driver_name) AS driver_name,
               u.username AS driver_username,
               COALESCE(NULLIF(TRIM(u.phone), ''), q.excel_driver_phone) AS driver_phone
        FROM gas_station_vehicle_qr_codes q
        JOIN gas_stations gs ON gs.id = q.gas_station_id
        LEFT JOIN vehicles v ON v.plate_number = q.plate_number
        LEFT JOIN users u ON u.id = v.default_driver_id
        WHERE 1=1
    """
    params = []
    if gas_station_id is not None:
        sql += " AND q.gas_station_id = %s"
        params.append(gas_station_id)
    if plate_number:
        norm = _normalize_plate(plate_number)
        sql += " AND REPLACE(REPLACE(REPLACE(UPPER(q.plate_number), '-', ''), '.', ''), ' ', '') = %s"
        params.append(norm)
    if active_only:
        sql += " AND q.is_active = TRUE"
    sql += " ORDER BY gs.name ASC, q.plate_number ASC, q.id DESC"
    cur.execute(sql, tuple(params))
    return cur.fetchall()


@app.get("/api/v1/gas-station-qr-codes")
def get_gas_station_qr_codes(
    gas_station_id: Optional[int] = None,
    plate_number: Optional[str] = None,
    active_only: bool = False,
    current_user: dict = Depends(get_current_user),
):
    _require_qr_manager(current_user)
    conn = get_db()
    cur = conn.cursor()
    try:
        return _fetch_qr_rows(cur, gas_station_id=gas_station_id, plate_number=plate_number, active_only=active_only)
    finally:
        cur.close()
        conn.close()


@app.get("/api/v1/gas-station-qr-codes/by-vehicle/{plate_number}")
def get_gas_station_qr_by_vehicle(
    plate_number: str,
    gas_station_id: Optional[int] = None,
    current_user: dict = Depends(get_current_user),
):
    _require_qr_manager(current_user)
    conn = get_db()
    cur = conn.cursor()
    try:
        rows = _fetch_qr_rows(cur, gas_station_id=gas_station_id, plate_number=plate_number, active_only=True)
        return {
            "plate_number": plate_number,
            "count": len(rows),
            "qr_codes": rows,
            "primary_qr": rows[0] if rows else None,
            "warning": "Lưu ý: Mã QR này chỉ có hiệu lực sử dụng cho 01 lần vào cây dầu (theo 01 lần phê duyệt đề xuất).",
        }
    finally:
        cur.close()
        conn.close()


@app.post("/api/v1/gas-station-qr-codes", status_code=status.HTTP_201_CREATED)
def upsert_gas_station_qr_code(
    body: GasStationQrUpsert,
    current_user: dict = Depends(get_current_user),
):
    _require_qr_manager(current_user)
    plate = _clean(body.plate_number)
    qr_url = _clean(body.qr_image_url)
    if not plate:
        raise HTTPException(status_code=400, detail="Vui lòng chọn hoặc nhập biển số phương tiện")
    if not qr_url:
        raise HTTPException(status_code=400, detail="Vui lòng tải lên hình ảnh Mã QR của cây dầu")

    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT id, name FROM gas_stations WHERE id = %s", (body.gas_station_id,))
        gs = cur.fetchone()
        if not gs:
            raise HTTPException(status_code=404, detail="Không tìm thấy cây dầu được chọn")

        # Chuẩn hóa biển số theo danh mục vehicles nếu khớp
        v_info = _find_vehicle(cur, plate)
        if v_info and v_info.get("plate_number"):
            plate = v_info["plate_number"]

        actor = current_user.get("full_name") or current_user.get("username") or "manager"
        cur.execute(
            """INSERT INTO gas_station_vehicle_qr_codes
                   (gas_station_id, plate_number, qr_image_url, qr_code_label, note, is_active, updated_by, updated_at)
               VALUES (%s, %s, %s, %s, %s, %s, %s, CURRENT_TIMESTAMP)
               ON CONFLICT (gas_station_id, plate_number) DO UPDATE SET
                   qr_image_url = EXCLUDED.qr_image_url,
                   qr_code_label = EXCLUDED.qr_code_label,
                   note = EXCLUDED.note,
                   is_active = EXCLUDED.is_active,
                   updated_by = EXCLUDED.updated_by,
                   updated_at = CURRENT_TIMESTAMP
               RETURNING *""",
            (
                body.gas_station_id,
                plate,
                qr_url,
                _clean(body.qr_code_label),
                _clean(body.note),
                body.is_active,
                actor,
            ),
        )
        saved = cur.fetchone()
        conn.commit()
        rows = _fetch_qr_rows(cur, gas_station_id=body.gas_station_id, plate_number=plate)
        return rows[0] if rows else saved
    except HTTPException:
        conn.rollback()
        raise
    except Exception as e:
        conn.rollback()
        raise HTTPException(status_code=400, detail=str(e))
    finally:
        cur.close()
        conn.close()


@app.put("/api/v1/gas-station-qr-codes/{qr_id}")
def update_gas_station_qr_code(
    qr_id: int,
    body: GasStationQrUpdate,
    current_user: dict = Depends(get_current_user),
):
    _require_qr_manager(current_user)
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT * FROM gas_station_vehicle_qr_codes WHERE id = %s", (qr_id,))
        existing = cur.fetchone()
        if not existing:
            raise HTTPException(status_code=404, detail="Không tìm thấy bản ghi Mã QR")

        new_station_id = body.gas_station_id if body.gas_station_id is not None else existing["gas_station_id"]
        new_plate = _clean(body.plate_number) if body.plate_number is not None else existing["plate_number"]
        v_info = _find_vehicle(cur, new_plate)
        if v_info and v_info.get("plate_number"):
            new_plate = v_info["plate_number"]
        new_url = _clean(body.qr_image_url) if body.qr_image_url is not None else existing["qr_image_url"]
        new_label = _clean(body.qr_code_label) if body.qr_code_label is not None else existing.get("qr_code_label")
        new_note = _clean(body.note) if body.note is not None else existing.get("note")
        new_active = body.is_active if body.is_active is not None else existing.get("is_active", True)

        if not new_plate or not new_url:
            raise HTTPException(status_code=400, detail="Biển số xe và ảnh Mã QR không được để trống")

        cur.execute(
            """SELECT id FROM gas_station_vehicle_qr_codes
               WHERE gas_station_id = %s AND LOWER(plate_number) = LOWER(%s) AND id <> %s""",
            (new_station_id, new_plate, qr_id),
        )
        if cur.fetchone():
            raise HTTPException(
                status_code=409,
                detail=f"Phương tiện {new_plate} đã có Mã QR tại cây dầu này. Hãy sửa trực tiếp trên bản ghi đó.",
            )

        actor = current_user.get("full_name") or current_user.get("username") or "manager"
        cur.execute(
            """UPDATE gas_station_vehicle_qr_codes
               SET gas_station_id = %s,
                   plate_number = %s,
                   qr_image_url = %s,
                   qr_code_label = %s,
                   note = %s,
                   is_active = %s,
                   updated_by = %s,
                   updated_at = CURRENT_TIMESTAMP
               WHERE id = %s RETURNING *""",
            (new_station_id, new_plate, new_url, new_label, new_note, new_active, actor, qr_id),
        )
        updated = cur.fetchone()
        conn.commit()
        rows = _fetch_qr_rows(cur, gas_station_id=new_station_id, plate_number=new_plate)
        return rows[0] if rows else updated
    except HTTPException:
        conn.rollback()
        raise
    except Exception as e:
        conn.rollback()
        raise HTTPException(status_code=400, detail=str(e))
    finally:
        cur.close()
        conn.close()


@app.delete("/api/v1/gas-station-qr-codes/{qr_id}")
def delete_gas_station_qr_code(
    qr_id: int,
    current_user: dict = Depends(get_current_user),
):
    _require_qr_manager(current_user)
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT id, plate_number FROM gas_station_vehicle_qr_codes WHERE id = %s", (qr_id,))
        existing = cur.fetchone()
        if not existing:
            raise HTTPException(status_code=404, detail="Không tìm thấy bản ghi Mã QR")
        cur.execute("DELETE FROM gas_station_vehicle_qr_codes WHERE id = %s", (qr_id,))
        conn.commit()
        return {"success": True, "deleted_id": qr_id, "plate_number": existing["plate_number"]}
    except HTTPException:
        conn.rollback()
        raise
    except Exception as e:
        conn.rollback()
        raise HTTPException(status_code=400, detail=str(e))
    finally:
        cur.close()
        conn.close()


# ----------------- NGHIỆP VỤ ĐỀ XUẤT ĐỔ DẦU, DUYỆT MỞ QR 1 LẦN & NGHIỆM THU (TASK T2) -----------------

QR_ONE_TIME_WARNING = "Lưu ý: Mã QR này chỉ có hiệu lực sử dụng cho 01 lần vào cây dầu (theo 01 lần phê duyệt đề xuất)."


class FuelRequestCreate(BaseModel):
    plate_number: str
    before_taplo_photo_url: str
    before_odo_km: Optional[float] = None
    gas_station_id: Optional[int] = None
    order_id: Optional[int] = None
    order_code: Optional[str] = None
    request_note: Optional[str] = None
    gps_lat: Optional[float] = None
    gps_lng: Optional[float] = None


class FuelRequestReview(BaseModel):
    action: str  # 'approve' | 'reject'
    gas_station_id: Optional[int] = None
    note: Optional[str] = None


class FuelRequestCancel(BaseModel):
    reason: Optional[str] = None


class FuelRequestComplete(BaseModel):
    after_taplo_photo_url: str
    fuel_tank_photo_url: str
    fuel_receipt_photo_url: str
    after_odo_km: Optional[float] = None
    liters_filled: Optional[float] = None
    note: Optional[str] = None
    gps_lat: Optional[float] = None
    gps_lng: Optional[float] = None


class FuelRequestAdminUpdate(BaseModel):
    plate_number: Optional[str] = None
    gas_station_id: Optional[int] = None
    gas_station_name: Optional[str] = None
    before_odo_km: Optional[float] = None
    after_odo_km: Optional[float] = None
    liters_filled: Optional[float] = None
    status: Optional[str] = None
    request_note: Optional[str] = None
    approved_note: Optional[str] = None
    completion_note: Optional[str] = None
    clear_ai_anomaly: Optional[bool] = None
    edit_reason: Optional[str] = None


def _resolve_qr_for_vehicle_and_station(cur, plate_number: str, gas_station_id: Optional[int] = None):
    norm = _normalize_plate(plate_number)
    if gas_station_id is not None:
        cur.execute(
            """SELECT q.*, gs.name AS gas_station_name, gs.address AS gas_station_address
               FROM gas_station_vehicle_qr_codes q
               JOIN gas_stations gs ON gs.id = q.gas_station_id
               WHERE q.is_active = TRUE
                 AND q.gas_station_id = %s
                 AND REPLACE(REPLACE(REPLACE(UPPER(q.plate_number), '-', ''), '.', ''), ' ', '') = %s
               ORDER BY q.id DESC LIMIT 1""",
            (gas_station_id, norm),
        )
        row = cur.fetchone()
        if row:
            return row

    cur.execute(
        """SELECT q.*, gs.name AS gas_station_name, gs.address AS gas_station_address
           FROM gas_station_vehicle_qr_codes q
           JOIN gas_stations gs ON gs.id = q.gas_station_id
           WHERE q.is_active = TRUE
             AND REPLACE(REPLACE(REPLACE(UPPER(q.plate_number), '-', ''), '.', ''), ' ', '') = %s
           ORDER BY q.id DESC LIMIT 1""",
        (norm,),
    )
    row = cur.fetchone()
    if row:
        return row

    if gas_station_id is not None:
        cur.execute(
            """SELECT q.*, gs.name AS gas_station_name, gs.address AS gas_station_address
               FROM gas_station_vehicle_qr_codes q
               JOIN gas_stations gs ON gs.id = q.gas_station_id
               WHERE q.is_active = TRUE AND q.gas_station_id = %s
               ORDER BY q.id DESC LIMIT 1""",
            (gas_station_id,),
        )
        row = cur.fetchone()
        if row:
            return row
    return None


def _format_fuel_request_row(row: dict, include_qr_for_manager: bool = False) -> dict:
    item = dict(row)
    st = (item.get("status") or "pending").strip().lower()
    # Quy tắc cốt lõi Yêu cầu 02:
    # Chỉ mở hiển thị Mã QR khi đề xuất ở trạng thái 'approved' (đã được Điều phối bấm Duyệt và chưa nghiệm thu đóng lượt đổ).
    # Ngay khi chụp đủ 2 ảnh nghiệm thu ('completed'), Mã QR tự động bị ẩn đi (qr_visible = False, active_qr_image_url = None).
    raw_qr_url = item.get("qr_image_url") or item.get("matched_qr_image_url")
    raw_qr_label = item.get("qr_code_label") or item.get("matched_qr_code_label")
    if st == "approved" and raw_qr_url:
        item["qr_visible"] = True
        item["active_qr_image_url"] = raw_qr_url
        item["active_qr_code_label"] = raw_qr_label or "Mã QR Cây dầu cố định theo xe"
        item["qr_warning"] = QR_ONE_TIME_WARNING
    else:
        item["qr_visible"] = False
        item["active_qr_image_url"] = None
        item["active_qr_code_label"] = raw_qr_label if include_qr_for_manager else None
        item["qr_warning"] = QR_ONE_TIME_WARNING if st == "approved" else None
        if not include_qr_for_manager:
            item["qr_image_url"] = None
            item.pop("matched_qr_image_url", None)
    return item


def _fetch_fuel_requests(
    cur,
    request_id: Optional[int] = None,
    plate_number: Optional[str] = None,
    status_filter: Optional[str] = None,
    gas_station_id: Optional[int] = None,
    driver_id: Optional[int] = None,
    date_from: Optional[str] = None,
    date_to: Optional[str] = None,
    driver_scope_user_id: Optional[int] = None,
    limit: int = 100,
    include_qr_for_manager: bool = False,
):
    sql = """
        SELECT fr.*,
               COALESCE(gs.name, fr.gas_station_name) AS resolved_gas_station_name,
               gs.address AS gas_station_address,
               v.vehicle_type,
               v.ownership_type,
               COALESCE(u.full_name, fr.driver_name, u.username) AS resolved_driver_name,
               u.phone AS driver_phone,
               (
                   SELECT q.qr_image_url
                   FROM gas_station_vehicle_qr_codes q
                   WHERE q.is_active = TRUE
                     AND REPLACE(REPLACE(REPLACE(UPPER(q.plate_number), '-', ''), '.', ''), ' ', '')
                         = REPLACE(REPLACE(REPLACE(UPPER(fr.plate_number), '-', ''), '.', ''), ' ', '')
                     AND (fr.gas_station_id IS NULL OR q.gas_station_id = fr.gas_station_id)
                   ORDER BY q.id DESC LIMIT 1
               ) AS matched_qr_image_url,
               (
                   SELECT q.qr_code_label
                   FROM gas_station_vehicle_qr_codes q
                   WHERE q.is_active = TRUE
                     AND REPLACE(REPLACE(REPLACE(UPPER(q.plate_number), '-', ''), '.', ''), ' ', '')
                         = REPLACE(REPLACE(REPLACE(UPPER(fr.plate_number), '-', ''), '.', ''), ' ', '')
                     AND (fr.gas_station_id IS NULL OR q.gas_station_id = fr.gas_station_id)
                   ORDER BY q.id DESC LIMIT 1
               ) AS matched_qr_code_label
        FROM fuel_requests fr
        LEFT JOIN gas_stations gs ON gs.id = fr.gas_station_id
        LEFT JOIN vehicles v ON v.plate_number = fr.plate_number
        LEFT JOIN users u ON u.id = fr.driver_id
        WHERE 1=1
    """
    params = []
    if request_id is not None:
        sql += " AND fr.id = %s"
        params.append(request_id)
    if plate_number:
        norm = _normalize_plate(plate_number)
        sql += " AND REPLACE(REPLACE(REPLACE(UPPER(fr.plate_number), '-', ''), '.', ''), ' ', '') = %s"
        params.append(norm)
    if status_filter and status_filter.strip().upper() != "ALL":
        sql += " AND LOWER(fr.status) = %s"
        params.append(status_filter.strip().lower())
    if gas_station_id is not None:
        sql += " AND fr.gas_station_id = %s"
        params.append(gas_station_id)
    if driver_id is not None:
        sql += " AND fr.driver_id = %s"
        params.append(driver_id)
    if driver_scope_user_id is not None:
        sql += " AND (fr.driver_id = %s OR v.default_driver_id = %s)"
        params.append(driver_scope_user_id)
        params.append(driver_scope_user_id)
    if date_from:
        sql += " AND fr.requested_at >= %s"
        params.append(date_from)
    if date_to:
        sql += " AND fr.requested_at <= %s"
        params.append(date_to)
    sql += " ORDER BY CASE WHEN fr.status = 'pending' THEN 0 WHEN fr.status = 'approved' THEN 1 ELSE 2 END, fr.requested_at DESC, fr.id DESC LIMIT %s"
    params.append(max(1, min(limit, 500)))
    cur.execute(sql, tuple(params))
    rows = cur.fetchall()
    return [_format_fuel_request_row(r, include_qr_for_manager=include_qr_for_manager) for r in rows]


@app.get("/api/v1/fuel-requests")
def get_fuel_requests(
    plate_number: Optional[str] = None,
    status: Optional[str] = None,
    gas_station_id: Optional[int] = None,
    driver_id: Optional[int] = None,
    date_from: Optional[str] = None,
    date_to: Optional[str] = None,
    limit: int = 100,
    current_user: dict = Depends(get_current_user),
    request: Request = None,
):
    roles = [str(r).strip().lower() for r in current_user.get("roles", [])]
    username = (current_user.get("username") or "").strip().lower()
    is_mgr = username == "admin" or any(r in ("admin", "manager", "dispatcher") for r in roles)
    cache_key = (
        bool(is_mgr),
        None if is_mgr else current_user.get("id"),
        (plate_number or "").strip().upper(),
        (status or "").strip().lower(),
        gas_station_id,
        driver_id if is_mgr else None,
        (date_from or "").strip(),
        (date_to or "").strip(),
        int(limit or 100),
    )

    def _build():
        conn = get_db()
        cur = conn.cursor()
        try:
            return _fetch_fuel_requests(
                cur,
                plate_number=plate_number,
                status_filter=status,
                gas_station_id=gas_station_id,
                driver_id=driver_id if is_mgr else None,
                date_from=date_from,
                date_to=date_to,
                driver_scope_user_id=None if is_mgr else current_user.get("id"),
                limit=limit,
                include_qr_for_manager=is_mgr,
            )
        finally:
            cur.close()
            conn.close()

    return cached_json_response(request, "fuel_requests", cache_key, _build)


@app.get("/api/v1/fuel-requests/active/{plate_number}")
def get_active_fuel_request_for_vehicle(
    plate_number: str,
    current_user: dict = Depends(get_current_user),
):
    conn = get_db()
    cur = conn.cursor()
    try:
        rows = _fetch_fuel_requests(
            cur,
            plate_number=plate_number,
            limit=10,
            include_qr_for_manager=False,
        )
        active = next((r for r in rows if r.get("status") in ("pending", "approved")), None)
        latest = rows[0] if rows else None
        lock = _evaluate_weekly_fuel_lock(
            cur,
            plate_number,
            driver_type=current_user.get("driver_type"),
        )
        return {
            "plate_number": plate_number,
            "active_request": active,
            "latest_request": latest,
            "history": rows[:5],
            "is_inspected": lock["is_inspected"],
            "fuel_locked": lock["fuel_locked"],
            "fuel_lock_reason": lock["fuel_lock_reason"],
            "inspection_deadline": lock["inspection_deadline"],
            "inspection_cycle": lock["inspection_cycle"],
        }
    finally:
        cur.close()
        conn.close()


@app.post("/api/v1/fuel-requests", status_code=status.HTTP_201_CREATED)
def create_fuel_request(
    body: FuelRequestCreate,
    current_user: dict = Depends(get_current_user),
):
    plate = _clean(body.plate_number)
    taplo_url = _clean(body.before_taplo_photo_url)
    if not plate:
        raise HTTPException(status_code=400, detail="Vui lòng chọn phương tiện cần đề xuất đổ dầu")
    if not taplo_url:
        raise HTTPException(
            status_code=400,
            detail="Bắt buộc phải chụp ảnh Đồng hồ taplo trước khi gửi đề xuất đổ dầu",
        )

    actor_name = current_user.get("full_name") or current_user.get("username") or "Tài xế"
    manual_before_odo = (
        float(body.before_odo_km)
        if body.before_odo_km is not None and float(body.before_odo_km) > 0
        else None
    )
    taplo_ocr: dict = {}
    try:
        taplo_ocr = resolve_or_run_verified_taplo_odo(
            get_db=get_db,
            upload_dir=UPLOAD_DIR,
            plate_number=plate,
            photo_url=taplo_url,
            context_label="đề xuất đổ dầu (trước khi đổ)",
            triggered_by=actor_name,
            cache_only=(manual_before_odo is not None),
        ) or {}
    except Exception:
        taplo_ocr = {}

    ai_before_odo = (
        float(taplo_ocr["odo_km"])
        if taplo_ocr.get("success") and taplo_ocr.get("odo_km")
        else None
    )
    final_before_odo = manual_before_odo if manual_before_odo is not None else ai_before_odo
    if final_before_odo is None or final_before_odo <= 0:
        raise HTTPException(
            status_code=400,
            detail="Vui lòng nhập số km đồng hồ Taplo hiện tại (ODO) hợp lệ.",
        )

    ai_conf = taplo_ocr.get("confidence")
    ai_summary = str(taplo_ocr.get("summary") or "").strip() or (
        f"AI đọc ODO trước đổ: {ai_before_odo:g} km"
        if ai_before_odo is not None
        else f"Tài xế nhập ODO trước đổ: {final_before_odo:g} km"
    )
    ai_anomaly_flag = bool(taplo_ocr.get("anomaly"))
    anomaly_parts = []
    if str(taplo_ocr.get("anomaly_note") or "").strip():
        anomaly_parts.append(str(taplo_ocr.get("anomaly_note")).strip())
    if (
        manual_before_odo is not None
        and ai_before_odo is not None
        and abs(manual_before_odo - ai_before_odo) > 20
    ):
        ai_anomaly_flag = True
        anomaly_parts.append(
            f"Tài xế nhập ODO trước đổ ({manual_before_odo:g} km) lệch so với ảnh ({ai_before_odo:g} km)."
        )
    ai_anomaly_note = " | ".join(dict.fromkeys(anomaly_parts)) or None
    ai_raw_json = json.dumps(taplo_ocr.get("extracted") or {}, ensure_ascii=False)
    ai_conv_id = taplo_ocr.get("conversation_id")
    ai_ocr_status = "done" if ai_before_odo is not None else "manual"

    conn = get_db()
    cur = conn.cursor()
    try:
        norm = _normalize_plate(plate)
        cur.execute(
            """SELECT plate_number, default_driver_id
               FROM vehicles
               WHERE REPLACE(REPLACE(REPLACE(UPPER(plate_number), '-', ''), '.', ''), ' ', '') = %s
               LIMIT 1""",
            (norm,),
        )
        v_row = cur.fetchone()
        canonical_plate = v_row["plate_number"] if v_row else plate.upper()

        fuel_lock = _evaluate_weekly_fuel_lock(
            cur,
            canonical_plate,
            driver_type=current_user.get("driver_type"),
        )
        if fuel_lock["fuel_locked"]:
            raise HTTPException(
                status_code=403,
                detail=fuel_lock["fuel_lock_reason"],
            )

        # Kiểm tra nếu xe đang có đề xuất pending hoặc approved chưa đóng lượt đổ
        cur.execute(
            """SELECT id, status FROM fuel_requests
               WHERE REPLACE(REPLACE(REPLACE(UPPER(plate_number), '-', ''), '.', ''), ' ', '') = %s
                 AND status IN ('pending', 'approved')
               ORDER BY id DESC LIMIT 1""",
            (norm,),
        )
        existing_open = cur.fetchone()
        if existing_open:
            if existing_open["status"] == "approved":
                raise HTTPException(
                    status_code=400,
                    detail=f"Xe {canonical_plate} đang có lệnh đổ dầu đã được duyệt mở Mã QR. Vui lòng chụp đủ 03 ảnh sau khi đổ dầu (Đồng hồ taplo, Miệng bình dầu đầy, Phiếu dầu) để đóng lượt đổ hiện tại trước khi tạo đề xuất mới.",
                )
            # Nếu đang pending thì cập nhật lại ảnh taplo/thông tin mới nhất của đề xuất đó (ODO bắt buộc do AI đọc)
            station_id = body.gas_station_id
            station_name = None
            qr_match = _resolve_qr_for_vehicle_and_station(cur, canonical_plate, station_id)
            if station_id is None and qr_match:
                station_id = qr_match["gas_station_id"]
                station_name = qr_match.get("gas_station_name")
            elif station_id is not None:
                cur.execute("SELECT id, name FROM gas_stations WHERE id = %s", (station_id,))
                gs = cur.fetchone()
                if gs:
                    station_name = gs["name"]

            cur.execute("SELECT id, full_name, username FROM users WHERE id = %s", (current_user["id"],))
            u_upd = cur.fetchone()
            upd_driver_id = u_upd["id"] if u_upd else current_user.get("id")
            upd_driver_username = (u_upd.get("username") if u_upd else None) or current_user.get("username")
            upd_driver_name = (u_upd.get("full_name") or u_upd.get("username") if u_upd else None) or current_user.get("username")
            cur.execute(
                """UPDATE fuel_requests
                   SET before_taplo_photo_url = %s,
                       before_odo_km = %s,
                       ai_before_odo_km = %s,
                       ai_confidence = %s,
                       ai_summary = %s,
                       ai_anomaly_flag = %s,
                       ai_anomaly_note = %s,
                       ai_raw_json = %s::jsonb,
                       ai_conversation_id = COALESCE(%s, ai_conversation_id),
                       ai_ocr_status = %s,
                       ai_processed_at = CURRENT_TIMESTAMP,
                       gas_station_id = COALESCE(%s, gas_station_id),
                       gas_station_name = COALESCE(%s, gas_station_name),
                       request_note = %s,
                       request_gps_lat = %s,
                       request_gps_lng = %s,
                       requested_at = CURRENT_TIMESTAMP,
                       updated_at = CURRENT_TIMESTAMP
                   WHERE id = %s RETURNING id""",
                (
                    taplo_url,
                    final_before_odo,
                    ai_before_odo,
                    ai_conf,
                    ai_summary,
                    ai_anomaly_flag,
                    ai_anomaly_note,
                    ai_raw_json,
                    ai_conv_id,
                    ai_ocr_status,
                    station_id,
                    station_name,
                    _clean(body.request_note),
                    body.gps_lat,
                    body.gps_lng,
                    existing_open["id"],
                ),
            )
            detail_parts = [f"Tài xế {upd_driver_name} cập nhật đề xuất đổ dầu #{existing_open['id']} xe {canonical_plate}"]
            if station_name:
                detail_parts.append(f"Cây dầu: {station_name}")
            detail_parts.append(f"ODO: {final_before_odo:g} km")
            if _clean(body.request_note):
                detail_parts.append(f"Ghi chú: {_clean(body.request_note)}")
            log_driver_activity(
                cur,
                user_id=upd_driver_id,
                username=upd_driver_username,
                full_name=upd_driver_name,
                role_code="driver",
                action="DE_XUAT_DO_DAU",
                action_detail=" | ".join(detail_parts),
                plate=canonical_plate,
            )
            conn.commit()
            rows = _fetch_fuel_requests(cur, request_id=existing_open["id"], include_qr_for_manager=False)
            result = rows[0] if rows else {"id": existing_open["id"]}
            _emit_event("fuel_request_created", result)
            return result

        station_id = body.gas_station_id
        station_name = None
        qr_match = _resolve_qr_for_vehicle_and_station(cur, canonical_plate, station_id)
        if station_id is None and qr_match:
            station_id = qr_match["gas_station_id"]
            station_name = qr_match.get("gas_station_name")
        elif station_id is not None:
            cur.execute("SELECT id, name FROM gas_stations WHERE id = %s", (station_id,))
            gs = cur.fetchone()
            if gs:
                station_name = gs["name"]

        cur.execute("SELECT id, full_name, username FROM users WHERE id = %s", (current_user["id"],))
        u_row = cur.fetchone()
        driver_id = u_row["id"] if u_row else None
        driver_username = (u_row.get("username") if u_row else None) or current_user.get("username")
        driver_name = (u_row.get("full_name") or u_row.get("username") if u_row else None) or current_user.get("username")

        cur.execute(
            """INSERT INTO fuel_requests (
                   plate_number, driver_id, driver_name,
                   gas_station_id, gas_station_name,
                   order_id, order_code,
                   before_taplo_photo_url, before_odo_km,
                   ai_before_odo_km, ai_confidence, ai_summary,
                   ai_anomaly_flag, ai_anomaly_note, ai_raw_json,
                   ai_conversation_id, ai_ocr_status, ai_processed_at,
                   request_note, request_gps_lat, request_gps_lng,
                   status, qr_code_id, qr_image_url, qr_code_label,
                   requested_at, updated_at
               )
               VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s::jsonb, %s, %s, CURRENT_TIMESTAMP, %s, %s, %s, 'pending', %s, %s, %s, CURRENT_TIMESTAMP, CURRENT_TIMESTAMP)
               RETURNING id""",
            (
                canonical_plate,
                driver_id,
                driver_name,
                station_id,
                station_name,
                body.order_id,
                _clean(body.order_code),
                taplo_url,
                final_before_odo,
                ai_before_odo,
                ai_conf,
                ai_summary,
                ai_anomaly_flag,
                ai_anomaly_note,
                ai_raw_json,
                ai_conv_id,
                ai_ocr_status,
                _clean(body.request_note),
                body.gps_lat,
                body.gps_lng,
                qr_match["id"] if qr_match else None,
                qr_match["qr_image_url"] if qr_match else None,
                qr_match.get("qr_code_label") if qr_match else None,
            ),
        )
        new_id = cur.fetchone()["id"]
        detail_parts = [f"Tài xế {driver_name} gửi đề xuất đổ dầu #{new_id} xe {canonical_plate}"]
        if station_name:
            detail_parts.append(f"Cây dầu: {station_name}")
        detail_parts.append(f"ODO: {final_before_odo:g} km")
        if _clean(body.request_note):
            detail_parts.append(f"Ghi chú: {_clean(body.request_note)}")
        log_driver_activity(
            cur,
            user_id=driver_id,
            username=driver_username,
            full_name=driver_name,
            role_code="driver",
            action="DE_XUAT_DO_DAU",
            action_detail=" | ".join(detail_parts),
            plate=canonical_plate,
        )
        _record_vehicle_odo_history(
            cur,
            plate_number=canonical_plate,
            source_type="fuel_before",
            source_id=new_id,
            order_code=_clean(body.order_code),
            odo_km=final_before_odo,
            km_ocr=ai_before_odo,
            photo_url=taplo_url,
            recorded_by=driver_name,
            note=" | ".join(detail_parts),
            anomaly_flag=bool(ai_anomaly_flag),
            anomaly_note=ai_anomaly_note,
        )
        conn.commit()
        rows = _fetch_fuel_requests(cur, request_id=new_id, include_qr_for_manager=False)
        result = rows[0] if rows else {"id": new_id}
        _emit_event("fuel_request_created", result)
        return result
    except HTTPException:
        conn.rollback()
        raise
    except Exception as e:
        conn.rollback()
        raise HTTPException(status_code=400, detail=str(e))
    finally:
        cur.close()
        conn.close()



@app.post("/api/v1/fuel-requests/{request_id}/review")
def review_fuel_request(
    request_id: int,
    body: FuelRequestReview,
    current_user: dict = Depends(get_current_user),
):
    _require_qr_manager(current_user)
    act = (body.action or "").strip().lower()
    if act not in ("approve", "approved", "reject", "rejected"):
        raise HTTPException(status_code=400, detail="Hành động phê duyệt phải là 'approve' hoặc 'reject'")

    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT * FROM fuel_requests WHERE id = %s", (request_id,))
        fr = cur.fetchone()
        if not fr:
            raise HTTPException(status_code=404, detail="Không tìm thấy đề xuất đổ dầu")

        cur.execute("SELECT id, full_name, username FROM users WHERE id = %s", (current_user["id"],))
        u_row = cur.fetchone()
        approver_id = u_row["id"] if u_row else None
        approver_name = (u_row.get("full_name") or u_row.get("username") if u_row else None) or current_user.get("username")

        fr_driver_id = fr.get("driver_id")
        fr_driver_user = None
        if fr_driver_id:
            cur.execute("SELECT username, full_name FROM users WHERE id = %s", (fr_driver_id,))
            fr_driver_user = cur.fetchone()

        if act in ("reject", "rejected"):
            cur.execute(
                """UPDATE fuel_requests
                   SET status = 'rejected',
                       approved_by_id = %s,
                       approved_by_name = %s,
                       approved_note = %s,
                       approved_at = CURRENT_TIMESTAMP,
                       updated_at = CURRENT_TIMESTAMP
                   WHERE id = %s""",
                (approver_id, approver_name, _clean(body.note), request_id),
            )
            rej_detail = f"{approver_name} đã từ chối đề xuất đổ dầu #{request_id} xe {fr['plate_number']}"
            if _clean(body.note):
                rej_detail += f" | Lý do: {_clean(body.note)}"
            log_driver_activity(
                cur,
                user_id=fr_driver_id,
                username=fr_driver_user["username"] if fr_driver_user else None,
                full_name=(fr_driver_user["full_name"] if fr_driver_user else None) or fr.get("driver_name"),
                role_code="driver",
                action="TU_CHOI_DO_DAU",
                action_detail=rej_detail,
                plate=fr["plate_number"],
            )
            conn.commit()
            rows = _fetch_fuel_requests(cur, request_id=request_id, include_qr_for_manager=True)
            result = rows[0] if rows else {"id": request_id, "status": "rejected"}
            _emit_event("fuel_request_reviewed", result, target_user_id=fr.get("driver_id"))
            return result

        # Duyệt mở Mã QR 1 lần cho xe (kiểm tra khóa dầu tự động nếu quá 23:59 Thứ Bảy chưa đủ 5 ảnh)
        fuel_lock = _evaluate_weekly_fuel_lock(cur, fr["plate_number"])
        if fuel_lock["fuel_locked"]:
            raise HTTPException(
                status_code=403,
                detail=fuel_lock["fuel_lock_reason"],
            )
        target_station_id = body.gas_station_id if body.gas_station_id is not None else fr.get("gas_station_id")
        qr_match = _resolve_qr_for_vehicle_and_station(cur, fr["plate_number"], target_station_id)
        qr_id = qr_match["id"] if qr_match else fr.get("qr_code_id")
        qr_url = qr_match["qr_image_url"] if qr_match else fr.get("qr_image_url")
        qr_label = qr_match.get("qr_code_label") if qr_match else fr.get("qr_code_label")
        station_name = (qr_match.get("gas_station_name") if qr_match else None) or fr.get("gas_station_name")
        if qr_match and target_station_id is None:
            target_station_id = qr_match["gas_station_id"]

        if not qr_url:
            raise HTTPException(
                status_code=400,
                detail=f"Xe {fr['plate_number']} chưa được gắn ảnh Mã QR Cây dầu. Vui lòng tải lên ảnh Mã QR cho xe tại màn hình Quản lý Cây dầu trước khi duyệt.",
            )

        cur.execute(
            """UPDATE fuel_requests
               SET status = 'approved',
                   gas_station_id = %s,
                   gas_station_name = COALESCE(%s, gas_station_name),
                   qr_code_id = %s,
                   qr_image_url = %s,
                   qr_code_label = %s,
                   approved_by_id = %s,
                   approved_by_name = %s,
                   approved_note = %s,
                   approved_at = CURRENT_TIMESTAMP,
                   updated_at = CURRENT_TIMESTAMP
               WHERE id = %s""",
            (
                target_station_id,
                station_name,
                qr_id,
                qr_url,
                qr_label,
                approver_id,
                approver_name,
                _clean(body.note),
                request_id,
            ),
        )
        app_detail = f"{approver_name} đã duyệt đề xuất đổ dầu #{request_id} xe {fr['plate_number']}"
        if station_name:
            app_detail += f" tại {station_name}"
        app_detail += " (Mở Mã QR 1 lần)"
        if _clean(body.note):
            app_detail += f" | Ghi chú: {_clean(body.note)}"
        log_driver_activity(
            cur,
            user_id=fr_driver_id,
            username=fr_driver_user["username"] if fr_driver_user else None,
            full_name=(fr_driver_user["full_name"] if fr_driver_user else None) or fr.get("driver_name"),
            role_code="driver",
            action="DUYET_DO_DAU",
            action_detail=app_detail,
            plate=fr["plate_number"],
        )
        conn.commit()
        rows = _fetch_fuel_requests(cur, request_id=request_id, include_qr_for_manager=True)
        result = rows[0] if rows else {"id": request_id, "status": "approved"}
        _emit_event("fuel_request_reviewed", result, target_user_id=fr.get("driver_id"))
        return result
    except HTTPException:
        conn.rollback()
        raise
    except Exception as e:
        conn.rollback()
        raise HTTPException(status_code=400, detail=str(e))
    finally:
        cur.close()
        conn.close()



@app.post("/api/v1/fuel-requests/{request_id}/complete")
def complete_fuel_request(
    request_id: int,
    body: FuelRequestComplete,
    current_user: dict = Depends(get_current_user),
):
    after_taplo = _clean(body.after_taplo_photo_url)
    tank_photo = _clean(body.fuel_tank_photo_url)
    receipt_photo = _clean(body.fuel_receipt_photo_url)
    if not after_taplo or not tank_photo or not receipt_photo:
        raise HTTPException(
            status_code=400,
            detail="Bắt buộc phải chụp đủ 03 ảnh sau khi đổ dầu: (1) Ảnh Đồng hồ taplo sau khi đổ, (2) Ảnh Miệng bình dầu đầy và (3) Ảnh Phiếu dầu để đóng lượt đổ và ẩn Mã QR.",
        )

    conn_check = get_db()
    cur_check = conn_check.cursor()
    try:
        cur_check.execute("SELECT * FROM fuel_requests WHERE id = %s", (request_id,))
        fr_check = cur_check.fetchone()
    finally:
        cur_check.close()
        conn_check.close()

    if not fr_check:
        raise HTTPException(status_code=404, detail="Không tìm thấy đề xuất đổ dầu")
    if fr_check.get("status") != "approved":
        raise HTTPException(
            status_code=400,
            detail="Chỉ có thể nghiệm thu đóng lượt đổ đối với đề xuất đã được Điều phối phê duyệt.",
        )

    actor_name = current_user.get("full_name") or current_user.get("username") or "Tài xế"
    manual_after_odo = (
        float(body.after_odo_km)
        if body.after_odo_km is not None and float(body.after_odo_km) > 0
        else None
    )
    taplo_ocr: dict = {}
    try:
        taplo_ocr = resolve_or_run_verified_taplo_odo(
            get_db=get_db,
            upload_dir=UPLOAD_DIR,
            plate_number=fr_check["plate_number"],
            photo_url=after_taplo,
            context_label="nghiệm thu sau khi đổ dầu",
            triggered_by=actor_name,
            cache_only=(manual_after_odo is not None),
        ) or {}
    except Exception:
        taplo_ocr = {}

    ai_after_odo = (
        float(taplo_ocr["odo_km"])
        if taplo_ocr.get("success") and taplo_ocr.get("odo_km")
        else None
    )
    final_after_odo = manual_after_odo if manual_after_odo is not None else ai_after_odo
    if final_after_odo is None or final_after_odo <= 0:
        raise HTTPException(
            status_code=400,
            detail="Vui lòng nhập số km đồng hồ Taplo sau khi đổ dầu hợp lệ.",
        )

    after_anomaly_flag = bool(taplo_ocr.get("anomaly"))
    after_notes = []
    if str(taplo_ocr.get("anomaly_note") or "").strip():
        after_notes.append(str(taplo_ocr.get("anomaly_note")).strip())
    if (
        manual_after_odo is not None
        and ai_after_odo is not None
        and abs(manual_after_odo - ai_after_odo) > 20
    ):
        after_anomaly_flag = True
        after_notes.append(
            f"Tài xế nhập ODO sau đổ ({manual_after_odo:g} km) lệch so với ảnh ({ai_after_odo:g} km)."
        )
    existing_before = fr_check.get("before_odo_km")
    if existing_before is not None:
        try:
            before_val = float(existing_before)
            if final_after_odo < before_val:
                after_anomaly_flag = True
                after_notes.append(
                    f"ODO sau đổ ({final_after_odo:g} km) nhỏ hơn ODO trước đổ ({before_val:g} km)."
                )
        except Exception:
            pass
    merged_note_parts = []
    if str(fr_check.get("ai_anomaly_note") or "").strip():
        merged_note_parts.append(str(fr_check.get("ai_anomaly_note")).strip())
    merged_note_parts.extend(after_notes)
    final_anomaly_note = " | ".join(dict.fromkeys(merged_note_parts)) or None

    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT * FROM fuel_requests WHERE id = %s", (request_id,))
        fr = cur.fetchone()
        if not fr:
            raise HTTPException(status_code=404, detail="Không tìm thấy đề xuất đổ dầu")
        if fr.get("status") != "approved":
            raise HTTPException(
                status_code=400,
                detail="Chỉ có thể nghiệm thu đóng lượt đổ đối với đề xuất đã được Điều phối phê duyệt.",
            )

        cur.execute(
            """UPDATE fuel_requests
               SET status = 'completed',
                   after_taplo_photo_url = %s,
                   after_odo_km = %s,
                   ai_after_odo_km = %s,
                   ai_anomaly_flag = COALESCE(ai_anomaly_flag, FALSE) OR %s,
                   ai_anomaly_note = COALESCE(%s, ai_anomaly_note),
                   fuel_tank_photo_url = %s,
                   fuel_receipt_photo_url = %s,
                   liters_filled = %s,
                   completion_note = %s,
                   completion_gps_lat = %s,
                   completion_gps_lng = %s,
                   completed_at = CURRENT_TIMESTAMP,
                   updated_at = CURRENT_TIMESTAMP
               WHERE id = %s""",
            (
                after_taplo,
                final_after_odo,
                ai_after_odo,
                after_anomaly_flag,
                final_anomaly_note,
                tank_photo,
                receipt_photo,
                body.liters_filled,
                _clean(body.note),
                body.gps_lat,
                body.gps_lng,
                request_id,
            ),
        )
        comp_driver_id = fr.get("driver_id") or current_user.get("id")
        comp_driver_user = None
        if comp_driver_id:
            cur.execute("SELECT username, full_name FROM users WHERE id = %s", (comp_driver_id,))
            comp_driver_user = cur.fetchone()
        comp_name = (
            (comp_driver_user["full_name"] if comp_driver_user else None)
            or fr.get("driver_name")
            or current_user.get("full_name")
            or current_user.get("username")
        )
        comp_parts = [f"Tài xế {comp_name} hoàn tất nghiệm thu đổ dầu #{request_id} xe {fr['plate_number']}"]
        comp_parts.append(f"ODO sau đổ: {final_after_odo:g} km")
        if body.liters_filled is not None:
            comp_parts.append(f"Số lít: {body.liters_filled:g} lít")
        if _clean(body.note):
            comp_parts.append(f"Ghi chú: {_clean(body.note)}")
        log_driver_activity(
            cur,
            user_id=comp_driver_id,
            username=(comp_driver_user["username"] if comp_driver_user else None) or current_user.get("username"),
            full_name=comp_name,
            role_code="driver",
            action="HOAN_TAT_DO_DAU",
            action_detail=" | ".join(comp_parts),
            plate=fr["plate_number"],
        )
        _record_vehicle_odo_history(
            cur,
            plate_number=fr["plate_number"],
            source_type="fuel_after",
            source_id=request_id,
            order_code=fr.get("order_code"),
            odo_km=final_after_odo,
            km_ocr=ai_after_odo,
            liters_filled=body.liters_filled,
            photo_url=after_taplo,
            extra_photo_url=receipt_photo,
            recorded_by=comp_name,
            note=" | ".join(comp_parts),
            anomaly_flag=bool(after_anomaly_flag),
            anomaly_note=final_anomaly_note,
        )
        conn.commit()
        rows = _fetch_fuel_requests(cur, request_id=request_id, include_qr_for_manager=False)
        result = rows[0] if rows else {"id": request_id, "status": "completed", "qr_visible": False}
        _emit_event("fuel_request_completed", result)
        trigger_fuel_ocr_background(
            get_db=get_db,
            upload_dir=UPLOAD_DIR,
            fetch_fuel_requests_fn=_fetch_fuel_requests,
            emit_event_fn=_emit_event,
            request_id=request_id,
            stage="after",
        )
        return result
    except HTTPException:
        conn.rollback()
        raise
    except Exception as e:
        conn.rollback()
        raise HTTPException(status_code=400, detail=str(e))
    finally:
        cur.close()
        conn.close()


@app.post("/api/v1/fuel-requests/{request_id}/cancel")
def cancel_fuel_request(
    request_id: int,
    body: FuelRequestCancel = None,
    current_user: dict = Depends(get_current_user),
):
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT * FROM fuel_requests WHERE id = %s", (request_id,))
        fr = cur.fetchone()
        if not fr:
            raise HTTPException(status_code=404, detail="Không tìm thấy đề xuất đổ dầu")
        
        cur_status = (fr.get("status") or "").strip().lower()
        if cur_status not in ("pending", "approved"):
            raise HTTPException(
                status_code=400,
                detail=f"Không thể hủy đề xuất ở trạng thái '{cur_status}'",
            )
        
        user_roles = [str(r).strip().lower() for r in current_user.get("roles", [])]
        user_id = current_user.get("id")
        is_manager = current_user.get("username") == "admin" or any(r in ("admin", "manager", "dispatcher") for r in user_roles)
        is_owner_driver = fr.get("driver_id") == user_id
        
        if not is_manager and not is_owner_driver:
            raise HTTPException(status_code=403, detail="Bạn không có quyền hủy đề xuất đổ dầu này")
        
        canceller_name = current_user.get("full_name") or current_user.get("username") or "Người dùng"
        reason_txt = _clean((body.reason if body else None) or "Tài xế/Điều phối chủ động hủy phiên đổ dầu")
        
        cur.execute(
            """UPDATE fuel_requests
               SET status = 'cancelled',
                   cancelled_at = CURRENT_TIMESTAMP,
                   cancelled_by_name = %s,
                   cancel_reason = %s,
                   updated_at = CURRENT_TIMESTAMP
               WHERE id = %s""",
            (canceller_name, reason_txt, request_id),
        )
        
        _record_activity_log(
            cur,
            user_id=user_id,
            username=current_user.get("username"),
            full_name=canceller_name,
            role_code=user_roles[0] if user_roles else "driver",
            action="HUY_DE_XUAT_DO_DAU",
            action_detail=f"{canceller_name} đã hủy phiên đổ dầu #{request_id} xe {fr['plate_number']} (Lý do: {reason_txt})",
            plate=fr["plate_number"],
        )
        conn.commit()
        
        rows = _fetch_fuel_requests(cur, request_id=request_id, limit=1, include_qr_for_manager=True)
        result = rows[0] if rows else {"id": request_id, "status": "cancelled"}
        _emit_event("fuel_request_cancelled", result, target_user_id=fr.get("driver_id"))
        return result
    except HTTPException:
        conn.rollback()
        raise
    except Exception as e:
        conn.rollback()
        raise HTTPException(status_code=400, detail=str(e))
    finally:
        cur.close()
        conn.close()


VALID_FUEL_REQUEST_STATUSES = ("pending", "approved", "completed", "rejected", "cancelled")


@app.put("/api/v1/fuel-requests/{request_id}")
@app.patch("/api/v1/fuel-requests/{request_id}")
def admin_update_fuel_request(
    request_id: int,
    body: FuelRequestAdminUpdate,
    current_user: dict = Depends(require_admin),
):
    """Chỉ Quản trị viên (admin) mới được phép chỉnh sửa thông tin đề xuất đổ dầu khi có sai lệch."""
    fields_set = set(getattr(body, "model_fields_set", set()) or set())
    if not fields_set:
        raise HTTPException(status_code=400, detail="Không có trường dữ liệu nào cần cập nhật.")

    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT * FROM fuel_requests WHERE id = %s", (request_id,))
        existing = cur.fetchone()
        if not existing:
            raise HTTPException(status_code=404, detail="Không tìm thấy đề xuất đổ dầu")

        updates: List[str] = []
        params: List[Any] = []
        changes_desc: List[str] = []

        def _fmt_val(v: Any) -> str:
            if v is None or v == "":
                return "--"
            if isinstance(v, float):
                return f"{v:g}"
            return str(v)

        new_plate = existing.get("plate_number")
        if "plate_number" in fields_set:
            cleaned_plate = _clean(body.plate_number)
            if not cleaned_plate:
                raise HTTPException(status_code=400, detail="Biển số xe không được để trống.")
            if cleaned_plate != existing.get("plate_number"):
                updates.append("plate_number = %s")
                params.append(cleaned_plate)
                changes_desc.append(f"Biển số: {_fmt_val(existing.get('plate_number'))} -> {cleaned_plate}")
            new_plate = cleaned_plate

        new_station_id = existing.get("gas_station_id")
        if "gas_station_id" in fields_set:
            if body.gas_station_id is not None:
                cur.execute(
                    "SELECT id, name FROM gas_stations WHERE id = %s LIMIT 1",
                    (body.gas_station_id,),
                )
                gs_row = cur.fetchone()
                if not gs_row:
                    raise HTTPException(status_code=404, detail="Không tìm thấy cây dầu đã chọn.")
                new_station_id = gs_row["id"]
                resolved_gs_name = gs_row["name"]
                updates.append("gas_station_id = %s")
                params.append(new_station_id)
                updates.append("gas_station_name = %s")
                params.append(resolved_gs_name)
                if new_station_id != existing.get("gas_station_id") or resolved_gs_name != existing.get("gas_station_name"):
                    changes_desc.append(
                        f"Cây dầu: {_fmt_val(existing.get('gas_station_name'))} -> {resolved_gs_name}"
                    )
            else:
                updates.append("gas_station_id = NULL")
                new_station_id = None
                if "gas_station_name" not in fields_set:
                    updates.append("gas_station_name = NULL")
        elif "gas_station_name" in fields_set:
            cleaned_gs = _clean(body.gas_station_name)
            if cleaned_gs != existing.get("gas_station_name"):
                updates.append("gas_station_name = %s")
                params.append(cleaned_gs)
                changes_desc.append(
                    f"Cây dầu: {_fmt_val(existing.get('gas_station_name'))} -> {_fmt_val(cleaned_gs)}"
                )

        new_before_odo = existing.get("before_odo_km")
        if "before_odo_km" in fields_set:
            if body.before_odo_km is not None:
                val = float(body.before_odo_km)
                if val < 0:
                    raise HTTPException(status_code=400, detail="Chỉ số ODO trước đổ không hợp lệ (không được âm).")
                new_before_odo = val if val > 0 else None
            else:
                new_before_odo = None
            if new_before_odo != existing.get("before_odo_km"):
                updates.append("before_odo_km = %s")
                params.append(new_before_odo)
                changes_desc.append(
                    f"ODO trước: {_fmt_val(existing.get('before_odo_km'))} -> {_fmt_val(new_before_odo)} km"
                )

        new_after_odo = existing.get("after_odo_km")
        if "after_odo_km" in fields_set:
            if body.after_odo_km is not None:
                val = float(body.after_odo_km)
                if val < 0:
                    raise HTTPException(status_code=400, detail="Chỉ số ODO sau đổ không hợp lệ (không được âm).")
                new_after_odo = val if val > 0 else None
            else:
                new_after_odo = None
            if new_after_odo != existing.get("after_odo_km"):
                updates.append("after_odo_km = %s")
                params.append(new_after_odo)
                changes_desc.append(
                    f"ODO sau: {_fmt_val(existing.get('after_odo_km'))} -> {_fmt_val(new_after_odo)} km"
                )

        if (
            new_before_odo is not None
            and new_after_odo is not None
            and float(new_before_odo) > 0
            and float(new_after_odo) > 0
            and float(new_after_odo) < float(new_before_odo)
        ):
            raise HTTPException(
                status_code=400,
                detail=f"Chỉ số ODO sau đổ ({float(new_after_odo):g} km) không thể nhỏ hơn ODO trước đổ ({float(new_before_odo):g} km).",
            )

        new_liters = existing.get("liters_filled")
        if "liters_filled" in fields_set:
            if body.liters_filled is not None:
                val = float(body.liters_filled)
                if val < 0:
                    raise HTTPException(status_code=400, detail="Số lít dầu không hợp lệ (không được âm).")
                new_liters = val
            else:
                new_liters = None
            if new_liters != existing.get("liters_filled"):
                updates.append("liters_filled = %s")
                params.append(new_liters)
                changes_desc.append(
                    f"Số lít: {_fmt_val(existing.get('liters_filled'))} -> {_fmt_val(new_liters)} lít"
                )

        new_status = (existing.get("status") or "pending").strip().lower()
        actor_name = current_user.get("full_name") or current_user.get("username") or "admin"
        if "status" in fields_set and body.status is not None:
            st_norm = body.status.strip().lower()
            if st_norm not in VALID_FUEL_REQUEST_STATUSES:
                raise HTTPException(
                    status_code=400,
                    detail=f"Trạng thái không hợp lệ. Chỉ chấp nhận: {', '.join(VALID_FUEL_REQUEST_STATUSES)}.",
                )
            if st_norm != new_status:
                updates.append("status = %s")
                params.append(st_norm)
                changes_desc.append(f"Trạng thái: {new_status} -> {st_norm}")
                if st_norm == "approved" and existing.get("approved_at") is None:
                    updates.append("approved_at = CURRENT_TIMESTAMP")
                    updates.append("approved_by_id = COALESCE(approved_by_id, %s)")
                    params.append(current_user.get("id"))
                    updates.append("approved_by_name = COALESCE(approved_by_name, %s)")
                    params.append(actor_name)
                if st_norm == "completed" and existing.get("completed_at") is None:
                    updates.append("completed_at = CURRENT_TIMESTAMP")
                new_status = st_norm

        for note_col in ("request_note", "approved_note", "completion_note"):
            if note_col in fields_set:
                cleaned_note = _clean(getattr(body, note_col))
                if cleaned_note != existing.get(note_col):
                    updates.append(f"{note_col} = %s")
                    params.append(cleaned_note)
                    changes_desc.append(f"Cập nhật {note_col}")

        cleared_anomaly = False
        if "clear_ai_anomaly" in fields_set and body.clear_ai_anomaly is not None:
            if body.clear_ai_anomaly:
                updates.append("ai_anomaly_flag = FALSE")
                updates.append("ai_anomaly_note = NULL")
                cleared_anomaly = True
                if existing.get("ai_anomaly_flag"):
                    changes_desc.append("Gỡ cờ cảnh báo lệch AI")
            else:
                updates.append("ai_anomaly_flag = TRUE")

        if updates:
            updates.append("updated_at = CURRENT_TIMESTAMP")
            params.append(request_id)
            cur.execute(
                f"UPDATE fuel_requests SET {', '.join(updates)} WHERE id = %s",
                tuple(params),
            )

            # Đồng bộ số ODO & số lít sang bảng lịch sử ODO để báo cáo T7 luôn nhất quán
            try:
                if (
                    "before_odo_km" in fields_set
                    or "plate_number" in fields_set
                    or cleared_anomaly
                ) and new_before_odo is not None and float(new_before_odo) > 0:
                    cur.execute(
                        """UPDATE vehicle_odo_history
                           SET plate_number = %s,
                               odo_km = %s,
                               anomaly_flag = CASE WHEN %s THEN FALSE ELSE anomaly_flag END,
                               anomaly_note = CASE WHEN %s THEN NULL ELSE anomaly_note END
                           WHERE source_type = 'fuel_before' AND source_id = %s""",
                        (new_plate, float(new_before_odo), cleared_anomaly, cleared_anomaly, request_id),
                    )
                if (
                    "after_odo_km" in fields_set
                    or "liters_filled" in fields_set
                    or "plate_number" in fields_set
                    or cleared_anomaly
                ):
                    cur.execute(
                        """UPDATE vehicle_odo_history
                           SET plate_number = %s,
                               odo_km = COALESCE(%s, odo_km),
                               liters_filled = %s,
                               anomaly_flag = CASE WHEN %s THEN FALSE ELSE anomaly_flag END,
                               anomaly_note = CASE WHEN %s THEN NULL ELSE anomaly_note END
                           WHERE source_type = 'fuel_after' AND source_id = %s""",
                        (
                            new_plate,
                            float(new_after_odo) if new_after_odo is not None and float(new_after_odo) > 0 else None,
                            new_liters,
                            cleared_anomaly,
                            cleared_anomaly,
                            request_id,
                        ),
                    )
            except Exception as sync_err:
                print(f"[fuel_admin_edit] Không đồng bộ được vehicle_odo_history cho #{request_id}: {sync_err}")

            reason_txt = _clean(body.edit_reason)
            detail_parts = [f"Admin {actor_name} chỉnh sửa đề xuất đổ dầu #{request_id} (xe {new_plate})"]
            if changes_desc:
                detail_parts.append("; ".join(changes_desc))
            if reason_txt:
                detail_parts.append(f"Lý do: {reason_txt}")
            try:
                log_driver_activity(
                    cur,
                    user_id=current_user.get("id"),
                    username=current_user.get("username"),
                    full_name=actor_name,
                    role_code="admin",
                    action="ADMIN_SUA_DO_DAU",
                    action_detail=" | ".join(detail_parts),
                    plate=new_plate,
                )
            except Exception:
                pass

            conn.commit()

        rows = _fetch_fuel_requests(cur, request_id=request_id, include_qr_for_manager=True)
        result = rows[0] if rows else {"id": request_id, "plate_number": new_plate, "status": new_status}
        _emit_event("fuel_request_updated", result)
        return result
    except HTTPException:
        conn.rollback()
        raise
    except Exception as e:
        conn.rollback()
        raise HTTPException(status_code=400, detail=str(e))
    finally:
        cur.close()
        conn.close()


register_vehicle_ai_routes(
    app,
    get_db=get_db,
    get_current_user=get_current_user,
    upload_dir=UPLOAD_DIR,
    fetch_fuel_requests_fn=_fetch_fuel_requests,
    emit_event_fn=_emit_event,
)

register_odo_history_routes(
    app,
    get_db=get_db,
    require_dispatch_staff=require_dispatch_staff,
    public_host_getter=lambda: os.getenv("PUBLIC_API_BASE_URL", "https://saomai-api.type.vn"),
    run_taplo_ocr_fn=lambda **kw: run_taplo_photo_ocr(
        get_db=get_db,
        upload_dir=UPLOAD_DIR,
        **kw,
    ),
)

register_gas_station_qr_import_routes(
    app,
    get_db=get_db,
    get_current_user=get_current_user,
    require_qr_manager=_require_qr_manager,
    find_vehicle_fn=lambda cur, plate: _find_vehicle(cur, plate),
    upload_dir=UPLOAD_DIR,
)

register_data_export_routes(
    app,
    get_db=get_db,
    get_current_user=get_current_user,
    require_admin_or_manager=require_admin_or_manager,
    public_host_getter=lambda: os.getenv("PUBLIC_API_BASE_URL", "https://saomai-api.type.vn"),
)

register_zalo_order_requests_routes(
    app,
    get_db=get_db,
    require_dispatch_staff=require_dispatch_staff,
)

register_driver_photos_export_routes(
    app,
    get_db=get_db,
    get_current_user=get_current_user,
    upload_dir=UPLOAD_DIR,
)

register_carriers_routes(
    app,
    get_db=get_db,
    require_dispatch_staff=require_dispatch_staff,
    require_admin_or_manager=require_admin_or_manager,
)

@app.get("/api/v1/reports/summary")
def get_reports_summary(
    current_user: dict = Depends(get_current_user),
    request: Request = None,
):
    def _build():
        sync_fleet_vehicles()
        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute("SELECT COUNT(*) as total_vehicles FROM vehicles WHERE COALESCE(in_fleet, TRUE) = TRUE")
            total_vehicles = cur.fetchone()["total_vehicles"]
            cur.execute("SELECT COUNT(*) as total_orders FROM orders")
            total_orders = cur.fetchone()["total_orders"]
            cur.execute("SELECT COUNT(*) as total_inspections FROM kiem_tra_dau_ngay WHERE check_date = CURRENT_DATE")
            today_inspections = cur.fetchone()["total_inspections"]
            cur.execute("SELECT COUNT(*) as flagged_anomalies FROM kiem_tra_dau_ngay WHERE check_date = CURRENT_DATE AND (flag_deviation_km = TRUE OR flag_status = 'rejected')")
            flagged_anomalies = cur.fetchone()["flagged_anomalies"]
            cur.execute("SELECT COUNT(*) as active_breakdowns FROM bao_hong WHERE decision = 'pending'")
            active_breakdowns = cur.fetchone()["active_breakdowns"]
            cur.execute("SELECT COUNT(*) as fuel_mismatches FROM cap_dau WHERE flag_location_mismatch = TRUE")
            fuel_mismatches = cur.fetchone()["fuel_mismatches"]
        finally:
            cur.close()
            conn.close()
        return {
            "total_vehicles": total_vehicles,
            "total_orders": total_orders,
            "today_inspections": today_inspections,
            "flagged_anomalies": flagged_anomalies,
            "active_breakdowns": active_breakdowns,
            "fuel_mismatches": fuel_mismatches,
            "compliance_rate": "96.4%",
            "avg_pump_time_minutes": 78
        }

    return cached_json_response(request, "reports_summary", ("all",), _build)

def _inspection_week_cycle(today: Optional[date] = None):
    """Chu kỳ kiểm tra 5 ảnh theo tuần: chụp đủ 5 ảnh trong ngày Thứ Bảy
    có hiệu lực từ Thứ Bảy đến hết Thứ Sáu tuần kế tiếp. Qua hết 23:59 Thứ Bảy
    chưa chụp đủ 5 ảnh thì tự động khóa đổ dầu cho đến khi hoàn tất đủ 5 ảnh.

    Trả về (ngày bắt đầu chu kỳ - Thứ Bảy, ngày kết thúc chu kỳ - Thứ Sáu kế tiếp).
    """
    d = today or datetime.now(_get_local_timezone()).date()
    days_since_saturday = (d.weekday() - 5) % 7  # Thứ 7 = weekday 5
    cycle_start = date.fromordinal(d.toordinal() - days_since_saturday)
    cycle_end = date.fromordinal(cycle_start.toordinal() + 6)
    return cycle_start, cycle_end


def _inspection_record_has_5_photos(record: Optional[dict]) -> bool:
    if not record:
        return False
    status_val = (record.get("flag_status") or "").strip().lower()
    if status_val == "rejected":
        return False
    img_keys = (
        "img_front_underbody",
        "img_right_side",
        "img_rear_underbody",
        "img_left_side",
        "img_dashboard",
    )
    if all(str(record.get(k) or "").strip() for k in img_keys):
        return True
    raw_gps = record.get("photo_gps")
    if isinstance(raw_gps, str):
        try:
            raw_gps = json.loads(raw_gps)
        except Exception:
            raw_gps = None
    if isinstance(raw_gps, list) and len(raw_gps) >= 5:
        return True
    return status_val == "approved"


def _evaluate_weekly_fuel_lock(
    cur,
    plate_number: str,
    *,
    driver_type: Optional[str] = None,
    now_dt: Optional[datetime] = None,
) -> dict:
    """Đánh giá trạng thái chụp đủ 5 ảnh tuần & khóa dầu tự động sau 23:59 Thứ Bảy."""
    tz = _get_local_timezone()
    now_vn = now_dt.astimezone(tz) if (now_dt and now_dt.tzinfo) else (
        now_dt.replace(tzinfo=tz) if now_dt else datetime.now(tz)
    )
    cycle_start, cycle_end = _inspection_week_cycle(now_vn.date())
    deadline_dt = datetime(
        cycle_start.year, cycle_start.month, cycle_start.day, 23, 59, 59, tzinfo=tz
    )
    deadline_str = deadline_dt.strftime("%d/%m/%Y")

    if (driver_type or "").strip().upper() == "CUSTOMER_SELF":
        return {
            "is_inspected": True,
            "can_take_trip": True,
            "fuel_locked": False,
            "fuel_lock_reason": "",
            "inspection_deadline": deadline_dt.isoformat(),
            "inspection_cycle": {"start": cycle_start.isoformat(), "end": cycle_end.isoformat()},
            "inspection_date": None,
            "flag_status": "approved",
            "inspection": None,
            "bypass_inspection": True,
        }

    norm = _normalize_plate(plate_number)
    cur.execute(
        """SELECT * FROM kiem_tra_dau_ngay
           WHERE REPLACE(REPLACE(REPLACE(UPPER(COALESCE(plate_number, '')), '-', ''), '.', ''), ' ', '') = %s
             AND check_date BETWEEN %s AND %s
           ORDER BY check_date DESC, id DESC LIMIT 1""",
        (norm, cycle_start, cycle_end),
    )
    inspection = cur.fetchone()
    completed = _inspection_record_has_5_photos(inspection)
    past_deadline = now_vn > deadline_dt

    if completed:
        return {
            "is_inspected": True,
            "can_take_trip": True,
            "fuel_locked": False,
            "fuel_lock_reason": "",
            "inspection_deadline": deadline_dt.isoformat(),
            "inspection_cycle": {"start": cycle_start.isoformat(), "end": cycle_end.isoformat()},
            "inspection_date": inspection["check_date"].isoformat() if inspection.get("check_date") else None,
            "flag_status": "approved",
            "inspection": inspection,
            "bypass_inspection": False,
        }

    if past_deadline:
        raw_st = (inspection.get("flag_status") or "").strip().lower() if inspection else ""
        if raw_st == "rejected":
            reason = (
                f"Xe {plate_number} bị yêu cầu chụp lại 5 ảnh và đã quá hạn 23:59 Thứ Bảy ({deadline_str}). "
                "Hệ thống tự động khóa đổ dầu cho đến khi chụp đủ 5 ảnh."
            )
        else:
            reason = (
                f"Xe {plate_number} chưa chụp đủ 5 ảnh kiểm tra xe trong ngày Thứ Bảy (hết hạn 23:59 {deadline_str}). "
                "Hệ thống tự động khóa đổ dầu cho đến khi hoàn tất đủ 5 ảnh."
            )
        return {
            "is_inspected": False,
            "can_take_trip": False,
            "fuel_locked": True,
            "fuel_lock_reason": reason,
            "inspection_deadline": deadline_dt.isoformat(),
            "inspection_cycle": {"start": cycle_start.isoformat(), "end": cycle_end.isoformat()},
            "inspection_date": inspection["check_date"].isoformat() if inspection and inspection.get("check_date") else None,
            "flag_status": raw_st or "missing",
            "inspection": inspection,
            "bypass_inspection": False,
        }

    return {
        "is_inspected": False,
        "can_take_trip": True,
        "fuel_locked": False,
        "fuel_lock_reason": "",
        "inspection_deadline": deadline_dt.isoformat(),
        "inspection_cycle": {"start": cycle_start.isoformat(), "end": cycle_end.isoformat()},
        "inspection_date": None,
        "flag_status": (inspection.get("flag_status") or "missing") if inspection else "missing",
        "inspection": inspection,
        "bypass_inspection": False,
    }


def _normalize_plate_str(plate: Optional[str]) -> str:
    if not plate:
        return ""
    return re.sub(r'[^A-Za-z0-9]', '', str(plate)).upper()

def _find_vehicle(cur, plate: Optional[str]) -> Optional[dict]:
    plate_clean = (plate or "").strip()
    if not plate_clean:
        return None
    # 1. Khớp chính xác
    cur.execute("SELECT plate_number, default_driver_id, status FROM vehicles WHERE plate_number = %s", (plate_clean,))
    row = cur.fetchone()
    if row:
        return row
    # 2. Khớp sau khi chuẩn hóa (loại bỏ gạch ngang, chấm, khoảng trắng)
    norm = _normalize_plate_str(plate_clean)
    if norm:
        cur.execute(
            """
            SELECT plate_number, default_driver_id, status 
            FROM vehicles 
            WHERE REPLACE(REPLACE(REPLACE(UPPER(plate_number), '-', ''), '.', ''), ' ', '') = %s
            LIMIT 1
            """,
            (norm,)
        )
        row = cur.fetchone()
        if row:
            return row
    return None

def _vehicle_is_resting(cur, plate: Optional[str]) -> bool:
    """Xe đang 'Báo nghỉ' (inactive), 'Ngừng hoạt động' (stopped) hoặc 'Báo hỏng' (maintenance): không được nhận chuyến/đơn hàng."""
    if not plate or not str(plate).strip():
        return False
    try:
        v = _find_vehicle(cur, plate)
        if not v or v.get("status") not in (
            VEHICLE_STATUS_INACTIVE,
            VEHICLE_STATUS_STOPPED,
            VEHICLE_STATUS_MAINTENANCE,
        ):
            return False
        return True
    except Exception:
        return False


def _vehicle_resting_reason(plate: str, cur=None) -> str:
    st = VEHICLE_STATUS_INACTIVE
    if cur is not None:
        try:
            v = _find_vehicle(cur, plate)
            if v and v.get("status"):
                st = v.get("status")
        except Exception:
            pass
    if st == VEHICLE_STATUS_STOPPED:
        return (
            f"Xe {plate} đang ở trạng thái Ngừng hoạt động. "
            f"Không thể nhận chuyến/đơn hàng cho đến khi Quản lý hoặc Điều phối kích hoạt lại xe."
        )
    if st == VEHICLE_STATUS_MAINTENANCE:
        return (
            f"Xe {plate} đang ở trạng thái Báo hỏng / Sửa chữa. "
            f"Không thể nhận chuyến/đơn hàng cho đến khi Tài xế bấm 'Chạy lại' hoặc Điều phối kích hoạt lại xe."
        )
    return (
        f"Xe {plate} đang ở trạng thái Tạm ngừng hoạt động (Báo nghỉ). "
        f"Không thể nhận chuyến/đơn hàng. Chỉ khi Điều phối kích hoạt lại xe "
        f"hoặc tài xế được Duyệt Nhận Chuyến (đủ 5 ảnh trong ngày) thì xe mới nhận được chuyến."
    )


# 6. Quản lý Đơn hàng (Orders)
def _vehicle_driver_id(cur, plate: Optional[str]) -> Optional[int]:
    """Mỗi xe có một tài khoản tài xế phụ trách: lấy tài xế của đơn theo xe.
    Xe nhập tự do (chưa có trong Đội xe) thì đơn chưa có tài xế (None)."""
    plate_clean = (plate or "").strip()
    if not plate_clean:
        raise HTTPException(status_code=400, detail="Vui lòng chọn xe vận chuyển")
    v = _find_vehicle(cur, plate_clean)
    if not v:
        return None
    return v.get("default_driver_id")

@app.post("/api/v1/orders", status_code=status.HTTP_201_CREATED)
def create_order(o: OrderCreate, current_user: dict = Depends(get_current_user)):
    roles = [str(r).strip().lower() for r in current_user.get("roles", [])]
    username = (current_user.get("username") or "").strip().lower()
    allowed = (username == "admin" or any(r in ("admin", "manager", "dispatcher") for r in roles))
    if not allowed:
        raise HTTPException(status_code=403, detail="Chỉ Quản lý và Điều phối viên mới có quyền tạo đơn hàng")
    _validate_order_point(o.pickup_lat, o.pickup_lng, "Nơi nhận hàng")
    _validate_order_point(o.delivery_lat, o.delivery_lng, "Điểm giao hàng")
    conn = get_db()
    cur = conn.cursor()
    try:
        v_info = _find_vehicle(cur, o.assigned_vehicle_plate)
        if v_info:
            o.assigned_vehicle_plate = v_info["plate_number"]
            o.assigned_driver_id = v_info.get("default_driver_id")
        else:
            o.assigned_driver_id = _vehicle_driver_id(cur, o.assigned_vehicle_plate)

        # Xe đang "Tạm ngừng hoạt động" (Báo nghỉ) thì không được nhận đơn hàng mới
        # (chỉ áp dụng với xe có trong Đội xe; xe nhập tự do sẽ không tra thấy xe)
        if _vehicle_is_resting(cur, o.assigned_vehicle_plate):
            raise HTTPException(status_code=409, detail=_vehicle_resting_reason(o.assigned_vehicle_plate, cur))
        resolved_group_id = (o.customer_group_id or "").strip() or None
        if not resolved_group_id and (o.customer_code or "").strip():
            c_zalo = _lookup_customer_zalo_info(cur, o.customer_code)
            if c_zalo.get("group_id"):
                resolved_group_id = c_zalo["group_id"]
        resolved_transport_type = (o.transport_type or "INTERNAL").strip().upper() or "INTERNAL"
        initial_status = "completed" if resolved_transport_type == "CUSTOMER_SELF" else "assigned"
        cur.execute(
            """INSERT INTO orders (order_code, customer_code, factory_code, product_id, product_detail, transport_type, carrier_name, customer_group_id,
                                  pickup_address, pickup_lat, pickup_lng, delivery_address, delivery_lat, delivery_lng,
                                  pickup_radius_m, delivery_radius_m,
                                  assigned_vehicle_plate, assigned_driver_id, cargo_weight_tons, status)
               VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s) RETURNING *""",
            (o.order_code, (o.customer_code or "").strip() or None, o.factory_code, o.product_id, (o.product_detail or "").strip() or None, resolved_transport_type, (o.carrier_name or "").strip() or None, resolved_group_id,
             o.pickup_address, o.pickup_lat, o.pickup_lng, o.delivery_address, o.delivery_lat, o.delivery_lng,
             o.pickup_radius_m, o.delivery_radius_m,
             o.assigned_vehicle_plate, o.assigned_driver_id, o.cargo_weight_tons, initial_status)
        )
        created = cur.fetchone()
        if o.zalo_order_request_id:
            try:
                record_created_order_for_zalo_request(
                    cur,
                    int(o.zalo_order_request_id),
                    dict(created),
                    current_user,
                )
            except Exception as e:
                print(f"[zalo_order_requests] Không gắn được đơn #{created.get('id')} vào yêu cầu #{o.zalo_order_request_id}: {e}")
        conn.commit()
        cur.close()
        conn.close()
        return _attach_photo_geo_check(created)
    except HTTPException:
        conn.rollback()
        conn.close()
        raise
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))

_ORDER_COMPACT_DROP_FIELDS = (
    "weigh_slip_ocr_json",
    "delivery_slip_ocr_json",
    "weigh_slip_ocr_summary",
    "delivery_slip_ocr_summary",
)

_NON_RESTRICTED_ORDER_ROLES = {"admin", "manager", "dispatcher", "mechanic", "gas_station"}


def _is_driver_only_user(current_user: Optional[dict]) -> bool:
    """True nếu user chỉ có quyền driver (không phải admin/quản lý/điều phối/kỹ thuật/cây dầu)."""
    if not isinstance(current_user, dict):
        return False
    username = (current_user.get("username") or "").strip().lower()
    if username == "admin":
        return False
    roles = {str(r).strip().lower() for r in (current_user.get("roles") or []) if r is not None}
    if roles & _NON_RESTRICTED_ORDER_ROLES:
        return False
    return "driver" in roles


def _fetch_driver_assigned_norm_plates(cur, user_id: Optional[int]) -> List[str]:
    if user_id is None:
        return []
    cur.execute("SELECT plate_number FROM vehicles WHERE default_driver_id = %s", (user_id,))
    rows = cur.fetchall() or []
    plates = []
    seen = set()
    for r in rows:
        raw_plate = r.get("plate_number") if isinstance(r, dict) else r[0]
        norm = _normalize_plate(raw_plate)
        if norm and norm not in seen:
            seen.add(norm)
            plates.append(norm)
    return plates


@app.get("/api/v1/orders")
def get_orders(
    plate_number: Optional[str] = None,
    driver_id: Optional[int] = None,
    match_plate_or_driver: bool = False,
    compact: bool = False,
    limit: Optional[int] = None,
    current_user: dict = Depends(get_current_user),
    request: Request = None,
):
    driver_only = _is_driver_only_user(current_user)
    effective_compact = compact or driver_only
    safe_limit = max(1, min(int(limit), 1000)) if limit is not None else None
    norm_plate = _normalize_plate(plate_number) if plate_number and plate_number.strip() else ""
    if driver_only:
        cache_key = ("driver", current_user.get("id"), safe_limit)
    else:
        cache_key = (
            "all",
            norm_plate,
            driver_id,
            bool(match_plate_or_driver),
            bool(effective_compact),
            safe_limit,
        )

    def _build():
        conn = get_db()
        cur = conn.cursor()
        try:
            conditions = []
            params = []
            if driver_only:
                uid = current_user.get("id")
                my_norm_plates = _fetch_driver_assigned_norm_plates(cur, uid)
                if my_norm_plates and uid is not None:
                    conditions.append(
                        "(o.assigned_driver_id = %s OR REPLACE(REPLACE(REPLACE(UPPER(COALESCE(o.assigned_vehicle_plate, '')), '-', ''), '.', ''), ' ', '') = ANY(%s))"
                    )
                    params.extend([uid, my_norm_plates])
                elif uid is not None:
                    conditions.append("o.assigned_driver_id = %s")
                    params.append(uid)
                else:
                    conditions.append("FALSE")
            else:
                if match_plate_or_driver and norm_plate and driver_id is not None:
                    conditions.append(
                        "(REPLACE(REPLACE(REPLACE(UPPER(COALESCE(o.assigned_vehicle_plate, '')), '-', ''), '.', ''), ' ', '') = %s OR o.assigned_driver_id = %s)"
                    )
                    params.extend([norm_plate, driver_id])
                else:
                    if norm_plate:
                        conditions.append(
                            "REPLACE(REPLACE(REPLACE(UPPER(COALESCE(o.assigned_vehicle_plate, '')), '-', ''), '.', ''), ' ', '') = %s"
                        )
                        params.append(norm_plate)
                    if driver_id is not None:
                        conditions.append("o.assigned_driver_id = %s")
                        params.append(driver_id)

            where_sql = f"WHERE {' AND '.join(conditions)}" if conditions else ""
            order_sql = (
                "ORDER BY CASE "
                "WHEN LOWER(COALESCE(o.status, '')) IN ('in_progress', 'in_transit', 'arrived', 'pumping', 'pumped') THEN 0 "
                "WHEN LOWER(COALESCE(o.status, '')) = 'assigned' THEN 1 "
                "WHEN LOWER(COALESCE(o.status, '')) IN ('waiting', 'pending') THEN 2 "
                "ELSE 3 END, o.id DESC"
            )
            limit_sql = ""
            if safe_limit is not None:
                limit_sql = "LIMIT %s"
                params.append(safe_limit)

            cur.execute(f"""
                SELECT o.*, p.name as product_name, u.full_name as driver_name,
                       COALESCE(NULLIF(o.receiver_name, ''), NULLIF(l.contact_person, ''), NULLIF(c.contact_person, '')) as resolved_receiver_name,
                       COALESCE(NULLIF(o.receiver_phone, ''), NULLIF(l.phone, ''), NULLIF(l.mobile, ''), NULLIF(c.phone, '')) as resolved_receiver_phone,
                       COALESCE(NULLIF(o.delivery_hours, ''), NULLIF(l.delivery_hours, ''), '06:00 – 22:00') as resolved_delivery_hours,
                       u.phone as driver_phone,
                       CASE 
                         WHEN o.arrival_photo_time IS NOT NULL AND o.delivery_slip_time IS NULL AND o.status NOT IN ('completed', 'delivered', 'cancelled')
                         THEN ROUND(EXTRACT(EPOCH FROM (CURRENT_TIMESTAMP - o.arrival_photo_time)) / 60)
                         ELSE NULL
                       END as waiting_minutes
                FROM orders o
                LEFT JOIN products p ON o.product_id = p.id
                LEFT JOIN users u ON o.assigned_driver_id = u.id
                LEFT JOIN customers c ON o.customer_code = c.code
                LEFT JOIN locations l ON (o.delivery_address = l.name OR o.delivery_address = l.address)
                {where_sql}
                {order_sql}
                {limit_sql}
            """, tuple(params))
            orders = cur.fetchall()
        finally:
            cur.close()
            conn.close()
        result = []
        for r in orders:
            item = _attach_photo_geo_check(r)
            if effective_compact and isinstance(item, dict):
                for field in _ORDER_COMPACT_DROP_FIELDS:
                    item.pop(field, None)
            result.append(item)
        return result

    return cached_json_response(request, "orders", cache_key, _build)


class OrderExportExcelRequest(BaseModel):
    order_ids: Optional[List[int]] = None
    start_date: Optional[str] = None
    end_date: Optional[str] = None
    template: Optional[str] = None


_ORDER_STATUS_VI_MAP = {
    "waiting": "Chờ điều phối",
    "assigned": "Đã điều phối",
    "in_progress": "Đang vận chuyển",
    "delivered": "Hoàn thành",
    "completed": "Hoàn thành",
    "cancelled": "Đã hủy",
}

_TRANSPORT_TYPE_VI_MAP = {
    "INTERNAL": "Xe công ty",
    "RENTAL": "Xe thuê ngoài",
    "CUSTOMER_SELF": "Khách tự lấy",
}


def _fmt_excel_dt_vn(value) -> str:
    if value is None:
        return ""
    if isinstance(value, str) and not value.strip():
        return ""
    dt_vn = _coerce_datetime_to_vn(value)
    if dt_vn is not None:
        return dt_vn.strftime("%d/%m/%Y %H:%M")
    return value.strip() if isinstance(value, str) else str(value)


def _match_customer_for_order(
    order: dict,
    by_code: dict,
    by_name: dict,
    by_group_id: dict,
    by_delivery: dict,
) -> dict:
    cust_code = (order.get("customer_code") or "").strip().lower()
    if cust_code:
        if cust_code in by_code:
            return by_code[cust_code]
        if cust_code in by_name:
            return by_name[cust_code]
    group_id = (order.get("customer_group_id") or "").strip().lower()
    if group_id and group_id in by_group_id:
        return by_group_id[group_id]
    delivery = (order.get("delivery_address") or "").strip().lower()
    if delivery and delivery in by_delivery:
        return by_delivery[delivery]
    return {}


def _build_orders_excel_workbook_bytes(
    orders: list,
    customers: list,
    chat_groups: Optional[dict] = None,
    exported_by: str = "",
) -> bytes:
    """Sinh file Excel (.xlsx) danh sách đơn hàng vận tải kèm đầy đủ thông tin khách hàng."""
    try:
        openpyxl = import_module("openpyxl")
        styles = import_module("openpyxl.styles")
        utils = import_module("openpyxl.utils")
    except Exception:
        raise HTTPException(status_code=503, detail="Máy chủ chưa cài openpyxl. Chạy: pip install openpyxl")

    Font = styles.Font
    PatternFill = styles.PatternFill
    Alignment = styles.Alignment
    Border = styles.Border
    Side = styles.Side
    get_column_letter = utils.get_column_letter

    chat_groups = chat_groups or {}

    # Lập chỉ mục khách hàng (ưu tiên khách hàng đang hoạt động)
    by_code: dict = {}
    by_name: dict = {}
    by_group_id: dict = {}
    by_delivery: dict = {}
    sorted_customers = sorted(
        customers or [],
        key=lambda c: (0 if c.get("is_active", True) else 1, int(c.get("id") or 0)),
    )
    for c in sorted_customers:
        code_k = (c.get("code") or "").strip().lower()
        name_k = (c.get("name") or "").strip().lower()
        gid_k = (c.get("zalo_group_id") or "").strip().lower()
        deliv_k = (c.get("delivery_location_name") or "").strip().lower()
        if code_k and code_k not in by_code:
            by_code[code_k] = c
        if name_k and name_k not in by_name:
            by_name[name_k] = c
        if gid_k and gid_k not in by_group_id:
            by_group_id[gid_k] = c
        if deliv_k and deliv_k not in by_delivery:
            by_delivery[deliv_k] = c

    wb = openpyxl.Workbook()
    ws = wb.active
    ws.title = "Đơn hàng vận tải"

    thin_side = Side(style="thin", color="CBD5E1")
    border_cell = Border(left=thin_side, right=thin_side, top=thin_side, bottom=thin_side)

    fill_title = PatternFill(start_color="0F172A", end_color="0F172A", fill_type="solid")
    fill_subtitle = PatternFill(start_color="EFF6FF", end_color="EFF6FF", fill_type="solid")
    fill_header_order = PatternFill(start_color="1E3A5F", end_color="1E3A5F", fill_type="solid")
    fill_header_customer = PatternFill(start_color="14532D", end_color="14532D", fill_type="solid")
    fill_header_vehicle = PatternFill(start_color="334155", end_color="334155", fill_type="solid")
    fill_header_steps = PatternFill(start_color="312E81", end_color="312E81", fill_type="solid")
    fill_zebra = PatternFill(start_color="F8FAFC", end_color="F8FAFC", fill_type="solid")
    fill_total = PatternFill(start_color="DBEAFE", end_color="DBEAFE", fill_type="solid")

    font_title = Font(name="Calibri", size=13, bold=True, color="FFFFFF")
    font_subtitle = Font(name="Calibri", size=10, italic=True, color="1E3A5F")
    font_header = Font(name="Calibri", size=10.5, bold=True, color="FFFFFF")
    font_data = Font(name="Calibri", size=10, color="0F172A")
    font_bold = Font(name="Calibri", size=10, bold=True, color="0F172A")

    headers = [
        ("STT", fill_header_order),
        ("Mã đơn hàng", fill_header_order),
        ("Ngày tạo", fill_header_order),
        ("Trạng thái", fill_header_order),
        # Khối Thông tin Khách hàng đầy đủ
        ("Mã khách hàng", fill_header_customer),
        ("Tên khách hàng", fill_header_customer),
        ("Mã số thuế", fill_header_customer),
        ("Người liên hệ", fill_header_customer),
        ("SĐT khách hàng", fill_header_customer),
        ("Email khách hàng", fill_header_customer),
        ("Địa chỉ khách hàng", fill_header_customer),
        ("Nhóm Zalo OA", fill_header_customer),
        ("Group ID Zalo OA", fill_header_customer),
        ("Mảng / Ghi chú KH", fill_header_customer),
        ("Điểm nhận mặc định (KH)", fill_header_customer),
        ("Điểm giao mặc định (KH)", fill_header_customer),
        # Khối Hàng hóa & Tuyến đường
        ("Hàng hóa", fill_header_order),
        ("Sản phẩm chi tiết", fill_header_order),
        ("Khối lượng đơn (tấn)", fill_header_order),
        ("Nơi nhận hàng", fill_header_order),
        ("Điểm giao hàng", fill_header_order),
        # Khối Phương tiện & Tài xế
        ("Hình thức vận chuyển", fill_header_vehicle),
        ("Đơn vị vận chuyển", fill_header_vehicle),
        ("Biển số xe", fill_header_vehicle),
        ("Tài xế", fill_header_vehicle),
        ("SĐT tài xế", fill_header_vehicle),
        # Khối Quy trình 4 bước & Chứng từ
        ("Mã phiếu nhà máy", fill_header_steps),
        ("B1. Vào nhà máy (Giờ)", fill_header_steps),
        ("B1. Số Km Taplo", fill_header_steps),
        ("B2. Ra nhà máy (Giờ)", fill_header_steps),
        ("B2. Số phiếu cân", fill_header_steps),
        ("B2. KL thực cân (tấn)", fill_header_steps),
        ("B3. Đến công trình (Giờ)", fill_header_steps),
        ("B3. Số Km Taplo", fill_header_steps),
        ("B4. Giao hàng xong (Giờ)", fill_header_steps),
        ("Ghi chú giao hàng", fill_header_steps),
        ("Báo hỏng / Sự cố", fill_header_steps),
    ]

    total_cols = len(headers)
    last_col_letter = get_column_letter(total_cols)

    now_vn = datetime.now(timezone(timedelta(hours=7))).strftime("%d/%m/%Y %H:%M")
    total_order_weight = 0.0
    total_weigh_tonnage = 0.0
    customer_summary: dict = {}

    ws.merge_cells(f"A1:{last_col_letter}1")
    c_title = ws["A1"]
    c_title.value = "DANH SÁCH ĐƠN HÀNG VẬN TẢI & THÔNG TIN KHÁCH HÀNG - CÔNG TY CP TM XI MĂNG SAO MAI"
    c_title.font = font_title
    c_title.fill = fill_title
    c_title.alignment = Alignment(horizontal="left", vertical="center", indent=1)
    ws.row_dimensions[1].height = 28

    ws.merge_cells(f"A2:{last_col_letter}2")
    ws.row_dimensions[2].height = 20

    # Dòng tiêu đề cột (Row 3)
    ws.row_dimensions[3].height = 28
    col_widths = [len(h[0]) + 4 for h in headers]
    for col_idx, (label, h_fill) in enumerate(headers, start=1):
        cell = ws.cell(row=3, column=col_idx, value=label)
        cell.font = font_header
        cell.fill = h_fill
        cell.alignment = Alignment(horizontal="center", vertical="center", wrap_text=True)
        cell.border = border_cell

    for idx, o in enumerate(orders or [], start=1):
        row_num = 3 + idx
        cust = _match_customer_for_order(o, by_code, by_name, by_group_id, by_delivery)

        raw_status = (o.get("status") or "").strip().lower()
        status_vi = _ORDER_STATUS_VI_MAP.get(raw_status, raw_status or "Đã điều phối")
        raw_transport = (o.get("transport_type") or "").strip().upper()
        transport_vi = _TRANSPORT_TYPE_VI_MAP.get(raw_transport, raw_transport or "Xe công ty")

        cust_code_val = (cust.get("code") or o.get("customer_code") or "").strip()
        cust_name_val = (cust.get("name") or "").strip()
        cust_tax_val = (cust.get("tax_code") or "").strip()
        cust_contact_val = (cust.get("contact_person") or "").strip()
        cust_phone_val = (cust.get("phone") or "").strip()
        cust_email_val = (cust.get("email") or "").strip()
        cust_addr_val = (cust.get("address") or "").strip()
        group_id_val = (cust.get("zalo_group_id") or o.get("customer_group_id") or "").strip()
        group_name_val = (
            (cust.get("zalo_group_name") or "").strip()
            or (chat_groups.get(group_id_val) or "").strip()
        )
        cust_note_val = (cust.get("note") or "").strip()
        cust_pickup_def = (cust.get("pickup_location_name") or "").strip()
        cust_delivery_def = (cust.get("delivery_location_name") or "").strip()
        cust_product_code = (cust.get("product_code") or "").strip()

        cargo_weight = _as_float(o.get("cargo_weight_tons"))
        weigh_tonnage = _as_float(o.get("weigh_slip_tonnage"))
        b1_odo = _as_float(o.get("pump_slip_before_odo_km"))
        b3_odo = _as_float(o.get("arrival_photo_odo_km"))

        if cargo_weight is not None:
            total_order_weight += cargo_weight
        if weigh_tonnage is not None:
            total_weigh_tonnage += weigh_tonnage

        if o.get("has_breakdown"):
            b_reason = (o.get("breakdown_reason") or "").strip()
            b_status = (o.get("breakdown_status") or "").strip()
            breakdown_val = f"Có ({b_status}): {b_reason}".strip(": ") if b_reason else f"Có ({b_status or 'Đã báo'})"
        else:
            breakdown_val = "Không"

        row_values = [
            idx,
            (o.get("order_code") or "").strip(),
            _fmt_excel_dt_vn(o.get("created_at")),
            status_vi,
            cust_code_val,
            cust_name_val,
            cust_tax_val,
            cust_contact_val,
            cust_phone_val,
            cust_email_val,
            cust_addr_val,
            group_name_val,
            group_id_val,
            cust_note_val,
            cust_pickup_def,
            cust_delivery_def,
            (o.get("product_name") or "").strip(),
            (o.get("product_detail") or cust_product_code or "").strip(),
            cargo_weight,
            (o.get("pickup_address") or "").strip(),
            (o.get("delivery_address") or "").strip(),
            transport_vi,
            (o.get("carrier_name") or "").strip(),
            (o.get("assigned_vehicle_plate") or "").strip(),
            (o.get("driver_name") or "").strip(),
            (o.get("driver_phone") or "").strip(),
            (o.get("factory_code") or "").strip(),
            _fmt_excel_dt_vn(o.get("pump_slip_before_time")),
            b1_odo,
            _fmt_excel_dt_vn(o.get("weigh_slip_time")),
            (o.get("weigh_slip_code") or "").strip(),
            weigh_tonnage,
            _fmt_excel_dt_vn(o.get("arrival_photo_time")),
            b3_odo,
            _fmt_excel_dt_vn(o.get("delivery_slip_time")),
            (o.get("delivery_slip_note") or "").strip(),
            breakdown_val,
        ]

        is_zebra = idx % 2 == 0
        ws.row_dimensions[row_num].height = 20
        for col_idx, val in enumerate(row_values, start=1):
            cell = ws.cell(row=row_num, column=col_idx, value=val)
            cell.font = font_data
            cell.border = border_cell
            if is_zebra:
                cell.fill = fill_zebra
            if col_idx in (1, 3, 4, 22, 24, 28, 30, 33, 35):
                cell.alignment = Alignment(horizontal="center", vertical="center")
            elif col_idx in (19, 32):
                cell.alignment = Alignment(horizontal="right", vertical="center")
                cell.number_format = "#,##0.##"
            elif col_idx in (29, 34):
                cell.alignment = Alignment(horizontal="right", vertical="center")
                cell.number_format = "#,##0"
            else:
                cell.alignment = Alignment(horizontal="left", vertical="center")
            txt_len = len(str(val)) if val is not None else 0
            if txt_len + 3 > col_widths[col_idx - 1]:
                col_widths[col_idx - 1] = min(txt_len + 3, 42)

        # Tổng hợp cho Sheet 2: Thông tin khách hàng
        summary_key = (cust_code_val or cust_name_val or group_id_val or "CHUA_GAN_KH").lower()
        if summary_key not in customer_summary:
            customer_summary[summary_key] = {
                "code": cust_code_val,
                "name": cust_name_val or cust_code_val or "(Chưa gắn khách hàng)",
                "tax_code": cust_tax_val,
                "contact_person": cust_contact_val,
                "phone": cust_phone_val,
                "email": cust_email_val,
                "address": cust_addr_val,
                "zalo_group_name": group_name_val,
                "zalo_group_id": group_id_val,
                "pickup_location_name": cust_pickup_def,
                "delivery_location_name": cust_delivery_def,
                "product_code": cust_product_code,
                "note": cust_note_val,
                "order_count": 0,
                "total_weight": 0.0,
                "total_weighed": 0.0,
            }
        cs = customer_summary[summary_key]
        cs["order_count"] += 1
        if cargo_weight is not None:
            cs["total_weight"] += cargo_weight
        if weigh_tonnage is not None:
            cs["total_weighed"] += weigh_tonnage

    # Cập nhật dòng phụ đề thống kê (Row 2)
    c_sub = ws["A2"]
    actor_part = f" | Người xuất: {exported_by}" if exported_by else ""
    c_sub.value = (
        f"Ngày xuất: {now_vn} (GMT+7){actor_part} | "
        f"Tổng số đơn: {len(orders or [])} | "
        f"Tổng KL đơn: {total_order_weight:,.2f} tấn | "
        f"Tổng KL thực cân: {total_weigh_tonnage:,.2f} tấn"
    )
    c_sub.font = font_subtitle
    c_sub.fill = fill_subtitle
    c_sub.alignment = Alignment(horizontal="left", vertical="center", indent=1)

    # Dòng TỔNG CỘNG cuối bảng đơn hàng
    last_data_row = 3 + len(orders or [])
    total_row = last_data_row + 1
    ws.row_dimensions[total_row].height = 22
    for col_idx in range(1, total_cols + 1):
        cell = ws.cell(row=total_row, column=col_idx)
        cell.fill = fill_total
        cell.font = font_bold
        cell.border = border_cell
    ws.cell(row=total_row, column=2, value="TỔNG CỘNG").alignment = Alignment(horizontal="left", vertical="center")
    ws.cell(row=total_row, column=3, value=f"{len(orders or [])} đơn").alignment = Alignment(horizontal="center", vertical="center")
    if len(orders or []) > 0:
        c_sum_order = ws.cell(row=total_row, column=19, value=f"=SUM(S4:S{last_data_row})")
        c_sum_order.number_format = "#,##0.##"
        c_sum_order.alignment = Alignment(horizontal="right", vertical="center")
        c_sum_weigh = ws.cell(row=total_row, column=32, value=f"=SUM(AF4:AF{last_data_row})")
        c_sum_weigh.number_format = "#,##0.##"
        c_sum_weigh.alignment = Alignment(horizontal="right", vertical="center")

    ws.freeze_panes = "C4"
    ws.auto_filter.ref = f"A3:{last_col_letter}{max(last_data_row, 3)}"
    for col_idx, width in enumerate(col_widths, start=1):
        ws.column_dimensions[get_column_letter(col_idx)].width = max(8, min(width, 42))

    # ---------------- SHEET 2: THÔNG TIN KHÁCH HÀNG ----------------
    ws_cust = wb.create_sheet(title="Thông tin khách hàng")
    cust_headers = [
        "STT",
        "Mã khách hàng",
        "Tên khách hàng",
        "Mã số thuế",
        "Người liên hệ",
        "Số điện thoại",
        "Email",
        "Địa chỉ",
        "Nhóm Zalo OA",
        "Group ID Zalo OA",
        "Điểm nhận mặc định",
        "Điểm giao mặc định",
        "Sản phẩm KH",
        "Mảng / Ghi chú",
        "Số đơn hàng",
        "Tổng KL đơn (tấn)",
        "Tổng KL thực cân (tấn)",
    ]
    cust_last_col = get_column_letter(len(cust_headers))
    ws_cust.merge_cells(f"A1:{cust_last_col}1")
    ct = ws_cust["A1"]
    ct.value = "TỔNG HỢP THÔNG TIN KHÁCH HÀNG THEO DANH SÁCH ĐƠN HÀNG"
    ct.font = font_title
    ct.fill = fill_header_customer
    ct.alignment = Alignment(horizontal="left", vertical="center", indent=1)
    ws_cust.row_dimensions[1].height = 26

    ws_cust.row_dimensions[2].height = 26
    cust_widths = [len(h) + 4 for h in cust_headers]
    for col_idx, label in enumerate(cust_headers, start=1):
        cell = ws_cust.cell(row=2, column=col_idx, value=label)
        cell.font = font_header
        cell.fill = fill_header_customer
        cell.alignment = Alignment(horizontal="center", vertical="center", wrap_text=True)
        cell.border = border_cell

    summary_rows = sorted(
        customer_summary.values(),
        key=lambda x: (-x["order_count"], (x["name"] or "").lower()),
    )
    for c_idx, cs in enumerate(summary_rows, start=1):
        r_num = 2 + c_idx
        ws_cust.row_dimensions[r_num].height = 20
        vals = [
            c_idx,
            cs["code"],
            cs["name"],
            cs["tax_code"],
            cs["contact_person"],
            cs["phone"],
            cs["email"],
            cs["address"],
            cs["zalo_group_name"],
            cs["zalo_group_id"],
            cs["pickup_location_name"],
            cs["delivery_location_name"],
            cs["product_code"],
            cs["note"],
            cs["order_count"],
            round(cs["total_weight"], 3),
            round(cs["total_weighed"], 3),
        ]
        is_zebra = c_idx % 2 == 0
        for col_idx, val in enumerate(vals, start=1):
            cell = ws_cust.cell(row=r_num, column=col_idx, value=val)
            cell.font = font_data
            cell.border = border_cell
            if is_zebra:
                cell.fill = fill_zebra
            if col_idx in (1, 15):
                cell.alignment = Alignment(horizontal="center", vertical="center")
            elif col_idx in (16, 17):
                cell.alignment = Alignment(horizontal="right", vertical="center")
                cell.number_format = "#,##0.##"
            else:
                cell.alignment = Alignment(horizontal="left", vertical="center")
            tlen = len(str(val)) if val is not None else 0
            if tlen + 3 > cust_widths[col_idx - 1]:
                cust_widths[col_idx - 1] = min(tlen + 3, 42)

    ws_cust.freeze_panes = "D3"
    ws_cust.auto_filter.ref = f"A2:{cust_last_col}{max(2 + len(summary_rows), 2)}"
    for col_idx, width in enumerate(cust_widths, start=1):
        ws_cust.column_dimensions[get_column_letter(col_idx)].width = max(8, min(width, 42))

    buf = BytesIO()
    wb.save(buf)
    return buf.getvalue()


def _parse_iso_date_strict(raw: Optional[str], field_label: str) -> Optional[date]:
    txt = (raw or "").strip()
    if not txt:
        return None
    try:
        return datetime.strptime(txt[:10], "%Y-%m-%d").date()
    except Exception:
        raise HTTPException(
            status_code=400,
            detail=f"{field_label} không đúng định dạng YYYY-MM-DD: {txt}",
        )


def _resolve_excel_delivery_category(order: dict) -> str:
    raw = " ".join(
        str(order.get(k) or "").strip()
        for k in ("product_name", "product_code", "product_detail")
    )
    norm = _strip_vi_accents(raw)
    if "tro bay" in norm or "tro_bay" in norm:
        return "tro bay"
    if "xi tro" in norm or "xi_tro" in norm:
        return "xỉ tro"
    if "xi mang" in norm or "xi_mang" in norm:
        return "xi măng"
    pname = str(order.get("product_name") or "").strip().lower()
    return pname


def _resolve_excel_carrier_label(order: dict) -> str:
    ttype = str(order.get("transport_type") or "").strip().upper()
    carrier = str(order.get("carrier_name") or "").strip()
    if ttype == "INTERNAL":
        return carrier or "Vintrans"
    if ttype == "CUSTOMER_SELF":
        return "Khách tự lấy"
    if ttype == "RENTAL":
        return carrier or "Thuê — ghi tên nhà xe"
    return carrier or "Vintrans"


def _resolve_excel_delivery_tonnage(order: dict) -> tuple[Optional[float], str]:
    b4_ocr = order.get("delivery_slip_ocr_json")
    if isinstance(b4_ocr, dict) and b4_ocr.get("readable") is True:
        val = extract_ocr_net_tons(b4_ocr)
        if val is not None:
            return val, "OCR phiếu giao (B4)"
    b2_ocr = order.get("weigh_slip_ocr_json")
    if isinstance(b2_ocr, dict) and b2_ocr.get("readable") is True:
        val = extract_ocr_net_tons(b2_ocr)
        if val is not None:
            return val, "OCR phiếu cân (B2)"
    weigh_val = normalize_tonnage_to_tons(order.get("weigh_slip_tonnage"))
    if weigh_val is not None:
        return weigh_val, "Phiếu cân (B2)"
    cargo_val = normalize_tonnage_to_tons(order.get("cargo_weight_tons"))
    if cargo_val is not None:
        return cargo_val, "Số tấn đặt đơn"
    return None, ""


def _build_delivery_report_excel_bytes(
    *,
    orders: List[dict],
    customers: List[dict],
    start_date: date,
    end_date: date,
    chat_groups: Optional[dict] = None,
) -> bytes:
    """Xuất báo cáo giao hàng 2 sheet (Sheet1 & Tổng hợp ngày) đúng mẫu 16.12.2026.xlsx."""
    import openpyxl
    from openpyxl.styles import Alignment, Border, Font, PatternFill, Side
    from openpyxl.utils import get_column_letter
    from openpyxl.worksheet.table import Table, TableStyleInfo

    chat_groups = chat_groups or {}
    by_code: dict = {}
    by_name: dict = {}
    by_group_id: dict = {}
    by_delivery: dict = {}
    sorted_customers = sorted(
        customers or [],
        key=lambda c: (0 if c.get("is_active", True) else 1, int(c.get("id") or 0)),
    )
    for c in sorted_customers:
        code_k = (c.get("code") or "").strip().lower()
        name_k = (c.get("name") or "").strip().lower()
        gid_k = (c.get("zalo_group_id") or "").strip().lower()
        deliv_k = (c.get("delivery_location_name") or "").strip().lower()
        if code_k and code_k not in by_code:
            by_code[code_k] = c
        if name_k and name_k not in by_name:
            by_name[name_k] = c
        if gid_k and gid_k not in by_group_id:
            by_group_id[gid_k] = c
        if deliv_k and deliv_k not in by_delivery:
            by_delivery[deliv_k] = c

    # Sắp xếp tăng dần theo ngày giao (UTC+7), mảng, id
    prepared_rows = []
    for o in orders or []:
        dt_vn = _coerce_datetime_to_vn(o.get("created_at"))
        order_date = dt_vn.date() if dt_vn is not None else start_date
        mang = _resolve_excel_delivery_category(o)
        cust = _match_customer_for_order(o, by_code, by_name, by_group_id, by_delivery)
        cust_detail = (
            (o.get("customer_code") or "").strip()
            or (cust.get("code") or "").strip()
            or (cust.get("name") or "").strip()
        )
        factory_name = (o.get("pickup_address") or "").strip()
        delivery_point = (o.get("delivery_address") or "").strip()
        raw_plate = (o.get("assigned_vehicle_plate") or "").strip()
        clean_plate = re.sub(r"[^A-Za-z0-9]", "", raw_plate).upper()
        carrier_label = _resolve_excel_carrier_label(o)
        pickup_code = (
            (o.get("order_code") or "").strip()
            or (o.get("weigh_slip_code") or "").strip()
            or (o.get("factory_code") or "").strip()
        )
        tonnage, tonnage_source = _resolve_excel_delivery_tonnage(o)
        note_parts = []
        for raw_n in (o.get("note"), o.get("delivery_slip_note")):
            txt_n = str(raw_n or "").strip()
            if txt_n and txt_n not in note_parts:
                note_parts.append(txt_n)
        note_val = " | ".join(note_parts)
        prepared_rows.append(
            {
                "sort_key": (order_date, mang, int(o.get("id") or 0)),
                "values": [
                    order_date,
                    mang,
                    cust_detail,
                    factory_name,
                    delivery_point,
                    clean_plate,
                    carrier_label,
                    pickup_code,
                    tonnage,
                    tonnage_source,
                    note_val,
                ],
            }
        )
    prepared_rows.sort(key=lambda x: x["sort_key"])

    num_orders = len(prepared_rows)
    last_data_row = max(10, 9 + num_orders)
    num_days = (end_date - start_date).days + 1
    last_day_row = 3 + num_days
    total_day_row = last_day_row + 1

    wb = openpyxl.Workbook()
    ws = wb.active
    ws.title = "Sheet1"

    fill_navy = PatternFill(start_color="1F4E78", end_color="1F4E78", fill_type="solid")
    fill_blue = PatternFill(start_color="2F75B5", end_color="2F75B5", fill_type="solid")
    fill_light_blue = PatternFill(start_color="DDEBF7", end_color="DDEBF7", fill_type="solid")
    fill_input = PatternFill(start_color="FFF2CC", end_color="FFF2CC", fill_type="solid")

    thin_side = Side(style="thin", color="BFBFBF")
    border_box = Border(left=thin_side, right=thin_side, top=thin_side, bottom=thin_side)

    font_title = Font(name="Calibri", size=16, bold=True, color="1F4E78")
    font_sec_header = Font(name="Calibri", size=11, bold=True, color="FFFFFF")
    font_sub_header = Font(name="Calibri", size=11, bold=True, color="FFFFFF")
    font_label = Font(name="Calibri", size=11, bold=True, color="000000")
    font_input = Font(name="Calibri", size=11, bold=True, color="0000FF")
    font_data = Font(name="Calibri", size=11, color="000000")

    # Dòng 1: Tiêu đề động theo B3 (Từ ngày) & B4 (Đến ngày)
    ws.merge_cells("A1:K1")
    ws["A1"] = '="BÁO CÁO GIAO HÀNG TỪ "&TEXT(B3,"dd/mm/yyyy")&" ĐẾN "&TEXT(B4,"dd/mm/yyyy")'
    ws["A1"].font = font_title
    ws["A1"].alignment = Alignment(horizontal="center", vertical="center")
    ws.row_dimensions[1].height = 28

    # Khối trái: THÔNG TIN KỲ BÁO CÁO (A2:B6)
    ws.merge_cells("A2:B2")
    ws["A2"] = "THÔNG TIN KỲ BÁO CÁO"
    ws["A2"].font = font_sec_header
    ws["A2"].fill = fill_navy
    ws["A2"].alignment = Alignment(horizontal="center", vertical="center")
    ws["B2"].fill = fill_navy
    ws.row_dimensions[2].height = 19

    meta_rows = [
        (3, "Từ ngày", start_date, "dd/mm/yyyy", fill_input, font_input),
        (4, "Đến ngày", end_date, "dd/mm/yyyy", fill_input, font_input),
        (
            5,
            "Số chuyến",
            f'=COUNTIFS($A$10:$A${last_data_row},">="&$B$3,$A$10:$A${last_data_row},"<="&$B$4)',
            "#,##0",
            None,
            font_label,
        ),
        (
            6,
            "Tổng tấn",
            f'=SUMIFS($I$10:$I${last_data_row},$A$10:$A${last_data_row},">="&$B$3,$A$10:$A${last_data_row},"<="&$B$4)',
            "#,##0.00",
            None,
            font_label,
        ),
    ]
    for r, lbl, val, nf, val_fill, val_font in meta_rows:
        ws.row_dimensions[r].height = 19
        cl = ws.cell(row=r, column=1, value=lbl)
        cl.font = font_label
        cl.fill = fill_light_blue
        cl.alignment = Alignment(horizontal="left", vertical="center")
        cl.border = border_box
        cv = ws.cell(row=r, column=2, value=val)
        cv.font = val_font
        if val_fill is not None:
            cv.fill = val_fill
        cv.number_format = nf
        cv.alignment = Alignment(horizontal="right", vertical="center")
        cv.border = border_box

    # Khối phải: TỔNG HỢP CẢ KỲ (D2:J5)
    ws.merge_cells("D2:J2")
    ws["D2"] = "TỔNG HỢP CẢ KỲ"
    ws["D2"].font = font_sec_header
    ws["D2"].fill = fill_navy
    ws["D2"].alignment = Alignment(horizontal="center", vertical="center")
    for col_i in range(4, 11):
        ws.cell(row=2, column=col_i).fill = fill_navy
        ws.cell(row=2, column=col_i).border = border_box

    ws.merge_cells("D3:D4")
    ws["D3"] = "Mảng"
    ws.merge_cells("E3:F3")
    ws["E3"] = "xi măng"
    ws.merge_cells("G3:H3")
    ws["G3"] = "tro bay"
    ws.merge_cells("I3:J3")
    ws["I3"] = "Tổng cộng"
    for r in (3, 4):
        for col_i in range(4, 11):
            c = ws.cell(row=r, column=col_i)
            c.fill = fill_blue
            c.font = font_sub_header
            c.alignment = Alignment(horizontal="center", vertical="center", wrap_text=True)
            c.border = border_box

    for col_i, sub_lbl in ((5, "Chuyến"), (6, "Tấn"), (7, "Chuyến"), (8, "Tấn"), (9, "Chuyến"), (10, "Tấn")):
        ws.cell(row=4, column=col_i, value=sub_lbl)

    c_sum_lbl = ws.cell(row=5, column=4, value="Tổng")
    c_sum_lbl.fill = fill_light_blue
    c_sum_lbl.font = font_label
    c_sum_lbl.alignment = Alignment(horizontal="center", vertical="center")
    c_sum_lbl.border = border_box

    summary_cols = [
        (5, "C", "#,##0"),
        (6, "D", "#,##0.00"),
        (7, "E", "#,##0"),
        (8, "F", "#,##0.00"),
        (9, "G", "#,##0"),
        (10, "H", "#,##0.00"),
    ]
    for target_col, src_col, nf in summary_cols:
        cell = ws.cell(
            row=5,
            column=target_col,
            value=f"=SUM('Tổng hợp ngày'!{src_col}4:{src_col}{last_day_row})",
        )
        cell.fill = fill_light_blue
        cell.font = font_label
        cell.number_format = nf
        cell.alignment = Alignment(horizontal="right", vertical="center")
        cell.border = border_box

    # Dòng 9: Tiêu đề bảng chi tiết
    detail_headers = [
        "Ngày giao",
        "Mảng",
        "Mã KH chi tiết",
        "Nhà máy lấy hàng",
        "Điểm giao",
        "Biển số xe",
        "Nhà xe",
        "Mã lấy hàng NM",
        "Số tấn",
        "Nguồn số tấn",
        "Ghi chú",
    ]
    ws.row_dimensions[9].height = 32
    for col_i, label in enumerate(detail_headers, start=1):
        c = ws.cell(row=9, column=col_i, value=label)
        c.font = font_sec_header
        c.fill = fill_navy
        c.alignment = Alignment(horizontal="center", vertical="center", wrap_text=True)
        c.border = border_box

    # Dữ liệu chi tiết từ dòng 10
    for idx, item in enumerate(prepared_rows):
        r_num = 10 + idx
        ws.row_dimensions[r_num].height = 19
        for col_i, val in enumerate(item["values"], start=1):
            c = ws.cell(row=r_num, column=col_i, value=val)
            c.font = font_data
            if col_i == 1:
                c.number_format = "dd/mm/yyyy"
                c.alignment = Alignment(horizontal="center", vertical="center")
            elif col_i in (2, 6, 7, 8):
                c.alignment = Alignment(horizontal="center", vertical="center")
            elif col_i == 9:
                c.number_format = "#,##0.00"
                c.alignment = Alignment(horizontal="right", vertical="center")
            else:
                c.alignment = Alignment(horizontal="left", vertical="center")

    col_widths_s1 = {
        "A": 15.5,
        "B": 14.0,
        "C": 38.0,
        "D": 24.0,
        "E": 34.0,
        "F": 15.0,
        "G": 22.0,
        "H": 18.5,
        "I": 12.5,
        "J": 21.0,
        "K": 26.0,
    }
    for col_letter, width in col_widths_s1.items():
        ws.column_dimensions[col_letter].width = width

    ws.freeze_panes = "A10"
    ws.auto_filter.ref = f"A9:K{max(9, 9 + num_orders)}"

    # ---------------- SHEET 2: TỔNG HỢP NGÀY ----------------
    ws2 = wb.create_sheet(title="Tổng hợp ngày")
    ws2.row_dimensions[1].height = 20
    ws2["A1"] = "TỔNG HỢP THEO NGÀY"
    ws2["A1"].font = Font(name="Calibri", size=12, bold=True, color="000000")

    ws2.merge_cells("C2:D2")
    ws2["C2"] = "xi măng"
    ws2.merge_cells("E2:F2")
    ws2["E2"] = "tro bay"
    ws2.merge_cells("G2:H2")
    ws2["G2"] = "Tổng cộng"
    for col_i in range(3, 9):
        c = ws2.cell(row=2, column=col_i)
        c.fill = fill_light_blue
        c.font = font_label
        c.alignment = Alignment(horizontal="center", vertical="center")
        c.border = border_box

    s2_headers = [
        "Ngày",
        "Tháng",
        "XM - Chuyến",
        "XM - Tấn",
        "TB - Chuyến",
        "TB - Tấn",
        "Tổng chuyến",
        "Tổng tấn",
    ]
    for col_i, label in enumerate(s2_headers, start=1):
        c = ws2.cell(row=3, column=col_i, value=label)
        c.font = Font(name="Calibri", size=11, bold=True, color="FFFFFF")
        c.fill = fill_blue
        c.alignment = Alignment(horizontal="center", vertical="center")

    nf_int = '#,##0;(#,##0);"-"'
    nf_dec = '#,##0.00;(#,##0.00);"-"'
    for d_idx in range(num_days):
        r = 4 + d_idx
        cur_day = start_date + timedelta(days=d_idx)
        c_day = ws2.cell(row=r, column=1, value=cur_day)
        c_day.number_format = "dd/mm/yyyy"
        c_day.alignment = Alignment(horizontal="center", vertical="center")

        c_month = ws2.cell(row=r, column=2, value=f'=TEXT(A{r},"mm/yyyy")')
        c_month.alignment = Alignment(horizontal="center", vertical="center")

        c_xmc = ws2.cell(
            row=r,
            column=3,
            value=f"=COUNTIFS(Sheet1!$A$10:$A${last_data_row},A{r},Sheet1!$B$10:$B${last_data_row},$C$2)",
        )
        c_xmc.number_format = nf_int
        c_xmt = ws2.cell(
            row=r,
            column=4,
            value=f"=SUMIFS(Sheet1!$I$10:$I${last_data_row},Sheet1!$A$10:$A${last_data_row},A{r},Sheet1!$B$10:$B${last_data_row},$C$2)",
        )
        c_xmt.number_format = nf_dec
        c_tbc = ws2.cell(
            row=r,
            column=5,
            value=f"=COUNTIFS(Sheet1!$A$10:$A${last_data_row},A{r},Sheet1!$B$10:$B${last_data_row},$E$2)",
        )
        c_tbc.number_format = nf_int
        c_tbt = ws2.cell(
            row=r,
            column=6,
            value=f"=SUMIFS(Sheet1!$I$10:$I${last_data_row},Sheet1!$A$10:$A${last_data_row},A{r},Sheet1!$B$10:$B${last_data_row},$E$2)",
        )
        c_tbt.number_format = nf_dec
        c_tot_c = ws2.cell(row=r, column=7, value=f"=C{r}+E{r}")
        c_tot_c.number_format = nf_int
        c_tot_c.font = font_label
        c_tot_t = ws2.cell(row=r, column=8, value=f"=D{r}+F{r}")
        c_tot_t.number_format = nf_dec
        c_tot_t.font = font_label

    # Dòng tổng cuối bảng
    ws2.cell(row=total_day_row, column=1, value="Tổng (đang hiện)").font = font_label
    for col_i, col_letter, nf, is_bold in (
        (3, "C", nf_int, False),
        (4, "D", nf_dec, False),
        (5, "E", nf_int, False),
        (6, "F", nf_dec, False),
        (7, "G", nf_int, True),
        (8, "H", nf_dec, True),
    ):
        cell = ws2.cell(
            row=total_day_row,
            column=col_i,
            value=f"=SUBTOTAL(109,{col_letter}4:{col_letter}{last_day_row})",
        )
        cell.number_format = nf
        cell.font = font_label if is_bold else font_data

    # Table TongHopNgay khớp cấu trúc mẫu
    tbl = Table(displayName="TongHopNgay", ref=f"A3:H{total_day_row}")
    tbl.tableStyleInfo = TableStyleInfo(
        name="TableStyleMedium2",
        showFirstColumn=False,
        showLastColumn=False,
        showRowStripes=True,
        showColumnStripes=False,
    )
    tbl.totalsRowCount = 1
    ws2.add_table(tbl)

    for col_letter, width in (
        ("A", 18.0),
        ("B", 13.0),
        ("C", 14.0),
        ("D", 14.0),
        ("E", 14.0),
        ("F", 14.0),
        ("G", 15.0),
        ("H", 15.0),
    ):
        ws2.column_dimensions[col_letter].width = width
    ws2.freeze_panes = "A4"

    buf = BytesIO()
    wb.save(buf)
    return buf.getvalue()


def _export_orders_excel_response(
    order_ids: Optional[List[int]],
    current_user: dict,
    *,
    start_date_str: Optional[str] = None,
    end_date_str: Optional[str] = None,
    template: Optional[str] = None,
) -> Response:
    use_delivery_report = bool(
        (template or "").strip().lower() == "delivery_report"
        or (start_date_str or "").strip()
        or (end_date_str or "").strip()
    )
    parsed_start: Optional[date] = None
    parsed_end: Optional[date] = None
    if use_delivery_report:
        today_vn = datetime.now(timezone(timedelta(hours=7))).date()
        parsed_start = _parse_iso_date_strict(start_date_str, "Ngày bắt đầu")
        parsed_end = _parse_iso_date_strict(end_date_str, "Ngày kết thúc")
        if parsed_start is None and parsed_end is None:
            parsed_start = today_vn.replace(day=1)
            parsed_end = today_vn
        elif parsed_start is None:
            parsed_start = parsed_end
        elif parsed_end is None:
            parsed_end = parsed_start
        if parsed_start > parsed_end:
            raise HTTPException(
                status_code=400,
                detail="Ngày bắt đầu không được lớn hơn ngày kết thúc.",
            )
        if (parsed_end - parsed_start).days > 366:
            raise HTTPException(
                status_code=400,
                detail="Khoảng thời gian xuất báo cáo tối đa 366 ngày.",
            )

    conn = get_db()
    cur = conn.cursor()
    try:
        clean_ids = [int(i) for i in (order_ids or []) if i is not None]
        if use_delivery_report and parsed_start is not None and parsed_end is not None:
            cur.execute(
                """
                SELECT o.*,
                       p.name AS product_name,
                       p.code AS product_code,
                       u.full_name AS driver_name,
                       u.phone AS driver_phone
                FROM orders o
                LEFT JOIN products p ON o.product_id = p.id
                LEFT JOIN users u ON o.assigned_driver_id = u.id
                WHERE (o.created_at AT TIME ZONE 'Asia/Ho_Chi_Minh')::date >= %s
                  AND (o.created_at AT TIME ZONE 'Asia/Ho_Chi_Minh')::date <= %s
                  AND COALESCE(LOWER(o.status), '') <> 'cancelled'
                ORDER BY o.created_at ASC, o.id ASC
                """,
                (parsed_start, parsed_end),
            )
            orders = [dict(r) for r in cur.fetchall()]
        elif clean_ids:
            cur.execute(
                """
                SELECT o.*,
                       p.name AS product_name,
                       u.full_name AS driver_name,
                       u.phone AS driver_phone
                FROM orders o
                LEFT JOIN products p ON o.product_id = p.id
                LEFT JOIN users u ON o.assigned_driver_id = u.id
                WHERE o.id = ANY(%s)
                ORDER BY o.id DESC
                """,
                (clean_ids,),
            )
            fetched = [dict(r) for r in cur.fetchall()]
            # Giữ đúng thứ tự bộ lọc từ màn hình người dùng nếu có
            by_id = {int(r["id"]): r for r in fetched}
            orders = [by_id[oid] for oid in clean_ids if oid in by_id]
        else:
            cur.execute(
                """
                SELECT o.*,
                       p.name AS product_name,
                       u.full_name AS driver_name,
                       u.phone AS driver_phone
                FROM orders o
                LEFT JOIN products p ON o.product_id = p.id
                LEFT JOIN users u ON o.assigned_driver_id = u.id
                ORDER BY o.id DESC
                """
            )
            orders = [dict(r) for r in cur.fetchall()]

        cur.execute(
            """
            SELECT id, code, name, tax_code, contact_person, phone, email, address, note,
                   is_active, zalo_group_id, zalo_group_name,
                   pickup_location_name, delivery_location_name, product_code
            FROM customers
            WHERE COALESCE(source, 'manual') <> 'zalo_oa'
            ORDER BY is_active DESC, id ASC
            """
        )
        customers = [dict(r) for r in cur.fetchall()]

        chat_groups = {}
        try:
            cur.execute("SELECT group_id, name FROM zalo_oa_chat_groups")
            for g in cur.fetchall():
                gid = (g.get("group_id") or "").strip()
                gname = (g.get("name") or "").strip()
                if gid and gname:
                    chat_groups[gid] = gname
        except Exception:
            pass
    finally:
        cur.close()
        conn.close()

    if use_delivery_report and parsed_start is not None and parsed_end is not None:
        xlsx_bytes = _build_delivery_report_excel_bytes(
            orders=orders,
            customers=customers,
            start_date=parsed_start,
            end_date=parsed_end,
            chat_groups=chat_groups,
        )
        if parsed_start == parsed_end:
            filename = f"Bao_Cao_Giao_Hang_{parsed_start.strftime('%d.%m.%Y')}.xlsx"
        else:
            filename = (
                f"Bao_Cao_Giao_Hang_{parsed_start.strftime('%d.%m.%Y')}"
                f"_{parsed_end.strftime('%d.%m.%Y')}.xlsx"
            )
    else:
        exported_by = (current_user.get("full_name") or current_user.get("username") or "").strip()
        xlsx_bytes = _build_orders_excel_workbook_bytes(
            orders=orders,
            customers=customers,
            chat_groups=chat_groups,
            exported_by=exported_by,
        )
        ts = datetime.now(timezone(timedelta(hours=7))).strftime("%Y%m%d_%H%M%S")
        filename = f"Don_Hang_Van_Tai_{ts}.xlsx"
    return Response(
        content=xlsx_bytes,
        media_type="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        headers={"Content-Disposition": f'attachment; filename="{filename}"'},
    )


@app.post("/api/v1/orders/export-excel")
def export_orders_excel_post(
    body: Optional[OrderExportExcelRequest] = Body(default=None),
    current_user: dict = Depends(require_dispatch_staff),
):
    """Xuất danh sách đơn hàng vận tải hoặc báo cáo giao hàng theo khoảng ngày ra file Excel (.xlsx)."""
    ids = body.order_ids if body is not None else None
    start_date_str = body.start_date if body is not None else None
    end_date_str = body.end_date if body is not None else None
    template = body.template if body is not None else None
    return _export_orders_excel_response(
        ids,
        current_user,
        start_date_str=start_date_str,
        end_date_str=end_date_str,
        template=template,
    )


@app.get("/api/v1/orders/export-excel")
def export_orders_excel_get(
    start_date: Optional[str] = Query(default=None),
    end_date: Optional[str] = Query(default=None),
    template: Optional[str] = Query(default=None),
    current_user: dict = Depends(require_dispatch_staff),
):
    """Xuất danh sách đơn hàng vận tải hoặc báo cáo giao hàng theo khoảng ngày ra file Excel (.xlsx)."""
    return _export_orders_excel_response(
        None,
        current_user,
        start_date_str=start_date,
        end_date_str=end_date,
        template=template,
    )

@app.put("/api/v1/orders/{order_id}")
def update_order(order_id: int, o: OrderUpdate, current_user: dict = Depends(get_current_user)):
    roles = [str(r).strip().lower() for r in current_user.get("roles", [])]
    username = (current_user.get("username") or "").strip().lower()
    allowed = (username == "admin" or any(r in ("admin", "manager", "dispatcher") for r in roles))
    if not allowed:
        raise HTTPException(status_code=403, detail="Chỉ Quản lý và Điều phối viên mới có quyền cập nhật đơn hàng")
    _validate_order_point(o.pickup_lat, o.pickup_lng, "Nơi nhận hàng")
    _validate_order_point(o.delivery_lat, o.delivery_lng, "Điểm giao hàng")

    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT * FROM orders WHERE id = %s", (order_id,))
        existing = cur.fetchone()
        if not existing:
            raise HTTPException(status_code=404, detail="Không tìm thấy đơn hàng")

        existing_status = (existing.get("status") or "").strip().lower()
        if existing_status == "delivered":
            existing_status = "completed"

        norm_status = None
        if o.status is not None:
            norm_status = o.status.strip().lower()
            if norm_status == "delivered":
                norm_status = "completed"

        # Đơn đang ở trạng thái Hoàn thành vẫn được phép đổi sang trạng thái khác
        # (mở lại về Chờ nhận / Đã điều phối / Đang vận chuyển / Đã hủy).
        # Chỉ chặn khi giữ nguyên trạng thái Hoàn thành mà cố chỉnh sửa thông tin đơn.
        if existing_status == "completed" and (norm_status is None or norm_status == "completed"):
            raise HTTPException(
                status_code=400,
                detail="Đơn hàng đang ở trạng thái Hoàn thành. Hãy đổi trạng thái đơn sang Đang vận chuyển hoặc Đã điều phối nếu cần chỉnh sửa thông tin.",
            )

        fields = []
        values = []
        if o.order_code is not None:
            fields.append("order_code = %s")
            values.append(o.order_code.strip())
        if o.customer_code is not None:
            new_cust_code = o.customer_code.strip() or None
            fields.append("customer_code = %s")
            values.append(new_cust_code)
            if o.customer_group_id is None and new_cust_code:
                c_zalo = _lookup_customer_zalo_info(cur, new_cust_code)
                if c_zalo.get("group_id"):
                    fields.append("customer_group_id = %s")
                    values.append(c_zalo["group_id"])
        if o.factory_code is not None:
            fields.append("factory_code = %s")
            values.append(o.factory_code.strip())
        if o.product_id is not None:
            fields.append("product_id = %s")
            values.append(o.product_id)
        if o.product_detail is not None:
            fields.append("product_detail = %s")
            values.append(o.product_detail.strip() or None)
        if o.transport_type is not None:
            fields.append("transport_type = %s")
            values.append(o.transport_type)
        if o.carrier_name is not None:
            fields.append("carrier_name = %s")
            values.append(o.carrier_name.strip() or None)
        if o.customer_group_id is not None:
            fields.append("customer_group_id = %s")
            values.append(o.customer_group_id)
        if o.pickup_address is not None:
            fields.append("pickup_address = %s")
            values.append(o.pickup_address)
        # Tọa độ và bán kính: gửi null là xóa, không gửi là giữ nguyên
        sent = o.model_fields_set
        for _col in ("pickup_lat", "pickup_lng", "pickup_radius_m",
                     "delivery_lat", "delivery_lng", "delivery_radius_m"):
            if _col in sent:
                fields.append(f"{_col} = %s")
                values.append(getattr(o, _col))
        if o.delivery_address is not None:
            fields.append("delivery_address = %s")
            values.append(o.delivery_address)
        # Tài xế đi theo xe: chỉ khi đổi xe mới lấy lại tài xế phụ trách của xe mới.
        # Giữ nguyên xe thì giữ nguyên tài xế đang có của đơn; assigned_driver_id gửi lên bị bỏ qua.
        if o.assigned_vehicle_plate is not None:
            new_plate = o.assigned_vehicle_plate.strip()
            existing_plate = (existing.get("assigned_vehicle_plate") or "").strip()
            if new_plate:
                v_info = _find_vehicle(cur, new_plate)
                resolved_plate = v_info["plate_number"] if v_info else new_plate
                if resolved_plate != existing_plate:
                    # Xe đang "Tạm ngừng hoạt động" (Báo nghỉ) thì không thể gán đơn hàng cho xe đó
                    # (chỉ áp dụng với xe có trong Đội xe; xe nhập tự do sẽ không tra thấy xe)
                    if _vehicle_is_resting(cur, resolved_plate):
                        raise HTTPException(status_code=409, detail=_vehicle_resting_reason(resolved_plate, cur))
                    fields.append("assigned_vehicle_plate = %s")
                    values.append(resolved_plate)
                    fields.append("assigned_driver_id = %s")
                    values.append(v_info.get("default_driver_id") if v_info else None)
                    # Đơn tự tạo từ Zalo OA ('waiting') khi Điều phối gắn xe sẽ tự chuyển 'assigned'
                    if (existing.get("status") or "").strip().lower() == "waiting" and norm_status is None:
                        fields.append("status = %s")
                        values.append("assigned")
        if o.cargo_weight_tons is not None:
            fields.append("cargo_weight_tons = %s")
            values.append(o.cargo_weight_tons)
        if "note" in sent:
            fields.append("note = %s")
            values.append((o.note or "").strip() or None)
        if norm_status is not None:
            if norm_status == "completed":
                if not allowed:
                    raise HTTPException(
                        status_code=403,
                        detail="Chỉ Điều phối viên và Quản lý mới có quyền xác nhận Hoàn thành đơn hàng",
                    )
                missing_docs = []
                for step_key in DELIVERY_STEP_SEQUENCE:
                    meta = DELIVERY_STEP_META[step_key]
                    if not (existing.get(meta["photo_col"]) or "").strip():
                        missing_docs.append(f"{meta['title']} ({meta['doc_label']})")
                if missing_docs:
                    raise HTTPException(
                        status_code=400,
                        detail=(
                            "Chưa đủ điều kiện hoàn thành đơn hàng: Tài xế bắt buộc phải chụp đủ 4 bước giao hàng "
                            "B1. Vào nhà máy (Taplo), B2. Ra nhà máy (Phiếu cân), B3. Đến công trình (Taplo) "
                            f"và B4. Giao hàng xong (Biên bản giao hàng) (hiện còn thiếu: {', '.join(missing_docs)})."
                        ),
                    )
            fields.append("status = %s")
            values.append(norm_status)

        if fields:
            fields.append("updated_at = CURRENT_TIMESTAMP")
            values.append(order_id)
            cur.execute(f"UPDATE orders SET {', '.join(fields)} WHERE id = %s RETURNING *", tuple(values))
            conn.commit()
            updated = cur.fetchone()
        else:
            updated = existing

        cur.close()
        conn.close()
        return _attach_photo_geo_check(updated)
    except HTTPException:
        conn.close()
        raise
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))

@app.delete("/api/v1/orders/{order_id}")
def delete_order(order_id: int, current_user: dict = Depends(get_current_user)):
    roles = [str(r).lower() for r in current_user.get("roles", [])]
    username = (current_user.get("username") or "").strip().lower()
    allowed = (username == "admin" or any(r in ("admin", "manager") for r in roles))
    if not allowed:
        raise HTTPException(
            status_code=403,
            detail="Chỉ Quản trị viên (admin) và Quản lý (manager) mới có quyền xóa đơn hàng",
        )

    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT * FROM orders WHERE id = %s", (order_id,))
        existing = cur.fetchone()
        if not existing:
            raise HTTPException(status_code=404, detail="Không tìm thấy đơn hàng")
        if (existing.get("status") or "").strip().lower() == "completed":
            raise HTTPException(status_code=400, detail="Đơn hàng đã hoàn thành, không được phép xóa")

        # Xóa các ràng buộc liên quan nếu có (moc_chuyen, chung_tu_chuyen, cap_dau)
        cur.execute("DELETE FROM moc_chuyen WHERE order_id = %s", (order_id,))
        cur.execute("DELETE FROM chung_tu_chuyen WHERE order_id = %s", (order_id,))
        cur.execute("DELETE FROM cap_dau WHERE order_id = %s", (order_id,))
        cur.execute("DELETE FROM orders WHERE id = %s", (order_id,))
        conn.commit()
        cur.close()
        conn.close()
        return {"status": "success", "message": f"Đã xóa đơn hàng {existing['order_code']}"}
    except HTTPException:
        conn.close()
        raise
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))

# 7. NGHIỆP VỤ KIỂM TRA ĐẦU NGÀY (5 ẢNH)
@app.get("/api/v1/inspection/status/{plate_number}")
def check_inspection_status(plate_number: str, current_user: dict = Depends(get_current_user)):
    # Nếu là khách hàng tự chở thì miễn kiểm tra
    if current_user.get("driver_type") == "CUSTOMER_SELF":
        return {
            "plate_number": plate_number,
            "is_inspected": True,
            "can_take_trip": True,
            "bypass_inspection": True,
            "reason": "Khach hang tu cho duoc mien kiem tra dau ngay"
        }

    conn = get_db()
    cur = conn.cursor()
    # Xe dang "Tam ngung hoat dong" (Bao nghi): khong the nhan chuyen/phan hoi du dieu kien chay.
    # Chi mo lai khi Dieu phoi kich hoat lai xe HOAC Dieu phoi bam "Duyet Nhan Chuyen"
    # (review_inspection se tu kich hoat lai xe khi duyet cho xe dang bao nghi).
    cur.execute("SELECT status FROM vehicles WHERE plate_number = %s", (plate_number,))
    veh = cur.fetchone()
    veh_status = (veh.get("status") or "") if veh else ""
    if veh_status in (
        VEHICLE_STATUS_INACTIVE,
        VEHICLE_STATUS_STOPPED,
        VEHICLE_STATUS_MAINTENANCE,
    ):
        cur.close()
        conn.close()
        return {
            "plate_number": plate_number,
            "is_inspected": False,
            "can_take_trip": False,
            "bypass_inspection": False,
            "vehicle_status": veh_status,
            "reason": (
                "Xe đang ở trạng thái Ngừng hoạt động. Không thể nhận chuyến cho đến khi Quản lý/Điều phối kích hoạt lại xe."
                if veh_status == VEHICLE_STATUS_STOPPED
                else (
                    "Xe đang ở trạng thái Báo hỏng / Sửa chữa. Tài xế bấm nút 'Chạy lại' khi xe khắc phục xong để nhận chuyến trở lại."
                    if veh_status == VEHICLE_STATUS_MAINTENANCE
                    else "Xe dang Tam ngung hoat dong (Bao nghi). Khong the nhan chuyen cho den khi Dieu phoi kich hoat lai xe hoac Duyet Nhan Chuyen"
                )
            ),
        }
    lock = _evaluate_weekly_fuel_lock(
        cur,
        plate_number,
        driver_type=current_user.get("driver_type"),
    )
    cur.close()
    conn.close()
    if not lock["is_inspected"]:
        if lock["fuel_locked"]:
            reason = lock["fuel_lock_reason"]
        else:
            reason = "Chưa chụp đủ 5 ảnh trong ngày Thứ Bảy (hạn chót 23:59 Thứ Bảy, quá hạn sẽ tự khóa dầu)"
        return {
            "plate_number": plate_number,
            "is_inspected": False,
            "can_take_trip": lock["can_take_trip"],
            "fuel_locked": lock["fuel_locked"],
            "fuel_lock_reason": lock["fuel_lock_reason"],
            "auto_approved": True,
            "flag_status": lock["flag_status"],
            "inspection_date": lock["inspection_date"],
            "inspection_deadline": lock["inspection_deadline"],
            "inspection_cycle": lock["inspection_cycle"],
            "reason": reason,
        }

    return {
        "plate_number": plate_number,
        "is_inspected": True,
        "can_take_trip": True,
        "fuel_locked": False,
        "fuel_lock_reason": "",
        "auto_approved": True,
        "flag_status": "approved",
        "inspection_date": lock["inspection_date"],
        "inspection_deadline": lock["inspection_deadline"],
        "inspection_cycle": lock["inspection_cycle"],
        "reason": "Đã chụp đủ 5 ảnh tuần này (tự động đạt, không cần điều phối duyệt)",
    }

def _fill_inspection_taplo_ocr_background(
    *,
    inspection_id: int,
    plate_number: str,
    photo_url: str,
    actor_name: str,
    confirmed_km: float,
) -> None:
    """Chạy AI OCR đối soát ảnh đồng hồ Taplo 5 ảnh đầu ngày ở luồng nền, không làm treo request của tài xế."""
    if not (plate_number or "").strip() or not (photo_url or "").strip():
        return

    def _worker():
        try:
            res = resolve_or_run_verified_taplo_odo(
                get_db=get_db,
                upload_dir=UPLOAD_DIR,
                plate_number=plate_number,
                photo_url=photo_url,
                context_label="kiểm tra xe 5 ảnh đầu ngày",
                triggered_by=actor_name,
                cache_only=False,
            ) or {}
            ai_km = (
                float(res["odo_km"])
                if res.get("success") and res.get("odo_km") and float(res["odo_km"]) > 0
                else None
            )
            if ai_km is None and not res.get("anomaly"):
                return
            flag_dev = bool(res.get("anomaly")) or (
                ai_km is not None and abs(float(confirmed_km) - ai_km) > 20
            )
            conn = get_db()
            cur = conn.cursor()
            try:
                cur.execute(
                    """UPDATE kiem_tra_dau_ngay
                       SET km_ocr = COALESCE(%s, km_ocr),
                           flag_deviation_km = (flag_deviation_km OR %s)
                       WHERE id = %s""",
                    (ai_km, flag_dev, inspection_id),
                )
                conn.commit()
            finally:
                cur.close()
                conn.close()
        except Exception as e:
            print(f"[inspection_ocr] Lỗi OCR nền kiểm tra xe #{inspection_id}: {e}")

    threading.Thread(target=_worker, daemon=True).start()


@app.post("/api/v1/inspection/submit", status_code=status.HTTP_201_CREATED)
def submit_inspection(insp: InspectionSubmit, current_user: dict = Depends(get_current_user)):
    # Bộ ảnh kiểm tra xe (5 ảnh bản cũ hoặc 8 ảnh bản mới) bắt buộc có GPS: tọa độ chung + tọa độ riêng của từng ảnh
    _validate_gps(insp.gps_lat, insp.gps_lng, "Phiếu kiểm tra xe")
    photo_gps = None
    if insp.photo_gps is not None:
        if len(insp.photo_gps) not in (5, 8):
            raise HTTPException(
                status_code=400,
                detail="Phải có tọa độ GPS cho đủ bộ ảnh kiểm tra xe (5 hoặc 8 ảnh)",
            )
        for idx, g in enumerate(insp.photo_gps, start=1):
            _validate_gps(g.get("lat"), g.get("lng"), f"Ảnh kiểm tra xe số {idx}")
        photo_gps = json.dumps(insp.photo_gps)
    # Chu kỳ Thứ Bảy hàng tuần: mọi lượt chụp (kể cả CN hoặc chụp bù trong tuần)
    # được ghi nhận về đúng ngày mở phiên Thứ Bảy của chu kỳ hiện tại
    cycle_start, _cycle_end = _inspection_week_cycle()
    insp.check_date = cycle_start.isoformat()
    # Bắt buộc đủ 5 ảnh: Đầu xe, Hông phải xe, Đuôi Mooc, Hông trái xe, Taplô
    required_5 = [
        ("Đầu xe", _clean(insp.img_front_underbody)),
        ("Hông phải xe", _clean(insp.img_right_side)),
        ("Đuôi Mooc", _clean(insp.img_rear_underbody)),
        ("Hông trái xe", _clean(insp.img_left_side)),
        ("Taplô", _clean(insp.img_dashboard)),
    ]
    missing_labels = [lbl for lbl, url in required_5 if not url]
    if missing_labels:
        raise HTTPException(
            status_code=400,
            detail=f"Vui lòng chụp đủ 5 ảnh bắt buộc (còn thiếu: {', '.join(missing_labels)}).",
        )
    dashboard_url = required_5[4][1]

    actor_name = current_user.get("full_name") or current_user.get("username") or "Tài xế"
    manual_km = (
        float(insp.km_confirmed)
        if insp.km_confirmed is not None and float(insp.km_confirmed) > 0
        else (
            float(insp.km_ocr)
            if insp.km_ocr is not None and float(insp.km_ocr) > 0
            else None
        )
    )
    # Khi tài xế đã nhập số km hợp lệ, chỉ tra cache OCR (<5ms) để trả kết quả ngay
    # thay vì chạy AI OCR đồng bộ gây treo 1-2 phút trên màn hình "Đang tải 5 ảnh lên máy chủ...".
    taplo_ocr: dict = {}
    try:
        taplo_ocr = resolve_or_run_verified_taplo_odo(
            get_db=get_db,
            upload_dir=UPLOAD_DIR,
            plate_number=insp.plate_number,
            photo_url=dashboard_url,
            context_label="kiểm tra xe 5 ảnh đầu ngày",
            triggered_by=actor_name,
            cache_only=(manual_km is not None),
        ) or {}
    except Exception:
        taplo_ocr = {}

    ai_km = (
        float(taplo_ocr["odo_km"])
        if taplo_ocr.get("success") and taplo_ocr.get("odo_km")
        else None
    )
    confirmed_km = manual_km if manual_km is not None else ai_km
    if confirmed_km is None or confirmed_km <= 0:
        raise HTTPException(
            status_code=400,
            detail="Vui lòng nhập số km đồng hồ Taplo (ODO) hợp lệ.",
        )

    stored_km_ocr = ai_km if ai_km is not None else confirmed_km
    flag_deviation = bool(taplo_ocr.get("anomaly")) or (
        ai_km is not None and abs(confirmed_km - ai_km) > 20
    )
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute(
            """INSERT INTO kiem_tra_dau_ngay (check_date, plate_number, driver_id, completed_at,
                                             img_front_underbody, img_rear_underbody, img_left_side, img_right_side, img_dashboard,
                                             gps_lat, gps_lng, gps_accuracy, device_id, km_ocr, km_confirmed, flag_deviation_km,
                                             flag_status, flag_reason, flag_resolved_at,
                                             photo_gps)
               VALUES (%s, %s, %s, CURRENT_TIMESTAMP, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, 'approved', %s, CURRENT_TIMESTAMP, %s::jsonb) RETURNING *""",
            (insp.check_date, insp.plate_number, current_user["id"],
             insp.img_front_underbody, insp.img_rear_underbody, insp.img_left_side, insp.img_right_side, dashboard_url,
             insp.gps_lat, insp.gps_lng, insp.gps_accuracy, insp.device_id, stored_km_ocr, confirmed_km, flag_deviation,
             "Tự động đạt khi chụp đủ 5 ảnh",
             photo_gps)
        )
        created = cur.fetchone()
        _record_vehicle_odo_history(
            cur,
            plate_number=created["plate_number"],
            source_type="inspection",
            source_id=int(created["id"]),
            order_code=None,
            odo_km=confirmed_km,
            km_ocr=ai_km,
            photo_url=dashboard_url,
            recorded_by=actor_name,
            note=f"Kiểm tra xe tuần ({insp.check_date})",
            anomaly_flag=bool(flag_deviation),
            anomaly_note=(
                f"Km xác nhận ({confirmed_km:g} km) lệch Km AI OCR ({ai_km:g} km)"
                if flag_deviation and ai_km is not None
                else None
            ),
        )
        conn.commit()
        cur.close()
        conn.close()
        _emit_event("inspection_submitted", {
            "inspection_id": created["id"],
            "plate_number": created["plate_number"],
            "driver_id": current_user["id"],
            "driver_name": current_user.get("full_name", ""),
            "flag_status": "approved",
            "auto_approved": True,
        })
        # Nếu chưa có kết quả AI OCR trong cache -> đối soát nền sau khi đã trả HTTP 201 cho tài xế
        if ai_km is None:
            _fill_inspection_taplo_ocr_background(
                inspection_id=int(created["id"]),
                plate_number=created["plate_number"],
                photo_url=dashboard_url,
                actor_name=actor_name,
                confirmed_km=confirmed_km,
            )
        return created
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))

@app.get("/api/v1/inspections")
def get_inspections(
    date: Optional[str] = None,
    plate_number: Optional[str] = None,
    driver_id: Optional[int] = None,
    match_plate_or_driver: bool = False,
    limit: Optional[int] = None,
    current_user: dict = Depends(get_current_user),
    request: Request = None,
):
    driver_only = _is_driver_only_user(current_user)
    safe_limit = max(1, min(int(limit), 500)) if limit is not None else None
    norm_date = (date or "").strip().lower()
    if driver_only:
        cache_key = ("driver", current_user.get("id"), norm_date, safe_limit)
    else:
        cache_key = (
            "all",
            norm_date,
            (plate_number or "").strip().upper(),
            driver_id,
            bool(match_plate_or_driver),
            safe_limit,
        )

    def _build():
        conn = get_db()
        cur = conn.cursor()
        try:
            query = """
                SELECT k.*, u.full_name as driver_name, u.username as driver_username, u.phone as driver_phone,
                       v.vehicle_type, v.ownership_type, v.owner_company, v.status as vehicle_status,
                       CASE
                         WHEN v.status = 'stopped' THEN 'Ngừng hoạt động'
                         WHEN v.status = 'inactive' THEN 'Tạm ngừng hoạt động'
                         ELSE 'Đang hoạt động'
                       END as vehicle_status_label,
                       rv.full_name as resolver_name
                FROM kiem_tra_dau_ngay k
                LEFT JOIN users u ON k.driver_id = u.id
                LEFT JOIN vehicles v ON k.plate_number = v.plate_number
                LEFT JOIN users rv ON k.flag_resolved_by = rv.id
                WHERE 1=1
            """
            params = []
            if date:
                # Hỗ trợ 2 dạng: 'weekly' => toàn bộ chu kỳ Thứ Bảy hiện tại; hoặc ngày cụ thể YYYY-MM-DD
                if date.strip().lower() == "weekly":
                    cycle_start, cycle_end = _inspection_week_cycle()
                    query += " AND k.check_date BETWEEN %s AND %s"
                    params.extend([cycle_start, cycle_end])
                else:
                    query += " AND (k.check_date = %s OR DATE(k.completed_at AT TIME ZONE 'Asia/Ho_Chi_Minh') = %s)"
                    params.extend([date, date])
            if driver_only:
                uid = current_user.get("id")
                my_norm_plates = _fetch_driver_assigned_norm_plates(cur, uid)
                if my_norm_plates and uid is not None:
                    query += (
                        " AND (k.driver_id = %s OR REPLACE(REPLACE(REPLACE(UPPER(COALESCE(k.plate_number, '')), '-', ''), '.', ''), ' ', '') = ANY(%s))"
                    )
                    params.extend([uid, my_norm_plates])
                elif uid is not None:
                    query += " AND k.driver_id = %s"
                    params.append(uid)
                else:
                    query += " AND FALSE"
            elif match_plate_or_driver and plate_number and plate_number.strip() and driver_id is not None:
                query += " AND (k.plate_number ILIKE %s OR k.driver_id = %s)"
                params.extend([f"%{plate_number.strip()}%", driver_id])
            else:
                if plate_number:
                    query += " AND k.plate_number ILIKE %s"
                    params.append(f"%{plate_number}%")
                if driver_id is not None:
                    query += " AND k.driver_id = %s"
                    params.append(driver_id)
            query += " ORDER BY k.id DESC"
            if safe_limit is not None:
                query += " LIMIT %s"
                params.append(safe_limit)
            cur.execute(query, tuple(params))
            return cur.fetchall()
        finally:
            cur.close()
            conn.close()

    return cached_json_response(request, "inspections", cache_key, _build)

@app.put("/api/v1/inspections/{inspection_id}/review")
def review_inspection(inspection_id: int, review: InspectionReview, current_user: dict = Depends(get_current_user)):
    conn = get_db()
    cur = conn.cursor()
    # 'unmonitored' = Dieu phoi bam "Bo Theo Doi": tra luet chup ve trang thai binh thuong ('none')
    review_status = (review.flag_status or "").strip().lower()
    if review_status == "unmonitored":
        review_status = "none"
    try:
        cur.execute(
            """UPDATE kiem_tra_dau_ngay
               SET flag_status = %s, flag_reason = %s, flag_resolved_by = %s, flag_resolved_at = CURRENT_TIMESTAMP
               WHERE id = %s RETURNING *""",
            (review_status, review.flag_reason, current_user["id"], inspection_id)
        )
        updated = cur.fetchone()
        if not updated:
            conn.rollback()
            cur.close()
            conn.close()
            raise HTTPException(status_code=404, detail="Khong tim thay ban ghi kiem tra xe")
        # Dieu phoi bam "Duyet Nhan Chuyen" (approved) cho xe dang "Tam ngung hoat dong" (Bao nghi):
        # tu dong kich hoat lai xe (status 'ready') de tai xe nhan duoc chuyen/don hang,
        # va ghi vao lich su hoat dong cua Tai xe.
        reactivated = False
        if review_status == "approved":
            plate = (updated.get("plate_number") or "").strip()
            if plate:
                cur.execute("SELECT status FROM vehicles WHERE plate_number = %s", (plate,))
                veh = cur.fetchone()
                if veh and (veh.get("status") or "") == VEHICLE_STATUS_INACTIVE:
                    cur.execute(
                        "UPDATE vehicles SET status = %s, updated_at = CURRENT_TIMESTAMP WHERE plate_number = %s RETURNING *",
                        (VEHICLE_STATUS_READY, plate),
                    )
                    reactivated = cur.fetchone() is not None
                    if reactivated:
                        driver_id = updated.get("driver_id")
                        driver_user = None
                        if driver_id:
                            cur.execute("SELECT username, full_name FROM users WHERE id = %s", (driver_id,))
                            driver_user = cur.fetchone()
                        roles_str = ", ".join(current_user.get("roles", []) or []) or "khong ro vai tro"
                        log_driver_activity(
                            cur,
                            user_id=driver_id,
                            username=driver_user["username"] if driver_user else None,
                            full_name=driver_user["full_name"] if driver_user else None,
                            role_code="driver",
                            action="VEHOATDONG",
                            action_detail=(
                                f"{current_user.get('full_name') or current_user.get('username')} ({roles_str}) "
                                f"da Duyet Nhan Chuyen (du 5 anh dau ngay) cho xe {plate} dang Bao nghi - "
                                f"tu dong kich hoat lai xe (Tạm ngừng hoạt động → Đang hoạt động), tai xe nhan duoc chuyen/don hang binh thuong"
                            ),
                            plate=plate,
                        )
        conn.commit()
        cur.close()
        conn.close()
        updated = dict(updated)
        updated["vehicle_reactivated"] = reactivated
        _emit_event("inspection_reviewed", {
            "inspection_id": updated["id"],
            "plate_number": updated["plate_number"],
            "driver_id": updated["driver_id"],
            "flag_status": updated["flag_status"],
            "flag_reason": updated["flag_reason"],
        }, target_user_id=updated["driver_id"])
        return updated
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))


# 8. NGHIỆP VỤ CÂY DẦU (XÁC NHẬN CẤP NHIÊN LIỆU)
@app.post("/api/v1/fuel/confirm", status_code=status.HTTP_201_CREATED)
def confirm_fuel(fuel: FuelConfirm, current_user: dict = Depends(get_current_user)):
    conn = get_db()
    cur = conn.cursor()
    cur.execute("SELECT * FROM gas_stations WHERE id = %s", (fuel.gas_station_id,))
    gs = cur.fetchone()
    if not gs:
        conn.close()
        raise HTTPException(status_code=404, detail="Khong tim thay cay dau")

    # Kiểm tra khoảng cách thực tế đến cây xăng
    dist_meters = haversine_distance(fuel.gps_lat, fuel.gps_lng, gs["lat"], gs["lng"])
    flag_location = dist_meters > gs["allowed_radius_meters"]

    try:
        cur.execute(
            """INSERT INTO cap_dau (order_id, plate_number, driver_id, gas_station_id, fuel_type,
                                   liters_ocr, liters_actual, img_meter, img_receipt, gps_lat, gps_lng, flag_location_mismatch)
               VALUES (%s, %s, (SELECT assigned_driver_id FROM orders WHERE id = %s), %s, %s, %s, %s, %s, %s, %s, %s, %s) RETURNING *""",
            (fuel.order_id, fuel.plate_number, fuel.order_id, fuel.gas_station_id, fuel.fuel_type,
             fuel.liters_ocr, fuel.liters_actual, fuel.img_meter, fuel.img_receipt, fuel.gps_lat, fuel.gps_lng, flag_location)
        )
        conn.commit()
        record = cur.fetchone()
        cur.close()
        conn.close()
        return {
            "status": "success",
            "message": "Xac nhan cap dau thanh cong",
            "distance_to_station_meters": round(dist_meters, 2),
            "flag_location_mismatch": flag_location,
            "record": record
        }
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))

# 9. NGHIỆP VỤ MỐC GIỜ CHUYẾN (ĐẾN điểm giao)
@app.post("/api/v1/trip/arrive")
def milestone_arrive(m: MilestoneArrive, current_user: dict = Depends(get_current_user)):
    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute(
            """INSERT INTO moc_chuyen (order_id, plate_number, arrive_time, arrive_lat, arrive_lng, source)
               VALUES (%s, %s, CURRENT_TIMESTAMP, %s, %s, 'app') RETURNING *""",
            (m.order_id, m.plate_number, m.arrive_lat, m.arrive_lng)
        )
        conn.commit()
        record = cur.fetchone()
        cur.close()
        conn.close()
        return {"status": "success", "message": "Da ghi nhan moc gio DEN diem giao", "record": record}
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))


@app.post("/api/v1/trip/pump-done")
def milestone_pump_done(m: MilestonePumpDone, current_user: dict = Depends(get_current_user)):
    conn = get_db()
    cur = conn.cursor()
    cur.execute(
        "SELECT * FROM moc_chuyen WHERE order_id = %s ORDER BY id DESC LIMIT 1",
        (m.order_id,)
    )
    rec = cur.fetchone()
    if not rec or not rec["arrive_time"]:
        conn.close()
        raise HTTPException(status_code=400, detail="Chua ghi nhan moc gio DEN cua don hang nay")

    cur.execute("""
        UPDATE moc_chuyen 
        SET pump_done_time = CURRENT_TIMESTAMP,
            pump_done_lat = %s,
            pump_done_lng = %s,
            wait_duration_minutes = EXTRACT(EPOCH FROM (CURRENT_TIMESTAMP - arrive_time))/60,
            wait_reason_code = %s,
            wait_reason_note = %s
        WHERE id = %s RETURNING *
    """, (m.pump_done_lat, m.pump_done_lng, m.wait_reason_code, m.wait_reason_note, rec["id"]))
    
    conn.commit()
    updated = cur.fetchone()
    cur.close()
    conn.close()
    return {"status": "success", "message": "Da ghi nhan moc gio BOM XONG", "record": updated}

# 10. QUẢN LÝ CA TRỰC ĐIỀU PHỐI (DISPATCHER SHIFTS)
@app.get("/api/v1/shifts/active")
def get_active_shifts(
    current_user: dict = Depends(get_current_user),
    request: Request = None,
):
    def _build():
        conn = get_db()
        cur = conn.cursor()
        try:
            cur.execute("""
                SELECT s.id, s.user_id, s.shift_name, s.started_at, s.status, s.note, s.handover_note,
                       u.username, u.full_name, u.phone, u.avatar_url
                FROM dispatcher_shifts s
                JOIN users u ON s.user_id = u.id
                WHERE s.status = 'active'
                ORDER BY s.started_at DESC
            """)
            return cur.fetchall()
        finally:
            cur.close()
            conn.close()

    return cached_json_response(request, "shifts_active", ("all",), _build)

@app.get("/api/v1/shifts/history")
def get_shift_history(user_id: Optional[int] = None, limit: int = 50, current_user: dict = Depends(get_current_user)):
    """Lấy danh sách toàn bộ lịch sử các ca trực điều phối viên đã hoàn thành hoặc đang trực"""
    conn = get_db()
    cur = conn.cursor()
    query = """
        SELECT s.id, s.user_id, s.shift_name, s.started_at, s.ended_at, s.status, s.note, s.handover_note, s.created_at,
               ROUND(EXTRACT(EPOCH FROM (COALESCE(s.ended_at, CURRENT_TIMESTAMP) - s.started_at)) / 3600.0, 2) AS duration_hours,
               u.username, u.full_name, u.phone, u.avatar_url
        FROM dispatcher_shifts s
        JOIN users u ON s.user_id = u.id
    """
    params = []
    if user_id:
        query += " WHERE s.user_id = %s"
        params.append(user_id)
    query += " ORDER BY s.started_at DESC LIMIT %s"
    params.append(limit)

    cur.execute(query, tuple(params))
    history = cur.fetchall()
    cur.close()
    conn.close()
    return history

@app.post("/api/v1/shifts/checkin", status_code=status.HTTP_201_CREATED)
def checkin_shift(req: ShiftCheckin, current_user: dict = Depends(get_current_user)):
    user_roles = current_user.get("roles", [])
    if "dispatcher" not in user_roles and "admin" not in user_roles:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Chỉ tài khoản Điều phối viên mới được phép nhận ca trực."
        )

    user_id = current_user["id"]
    conn = get_db()
    cur = conn.cursor()
    try:
        # Kiểm tra xem user này đã có ca active nào chưa
        cur.execute("SELECT id FROM dispatcher_shifts WHERE user_id = %s AND status = 'active'", (user_id,))
        existing = cur.fetchone()
        if existing:
            cur.close()
            conn.close()
            return {"status": "success", "message": "Bạn đã trong ca trực", "shift_id": existing["id"]}

        cur.execute(
            """INSERT INTO dispatcher_shifts (user_id, shift_name, started_at, status, note)
               VALUES (%s, %s, CURRENT_TIMESTAMP, 'active', %s) RETURNING *""",
            (user_id, req.shift_name or "Ca ngày", req.note)
        )
        conn.commit()
        created = cur.fetchone()
        cur.close()
        conn.close()
        return {"status": "success", "message": "Nhận ca trực thành công", "shift": created}
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))

@app.post("/api/v1/shifts/checkout")
def checkout_shift(req: ShiftCheckout, current_user: dict = Depends(get_current_user)):
    me_id = current_user["id"]
    user_roles = current_user.get("roles", [])
    # Quản trị viên (username 'admin' hoặc vai trò admin) được đóng ca trực
    # của BẤT KỲ điều phối viên nào, vào BẤT KỲ lúc nào.
    is_admin = current_user["username"] == "admin" or "admin" in user_roles

    # Đối tượng bị đóng ca: mặc định là chính mình.
    # Nếu req.user_id trỏ tới tài khoản khác thì chỉ admin mới có quyền.
    target_user_id = me_id
    if req.user_id is not None and req.user_id != me_id:
        if not is_admin:
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="Chỉ Quản trị viên mới được phép đóng ca trực của điều phối viên khác."
            )
        target_user_id = req.user_id

    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("""
            UPDATE dispatcher_shifts 
            SET ended_at = CURRENT_TIMESTAMP,
                status = 'completed',
                handover_note = COALESCE(%s, handover_note)
            WHERE user_id = %s AND status = 'active'
            RETURNING *
        """, (req.note, target_user_id))
        conn.commit()
        updated = cur.fetchone()
        cur.close()
        conn.close()
        if not updated:
            if target_user_id != me_id:
                return {"status": "warning", "message": "Điều phối viên này hiện không có ca trực đang mở"}
            return {"status": "warning", "message": "Không tìm thấy ca trực đang mở của bạn"}
        return {"status": "success", "message": "Kết thúc ca trực thành công", "shift": updated}
    except Exception as e:
        conn.rollback()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))


def _save_order_photo(order_id: int, photo_type: str, img_data: str) -> str:
    if not img_data:
        return ""
    if img_data.startswith("/uploads/") or img_data.startswith("uploads/") or img_data.startswith("http"):
        return img_data
    base_upload = globals().get("UPLOAD_DIR", "uploads")
    upload_dir = os.path.join(base_upload, "orders")
    os.makedirs(upload_dir, exist_ok=True)
    raw = img_data.split(",")[1] if "," in img_data else img_data
    filename = f"order_{order_id}_{photo_type}_{int(datetime.now().timestamp())}.jpg"
    filepath = os.path.join(upload_dir, filename)
    with open(filepath, "wb") as f:
        f.write(base64.b64decode(raw))
    return f"/uploads/orders/{filename}"

class OrderWaitingReasonSubmit(BaseModel):
    reason: str
    voice_url: Optional[str] = None


@app.post("/api/v1/orders/{order_id}/waiting-reason")
def submit_order_waiting_reason(
    order_id: int,
    body: OrderWaitingReasonSubmit,
    current_user: dict = Depends(get_current_user),
):
    """Tài xế gửi lý do vì sao xe đang chờ tại điểm giao."""
    cleaned_reason = _clean(body.reason)
    if not cleaned_reason:
        raise HTTPException(status_code=400, detail="Vui lòng chọn hoặc nhập lý do chờ")

    conn = get_db()
    cur = conn.cursor()
    try:
        cur.execute("SELECT * FROM orders WHERE id = %s", (order_id,))
        order = cur.fetchone()
        if not order:
            raise HTTPException(status_code=404, detail="Không tìm thấy đơn hàng")

        cur.execute(
            """
            UPDATE orders
            SET waiting_reason = %s,
                waiting_recorded_at = CURRENT_TIMESTAMP,
                waiting_voice_url = COALESCE(%s, waiting_voice_url),
                updated_at = CURRENT_TIMESTAMP
            WHERE id = %s
            RETURNING *
            """,
            (cleaned_reason, body.voice_url, order_id),
        )
        updated_order = cur.fetchone()
        conn.commit()

        # Tạo thông báo log nội bộ
        actor = current_user.get("full_name") or current_user.get("username") or "Tài xế"
        veh = (order.get("assigned_vehicle_plate") or "").strip()
        ord_code = (order.get("order_code") or f"#{order_id}").strip()
        try:
            cur.execute(
                """
                INSERT INTO audit_logs (user_id, action, target_type, target_id, details)
                VALUES (%s, 'ORDER_WAITING_REASON', 'orders', %s, %s)
                """,
                (current_user.get("id"), str(order_id), f"{actor} báo lý do xe {veh} chờ đơn {ord_code}: {cleaned_reason}")
            )
            conn.commit()
        except Exception:
            pass

        return {
            "success": True,
            "message": f"Đã ghi nhận lý do chờ: {cleaned_reason}",
            "order_id": order_id,
            "waiting_reason": cleaned_reason,
            "waiting_recorded_at": str(updated_order.get("waiting_recorded_at")),
        }
    finally:
        cur.close()
        conn.close()


@app.post("/api/v1/orders/{order_id}/attachment")
def submit_order_attachment(
    order_id: int,
    payload: OrderAttachmentSubmit,
    current_user: dict = Depends(get_current_user),
):
    conn = get_db()
    cur = conn.cursor()
    cur.execute("SELECT * FROM orders WHERE id = %s", (order_id,))
    existing = cur.fetchone()
    if not existing:
        cur.close()
        conn.close()
        raise HTTPException(status_code=404, detail="Không tìm thấy đơn hàng")

    if (existing.get("status") or "").strip().lower() in ("completed", "delivered"):
        cur.close()
        conn.close()
        raise HTTPException(
            status_code=400,
            detail="Đơn hàng đang ở trạng thái Hoàn thành, không thể gửi ảnh chứng từ. Vui lòng liên hệ Điều phối mở lại trạng thái đơn nếu cần chụp bổ sung.",
        )

    actor = current_user.get("full_name") or current_user.get("username") or "Người dùng"
    ptype = _normalize_order_photo_type(payload.photo_type)
    if ptype not in ORDER_PHOTO_PREFIX:
        cur.close()
        conn.close()
        raise HTTPException(status_code=400, detail=f"Loại hình chụp không hợp lệ: {ptype}")

    # 4 bước giao hàng bắt buộc theo đúng trình tự chuyến (B1 -> B2 -> B3 -> B4).
    # Vượt bán kính GPS chỉ ghi nhận cảnh báo để App thông báo và Điều phối theo dõi, không chặn tài xế.
    DRIVER_ONLY_PHOTOS = DELIVERY_STEP_SEQUENCE
    geo_warning: Optional[str] = None
    if ptype in DRIVER_ONLY_PHOTOS:
        user_roles = [r.lower() for r in current_user.get("roles", [])]
        if "driver" not in user_roles:
            cur.close()
            conn.close()
            raise HTTPException(
                status_code=403,
                detail="Ảnh chụp chuyến hàng chỉ tài khoản Tài xế mới được gửi",
            )
        # Bắt buộc tuân thủ đúng trình tự 4 bước: B1. Vào nhà máy -> B2. Ra nhà máy -> B3. Đến công trình -> B4. Giao hàng xong
        seq_err = _validate_delivery_step_sequence(existing, ptype)
        if seq_err:
            cur.close()
            conn.close()
            raise HTTPException(status_code=400, detail=seq_err)

        # Mọi ảnh của tài xế đều bắt buộc có tọa độ GPS lúc chụp
        try:
            _validate_gps(payload.gps_lat, payload.gps_lng)
        except HTTPException:
            cur.close()
            conn.close()
            raise

        # Chỉ đánh giá cảnh báo nếu vượt quá bán kính; vẫn cho lưu ảnh và thực hiện tiếp các bước sau
        geo_warning = _evaluate_order_photo_geo_warning(
            existing,
            ptype,
            payload.gps_lat,
            payload.gps_lng,
        )
    else:
        # Mọi ảnh của tài xế đều bắt buộc có tọa độ GPS lúc chụp
        try:
            _validate_gps(payload.gps_lat, payload.gps_lng)
        except HTTPException:
            cur.close()
            conn.close()
            raise

    prefix = ORDER_PHOTO_PREFIX[ptype]
    gps_sql = (
        f"{prefix}_gps_lat = %s, {prefix}_gps_lng = %s, "
        f"{prefix}_gps_accuracy = %s, "
        f"{prefix}_gps_captured_at = COALESCE(%s, CURRENT_TIMESTAMP),"
    )
    gps_params = (
        payload.gps_lat,
        payload.gps_lng,
        payload.gps_accuracy,
        _parse_gps_time(payload.gps_captured_at),
    )
    try:
        saved_path = _save_order_photo(order_id, ptype, payload.photo_base64)
        manual_odo_km: Optional[float] = None
        if payload.odo_km is not None:
            try:
                parsed_odo = float(payload.odo_km)
                if parsed_odo > 0:
                    manual_odo_km = parsed_odo
            except (TypeError, ValueError):
                manual_odo_km = None

        if ptype == "pump_slip_before":
            cur.execute(
                f"""
                UPDATE orders
                SET pump_slip_before_photo_url = %s,
                    pump_slip_before_time = CURRENT_TIMESTAMP,
                    pump_slip_before_by = %s,
                    pump_slip_before_note = COALESCE(%s, pump_slip_before_note),
                    pump_slip_before_odo_km = COALESCE(%s, pump_slip_before_odo_km),
                    {gps_sql}
                    status = CASE WHEN status IN ('waiting', 'assigned') THEN 'in_progress' ELSE status END,
                    updated_at = CURRENT_TIMESTAMP
                WHERE id = %s
                RETURNING *
                """,
                (saved_path, actor, payload.note, manual_odo_km, *gps_params, order_id),
            )
        elif ptype == "weigh_slip":
            normalized_tonnage = normalize_tonnage_to_tons(payload.tonnage) if payload.tonnage is not None else None
            cur.execute(
                f"""
                UPDATE orders
                SET weigh_slip_photo_url = %s,
                    weigh_slip_time = CURRENT_TIMESTAMP,
                    weigh_slip_tonnage = COALESCE(%s, weigh_slip_tonnage),
                    weigh_slip_code = COALESCE(%s, weigh_slip_code),
                    weigh_slip_ocr_json = NULL,
                    weigh_slip_ocr_summary = NULL,
                    {gps_sql}
                    status = CASE WHEN status IN ('waiting', 'assigned') THEN 'in_progress' ELSE status END,
                    updated_at = CURRENT_TIMESTAMP
                WHERE id = %s
                RETURNING *
                """,
                (saved_path, normalized_tonnage, payload.slip_code, *gps_params, order_id),
            )
        elif ptype == "arrival_photo":
            cur.execute(
                f"""
                UPDATE orders
                SET arrival_photo_url = %s,
                    arrival_photo_time = CURRENT_TIMESTAMP,
                    arrival_photo_note = COALESCE(%s, arrival_photo_note),
                    arrival_photo_odo_km = COALESCE(%s, arrival_photo_odo_km),
                    {gps_sql}
                    status = CASE WHEN status IN ('waiting', 'assigned') THEN 'in_progress' ELSE status END,
                    updated_at = CURRENT_TIMESTAMP
                WHERE id = %s
                RETURNING *
                """,
                (saved_path, payload.note, manual_odo_km, *gps_params, order_id),
            )
        elif ptype == "delivery_slip":
            cur.execute(
                f"""
                UPDATE orders
                SET delivery_slip_photo_url = %s,
                    delivery_slip_time = CURRENT_TIMESTAMP,
                    delivery_slip_note = COALESCE(%s, delivery_slip_note),
                    delivery_slip_ocr_json = NULL,
                    delivery_slip_ocr_summary = NULL,
                    {gps_sql}
                    status = CASE WHEN status <> 'cancelled' THEN 'completed' ELSE status END,
                    updated_at = CURRENT_TIMESTAMP
                WHERE id = %s
                RETURNING *
                """,
                (saved_path, payload.note, *gps_params, order_id),
            )
        elif ptype == "breakdown":
            cur.execute(
                f"""
                UPDATE orders
                SET has_breakdown = TRUE,
                    breakdown_status = 'reported',
                    breakdown_photo_url = %s,
                    breakdown_reason = COALESCE(%s, breakdown_reason),
                    breakdown_location = COALESCE(%s, breakdown_location),
                    breakdown_time = CURRENT_TIMESTAMP,
                    breakdown_reported_by = %s,
                    {gps_sql}
                    updated_at = CURRENT_TIMESTAMP
                WHERE id = %s
                RETURNING *
                """,
                (saved_path, payload.note, payload.location, actor, *gps_params, order_id),
            )
        elif ptype == "repair":
            r_status = payload.repair_status or "fixed"
            b_status = "resolved" if r_status == "fixed" else "repairing"
            cur.execute(
                f"""
                UPDATE orders
                SET repair_photo_url = %s,
                    repair_status = %s,
                    repair_note = COALESCE(%s, repair_note),
                    repair_time = CURRENT_TIMESTAMP,
                    repair_by = %s,
                    breakdown_status = %s,
                    {gps_sql}
                    updated_at = CURRENT_TIMESTAMP
                WHERE id = %s
                RETURNING *
                """,
                (saved_path, r_status, payload.note, actor, b_status, *gps_params, order_id),
            )
        else:
            cur.close()
            conn.close()
            raise HTTPException(status_code=400, detail=f"Loại hình chụp không hợp lệ: {ptype}")

        updated = cur.fetchone()
        ord_code = (updated or existing).get("order_code") or f"#{order_id}"
        veh_plate = (updated or existing).get("assigned_vehicle_plate") or ""

        # Ghi nhận lịch sử ODO cho B1 (Vào nhà máy) và B3 (Đến công trình)
        if ptype in ("pump_slip_before", "arrival_photo") and manual_odo_km is not None:
            _record_vehicle_odo_history(
                cur,
                plate_number=veh_plate,
                source_type=f"order_{ptype}",
                source_id=order_id,
                order_code=ord_code,
                odo_km=manual_odo_km,
                photo_url=saved_path,
                recorded_by=actor,
                note=DELIVERY_STEP_META[ptype]["title"],
            )

        # Chỉ tự động đẩy lên nhóm Zalo OA khi tài xế chụp B4. Giao hàng xong (Phiếu giao)
        zalo_push_job: Optional[dict] = None
        if ptype in ZALO_OA_AUTO_PUSH_STEP_TYPES and ZALO_OA_ORDER_PUSH_ENABLED:
            try:
                target_ord = updated or existing
                zalo_info = _resolve_order_zalo_group(cur, target_ord)
                target_gid = (zalo_info.get("group_id") or "").strip()
                target_gname = (zalo_info.get("group_name") or "").strip()
                if target_gid:
                    prod_name = ""
                    prod_id = target_ord.get("product_id")
                    if prod_id:
                        try:
                            cur.execute(
                                "SELECT name FROM products WHERE id = %s LIMIT 1",
                                (prod_id,),
                            )
                            p_row = cur.fetchone()
                            if p_row:
                                prod_name = (p_row.get("name") or "").strip()
                        except Exception:
                            prod_name = ""
                    meta = DELIVERY_STEP_META[ptype]
                    odo_for_msg = manual_odo_km
                    if odo_for_msg is None and meta.get("odo_col"):
                        odo_for_msg = target_ord.get(meta["odo_col"])
                    note_for_msg = payload.note
                    if not note_for_msg and meta.get("note_col"):
                        note_for_msg = target_ord.get(meta["note_col"])
                    tonnage_for_msg = (
                        (
                            payload.tonnage
                            if payload.tonnage is not None
                            else target_ord.get("weigh_slip_tonnage")
                        )
                        if ptype == "weigh_slip"
                        else None
                    )
                    slip_code_for_msg = (
                        (payload.slip_code or target_ord.get("weigh_slip_code"))
                        if ptype == "weigh_slip"
                        else None
                    )
                    msg_text = _format_order_step_zalo_message(
                        target_ord,
                        ptype,
                        actor,
                        customer_name=zalo_info.get("customer_name") or "",
                        product_name=prod_name,
                        odo_km=odo_for_msg,
                        tonnage=tonnage_for_msg,
                        slip_code=slip_code_for_msg,
                        note=note_for_msg,
                        event_time=target_ord.get(meta["time_col"]),
                    )
                    zalo_push_job = {
                        "order_id": order_id,
                        "ptype": ptype,
                        "group_id": target_gid,
                        "group_name": target_gname,
                        "message_text": msg_text,
                        "image_url": _build_public_upload_url(saved_path),
                        "photo_path": saved_path,
                        "plate_number": veh_plate,
                        "order_code": ord_code,
                        "actor": actor,
                        "is_test_override": bool(zalo_info.get("is_test_override")),
                    }
                else:
                    cur.execute(
                        f"""UPDATE orders
                            SET {ptype}_zalo_status = %s,
                                {ptype}_zalo_error = %s
                            WHERE id = %s""",
                        (
                            "skipped_no_group",
                            "Đơn hàng / Khách hàng chưa gắn Group ID Zalo OA.",
                            order_id,
                        ),
                    )
            except Exception as zalo_prep_err:
                print(
                    f"[zalo_oa] Lỗi chuẩn bị đẩy Zalo {ptype} đơn #{order_id}: {zalo_prep_err}"
                )

        try:
            u_roles = [r.lower() for r in current_user.get("roles", [])]
            role_code = "driver" if "driver" in u_roles else (u_roles[0] if u_roles else "user")
            p_label = ORDER_PHOTO_GEO_LABELS.get(ptype, ptype)
            odo_suffix = f" (ODO: {_format_odo_display(manual_odo_km)} km)" if manual_odo_km else ""
            geo_suffix = " [Cảnh báo GPS ngoài bán kính]" if geo_warning else ""
            completed_suffix = (
                " -> Hoàn thành đơn hàng"
                if ptype == "delivery_slip" and (updated or {}).get("status") == "completed"
                else ""
            )
            log_driver_activity(
                cur,
                user_id=current_user.get("id"),
                username=current_user.get("username"),
                full_name=actor,
                role_code=role_code,
                action=f"ORDER_PHOTO_{ptype.upper()}",
                action_detail=f"Chụp & gửi ảnh {p_label} cho đơn {ord_code}{odo_suffix}{geo_suffix}{completed_suffix}",
                plate=veh_plate,
            )
        except Exception:
            pass
        conn.commit()
        cur.close()
        conn.close()

        # Đẩy thông báo + ảnh chứng từ 4 bước giao hàng sang nhóm Zalo OA trên luồng nền sau khi commit
        if zalo_push_job is not None:
            _dispatch_order_step_zalo_background(**zalo_push_job)
        elif ptype == "delivery_slip":
            # Kể cả khi chưa gắn nhóm Zalo OA hoặc tắt push Zalo, vẫn chạy OCR nền để rà soát & cập nhật đơn hàng
            _dispatch_order_slip_ocr_only_background(
                order_id=order_id,
                ptype=ptype,
                photo_path=saved_path,
                plate_number=veh_plate,
                order_code=ord_code,
                actor=actor,
            )

        # Nếu là B1/B3 chụp Taplo mà tài xế chưa nhập tay số km -> chạy OCR nền bổ sung
        if ptype in ("pump_slip_before", "arrival_photo") and manual_odo_km is None and veh_plate:
            _fill_order_taplo_odo_background(
                order_id=order_id,
                ptype=ptype,
                plate_number=veh_plate,
                order_code=ord_code,
                photo_url=saved_path,
                actor=actor,
            )

        resp = _attach_photo_geo_check(updated)
        if isinstance(resp, dict) and geo_warning:
            resp["geo_warning"] = geo_warning
        return resp
    except HTTPException:
        raise
    except Exception as e:
        conn.rollback()
        cur.close()
        conn.close()
        raise HTTPException(status_code=400, detail=str(e))
