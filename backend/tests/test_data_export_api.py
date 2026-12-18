import asyncio
from datetime import date, datetime, timedelta, timezone
from io import BytesIO
import json
import os
import sys
from urllib.parse import urlsplit
import unittest
from unittest.mock import MagicMock

from fastapi import FastAPI
import openpyxl

BACKEND_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if BACKEND_DIR not in sys.path:
    sys.path.insert(0, BACKEND_DIR)

import data_export_api_module as export_mod

VN_TZ = timezone(timedelta(hours=7))


class _AsgiResponse:
    def __init__(self, status_code: int, content: bytes, headers: dict):
        self.status_code = status_code
        self.content = content
        self.headers = headers

    def json(self):
        return json.loads(self.content.decode("utf-8"))


class _MiniAsgiClient:
    """Client ASGI thuần chuẩn Python để chạy test trên mọi môi trường không cần httpx."""

    def __init__(self, app: FastAPI):
        self.app = app

    def _call(self, method: str, url: str, headers: dict = None, json_body=None) -> _AsgiResponse:
        parts = urlsplit(url)
        raw_headers = [(b"host", b"testserver")]
        body_bytes = b""
        if json_body is not None:
            body_bytes = json.dumps(json_body).encode("utf-8")
            raw_headers.append((b"content-type", b"application/json"))
        for k, v in (headers or {}).items():
            raw_headers.append((k.lower().encode("latin-1"), str(v).encode("latin-1")))

        scope = {
            "type": "http",
            "asgi": {"version": "3.0"},
            "http_version": "1.1",
            "method": method.upper(),
            "scheme": "http",
            "path": parts.path,
            "raw_path": parts.path.encode("latin-1"),
            "query_string": parts.query.encode("latin-1"),
            "headers": raw_headers,
            "client": ("127.0.0.1", 50000),
            "server": ("testserver", 80),
        }
        sent = False
        status_code = 500
        resp_headers = {}
        chunks = []

        async def receive():
            nonlocal sent
            if not sent:
                sent = True
                return {"type": "http.request", "body": body_bytes, "more_body": False}
            return {"type": "http.disconnect"}

        async def send(msg):
            nonlocal status_code, resp_headers
            if msg["type"] == "http.response.start":
                status_code = msg["status"]
                resp_headers = {k.decode("latin-1").lower(): v.decode("latin-1") for k, v in msg.get("headers", [])}
            elif msg["type"] == "http.response.body":
                chunks.append(msg.get("body", b""))

        asyncio.run(self.app(scope, receive, send))
        return _AsgiResponse(status_code, b"".join(chunks), resp_headers)

    def get(self, url: str, headers: dict = None) -> _AsgiResponse:
        return self._call("GET", url, headers=headers)

    def post(self, url: str, json: dict = None, headers: dict = None) -> _AsgiResponse:
        return self._call("POST", url, headers=headers, json_body=json)

    def patch(self, url: str, json: dict = None, headers: dict = None) -> _AsgiResponse:
        return self._call("PATCH", url, headers=headers, json_body=json)

    def delete(self, url: str, headers: dict = None) -> _AsgiResponse:
        return self._call("DELETE", url, headers=headers)


class FakeTokenStoreCursor:
    """Giả lập PostgreSQL cursor cho quản trị App Token & các truy vấn xuất dữ liệu."""

    def __init__(self, state: dict):
        self.state = state
        self._one = None
        self._many = []

    def execute(self, sql: str, params=None):
        q = " ".join(sql.split())
        q_low = q.lower()
        params = params or ()

        # 1. Quản trị api_app_tokens
        if "insert into api_app_tokens" in q_low:
            name, desc, prefix, tok_hash, scopes_json, exp, uid, uname = params
            rec = {
                "id": len(self.state["tokens"]) + 1,
                "name": name,
                "description": desc,
                "token_prefix": prefix,
                "token_hash": tok_hash,
                "scopes": ["export:read"],
                "is_active": True,
                "expires_at": exp,
                "created_by_user_id": uid,
                "created_by_username": uname,
                "last_used_at": None,
                "last_used_ip": None,
                "usage_count": 0,
                "revoked_at": None,
                "revoked_by_username": None,
                "created_at": datetime(2026, 12, 13, 11, 0, tzinfo=VN_TZ),
            }
            self.state["tokens"].append(rec)
            self._one = dict(rec)
            return

        if "from api_app_tokens where token_hash =" in q_low:
            th = params[0]
            found = next((t for t in self.state["tokens"] if t["token_hash"] == th), None)
            self._one = dict(found) if found else None
            return

        if "update api_app_tokens set last_used_at" in q_low:
            ip_val, tid = params
            for t in self.state["tokens"]:
                if t["id"] == tid:
                    t["last_used_ip"] = ip_val
                    t["usage_count"] = (t.get("usage_count") or 0) + 1
                    t["last_used_at"] = datetime.now(VN_TZ)
            return

        if "from api_app_tokens order by id desc" in q_low:
            self._many = [dict(t) for t in reversed(self.state["tokens"])]
            return

        if "update api_app_tokens set is_active = false" in q_low:
            uname, tid = params
            found = None
            for t in self.state["tokens"]:
                if t["id"] == tid:
                    t["is_active"] = False
                    t["revoked_by_username"] = uname
                    found = {"id": tid}
            self._one = found
            return

        # 2. Đơn hàng (orders)
        if "sum_cargo_tons" in q_low:
            self._one = {
                "total": 1,
                "sum_cargo_tons": 32.5,
                "sum_weigh_tons": 32.48,
                "completed_count": 1,
            }
            return

        if "o.arrival_photo_photo_url_compat" in q_low:
            self._many = [
                {
                    "id": 901,
                    "order_code": "SM-202612-01",
                    "factory_code": "NM-01",
                    "status": "completed",
                    "created_at": datetime(2026, 12, 10, 8, 0, tzinfo=VN_TZ),
                    "updated_at": datetime(2026, 12, 10, 12, 30, tzinfo=VN_TZ),
                    "customer_code": "KH01",
                    "customer_name": "Bê Tông Sao Mai",
                    "customer_tax_code": "0305577560",
                    "customer_phone": "0909000111",
                    "zalo_group_id": "g_123",
                    "zalo_group_name": "Nhóm KH01",
                    "product_code": "XM_ROI",
                    "product_name": "Xi măng rời",
                    "product_detail": "PCB40",
                    "cargo_weight_tons": 32.5,
                    "weigh_slip_tonnage": 32.48,
                    "weigh_slip_code": "PC-8899",
                    "transport_type": "internal",
                    "carrier_name": "Sao Mai",
                    "assigned_vehicle_plate": "50H-449.66",
                    "assigned_driver_id": 11,
                    "driver_username": "taixe_kimvet",
                    "driver_name": "Kim Vết",
                    "driver_phone": "0787825959",
                    "pickup_address": "Nhà máy Xi măng",
                    "pickup_lat": 10.77,
                    "pickup_lng": 106.69,
                    "delivery_address": "Trạm trộn Thủ Đức",
                    "delivery_lat": 10.85,
                    "delivery_lng": 106.75,
                    "pump_slip_before_time": datetime(2026, 12, 10, 8, 15, tzinfo=VN_TZ),
                    "pump_slip_before_odo_km": 51200.0,
                    "pump_slip_before_photo_url": "/uploads/orders/b1.jpg",
                    "pump_slip_before_gps_lat": 10.77,
                    "pump_slip_before_gps_lng": 106.69,
                    "pump_slip_before_zalo_status": "sent",
                    "weigh_slip_time": datetime(2026, 12, 10, 9, 0, tzinfo=VN_TZ),
                    "weigh_slip_photo_url": "/uploads/orders/b2.jpg",
                    "weigh_slip_gps_lat": 10.77,
                    "weigh_slip_gps_lng": 106.69,
                    "weigh_slip_ocr_summary": "32.48 tấn",
                    "weigh_slip_zalo_status": "sent",
                    "arrival_photo_time": datetime(2026, 12, 10, 10, 0, tzinfo=VN_TZ),
                    "arrival_photo_odo_km": 51240.0,
                    "arrival_photo_url": "/uploads/orders/b3.jpg",
                    "arrival_photo_note": "Chờ bồn đầy",
                    "arrival_photo_gps_lat": 10.85,
                    "arrival_photo_gps_lng": 106.75,
                    "arrival_photo_zalo_status": "sent",
                    "delivery_slip_time": datetime(2026, 12, 10, 12, 30, tzinfo=VN_TZ),
                    "delivery_slip_photo_url": "/uploads/orders/b4.jpg",
                    "delivery_slip_note": "Đã giao đủ",
                    "delivery_slip_gps_lat": 10.85,
                    "delivery_slip_gps_lng": 106.75,
                    "delivery_slip_ocr_summary": "Hợp lệ",
                    "delivery_slip_zalo_status": "sent",
                    "has_breakdown": False,
                    "breakdown_status": None,
                    "breakdown_reason": None,
                    "breakdown_time": None,
                    "breakdown_photo_url": None,
                    "repair_status": None,
                    "repair_note": None,
                    "repair_time": None,
                    "repair_photo_url": None,
                }
            ]
            return

        # 3. Kiểm tra 5 ảnh đầu ngày
        if "from kiem_tra_dau_ngay k where" in q_low and "count(*)" in q_low:
            self._one = {"total": 2}
            return

        if "from kiem_tra_dau_ngay k left join users d" in q_low:
            self._many = [
                {
                    "id": 1,
                    "check_date": date(2026, 12, 10),
                    "plate_number": "50H-449.66",
                    "driver_id": 11,
                    "driver_username": "taixe_kimvet",
                    "driver_name": "Kim Vết",
                    "completed_at": datetime(2026, 12, 10, 6, 30, tzinfo=VN_TZ),
                    "created_at": datetime(2026, 12, 10, 6, 25, tzinfo=VN_TZ),
                    "img_front_underbody": "/uploads/f1.jpg",
                    "img_rear_underbody": "/uploads/f2.jpg",
                    "img_left_side": "/uploads/f3.jpg",
                    "img_right_side": "/uploads/f4.jpg",
                    "img_dashboard": "/uploads/f5.jpg",
                    "gps_lat": 10.7,
                    "gps_lng": 106.6,
                    "gps_accuracy": 5.0,
                    "device_id": "dev1",
                    "km_ocr": 51190.0,
                    "km_confirmed": 51190.0,
                    "flag_deviation_km": False,
                    "has_abnormal_flag": False,
                    "flag_reason": None,
                    "flag_status": "approved",
                    "flag_resolved_by": 2,
                    "resolved_by_name": "Điều phối Huệ",
                    "flag_resolved_at": datetime(2026, 12, 10, 6, 35, tzinfo=VN_TZ),
                },
                {
                    "id": 2,
                    "check_date": date(2026, 12, 11),
                    "plate_number": "50H-449.66",
                    "driver_id": 11,
                    "driver_username": "taixe_kimvet",
                    "driver_name": "Kim Vết",
                    "completed_at": datetime(2026, 12, 11, 6, 30, tzinfo=VN_TZ),
                    "created_at": datetime(2026, 12, 11, 6, 25, tzinfo=VN_TZ),
                    "img_front_underbody": "/uploads/bad1.jpg",
                    "img_rear_underbody": "/uploads/bad2.jpg",
                    "img_left_side": "/uploads/bad3.jpg",
                    "img_right_side": "/uploads/bad4.jpg",
                    "img_dashboard": "/uploads/bad5.jpg",
                    "gps_lat": 10.7,
                    "gps_lng": 106.6,
                    "gps_accuracy": 5.0,
                    "device_id": "dev1",
                    "km_ocr": 51300.0,
                    "km_confirmed": 51300.0,
                    "flag_deviation_km": False,
                    "has_abnormal_flag": True,
                    "flag_reason": "Ảnh mờ",
                    "flag_status": "rejected",
                    "flag_resolved_by": 2,
                    "resolved_by_name": "Điều phối Huệ",
                    "flag_resolved_at": datetime(2026, 12, 11, 6, 40, tzinfo=VN_TZ),
                },
            ]
            return

        # 4. Cấp dầu
        if "total_liters" in q_low:
            self._one = {"total": 1, "total_liters": 180.5}
            return

        if "'fuel_request' as record_source" in q_low:
            self._many = [
                {
                    "record_source": "fuel_request",
                    "id": 55,
                    "event_time": datetime(2026, 12, 10, 14, 0, tzinfo=VN_TZ),
                    "completed_at": datetime(2026, 12, 10, 14, 25, tzinfo=VN_TZ),
                    "plate_number": "50H-449.66",
                    "driver_id": 11,
                    "driver_name": "Kim Vết",
                    "gas_station_id": 1,
                    "gas_station_name": "CH Xăng Dầu 17",
                    "order_id": 901,
                    "order_code": "SM-202612-01",
                    "status": "completed",
                    "before_odo_km": 51250.0,
                    "after_odo_km": 51251.0,
                    "liters_actual": 180.5,
                    "liters_ocr": 180.5,
                    "before_taplo_photo_url": "/uploads/t_before.jpg",
                    "after_taplo_photo_url": "/uploads/t_after.jpg",
                    "fuel_tank_photo_url": "/uploads/tank_full.jpg",
                    "fuel_receipt_photo_url": "/uploads/receipt.jpg",
                    "gps_lat": 10.78,
                    "gps_lng": 106.70,
                    "approved_by_name": "Quản lý Oanh",
                    "approved_at": datetime(2026, 12, 10, 14, 5, tzinfo=VN_TZ),
                    "anomaly_flag": False,
                    "note": "Đổ đầy bình",
                }
            ]
            return

        # 5. Báo hỏng
        if "'pre_trip' as source" in q_low and "count(*)" in q_low:
            self._one = {"total": 1}
            return

        if "'pre_trip' as source" in q_low:
            self._many = [
                {
                    "source": "pre_trip",
                    "record_id": 7,
                    "order_code": None,
                    "plate_number": "50H-449.66",
                    "driver_name": "Kim Vết",
                    "category": "Lốp xe",
                    "description": "Mòn lốp phụ",
                    "photo_url": "/uploads/lop.jpg",
                    "decision": "allow_run",
                    "decided_by_name": "Điều phối Huệ",
                    "decided_at": datetime(2026, 12, 10, 7, 0, tzinfo=VN_TZ),
                    "repair_status": None,
                    "repair_note": None,
                    "repair_photo_url": None,
                    "reported_at": datetime(2026, 12, 10, 6, 45, tzinfo=VN_TZ),
                }
            ]
            return

        # 6. Tuân thủ tháng (TuanThuThang)
        if "with trip_days as" in q_low:
            self._many = [
                {
                    "driver_id": 11,
                    "username": "taixe_kimvet",
                    "full_name": "Kim Vết",
                    "phone": "0787825959",
                    "driver_type": "INTERNAL",
                    "default_vehicle_plate": "50H-449.66",
                    "run_days": 10,
                    "trip_count": 14,
                    "full_5photo_days": 9,
                    "approved_days": 9,
                    "rejected_days": 1,
                    "reminder_count": 0,
                },
                {
                    "driver_id": 12,
                    "username": "taixe_thao",
                    "full_name": "Nguyễn Văn Thảo",
                    "phone": "0972840341",
                    "driver_type": "INTERNAL",
                    "default_vehicle_plate": "50H-446.76",
                    "run_days": 10,
                    "trip_count": 10,
                    "full_5photo_days": 8,
                    "approved_days": 8,
                    "rejected_days": 0,
                    "reminder_count": 2,
                },
                {
                    "driver_id": 99,
                    "username": "taixe_thue",
                    "full_name": "Tài xế Thuê Ngoài",
                    "phone": "0900111222",
                    "driver_type": "RENTAL",
                    "default_vehicle_plate": "51C-63554",
                    "run_days": 5,
                    "trip_count": 5,
                    "full_5photo_days": 5,
                    "approved_days": 5,
                    "rejected_days": 0,
                    "reminder_count": 0,
                },
            ]
            return

        # 7. Danh mục người dùng / tài xế (đảm bảo password_hash bị chặn nếu có)
        if "from users u left join user_roles" in q_low:
            self._many = [
                {
                    "id": 11,
                    "username": "taixe_kimvet",
                    "password_hash": "$2b$12$SECRET_SHOULD_NEVER_LEAK",
                    "full_name": "Kim Vết",
                    "phone": "0787825959",
                    "email": None,
                    "address": None,
                    "driver_type": "INTERNAL",
                    "contractor_name": None,
                    "customer_name": None,
                    "is_active": True,
                    "notes": None,
                    "created_at": datetime(2026, 10, 30, 8, 0, tzinfo=VN_TZ),
                    "updated_at": datetime(2026, 12, 1, 8, 0, tzinfo=VN_TZ),
                    "assigned_vehicle_plate": "50H-449.66",
                    "roles": "driver",
                }
            ]
            return

        self._one = {"total": 0}
        self._many = []

    def fetchone(self):
        return self._one

    def fetchall(self):
        return list(self._many)

    def close(self):
        pass


class DataExportApiTests(unittest.TestCase):
    def setUp(self):
        self.state = {"tokens": []}
        self.users_by_jwt = {
            "jwt_admin": {"id": 1, "username": "admin", "roles": ["admin"]},
            "jwt_manager": {"id": 2, "username": "quanly_oanh", "roles": ["manager"]},
            "jwt_dispatcher": {"id": 3, "username": "dieuphoi_hue", "roles": ["dispatcher"]},
            "jwt_driver": {"id": 11, "username": "taixe_kimvet", "roles": ["driver"]},
        }

        def fake_get_db():
            conn = MagicMock()
            conn.cursor.return_value = FakeTokenStoreCursor(self.state)
            return conn

        def fake_get_current_user(token: str = ""):
            u = self.users_by_jwt.get(token)
            if not u:
                from fastapi import HTTPException
                raise HTTPException(status_code=401, detail="JWT không hợp lệ")
            return u

        def fake_require_admin_or_manager(request_token_header: str = ""):
            return self.current_admin_caller

        app = FastAPI()
        self.current_admin_caller = self.users_by_jwt["jwt_admin"]

        def dep_admin_or_manager():
            roles = [r.lower() for r in self.current_admin_caller.get("roles", [])]
            if self.current_admin_caller["username"] != "admin" and not any(r in ("admin", "manager") for r in roles):
                from fastapi import HTTPException
                raise HTTPException(status_code=403, detail="Chỉ Admin hoặc Manager")
            return self.current_admin_caller

        export_mod.register_data_export_routes(
            app,
            get_db=fake_get_db,
            get_current_user=fake_get_current_user,
            require_admin_or_manager=dep_admin_or_manager,
            public_host_getter=lambda: "https://saomai-api.type.vn",
        )
        self.app = app
        self.client = _MiniAsgiClient(app)

    def test_auth_rejects_anonymous_and_driver_jwt_but_allows_manager_and_dispatcher(self):
        r_anon = self.client.get("/api/v1/export/catalog")
        self.assertEqual(r_anon.status_code, 401)

        r_drv = self.client.get("/api/v1/export/catalog", headers={"Authorization": "Bearer jwt_driver"})
        self.assertEqual(r_drv.status_code, 403)

        r_mgr = self.client.get("/api/v1/export/catalog", headers={"Authorization": "Bearer jwt_manager"})
        self.assertEqual(r_mgr.status_code, 200)
        self.assertEqual(r_mgr.json()["auth_mode"], "jwt")
        self.assertEqual(r_mgr.json()["actor"], "quanly_oanh")

        r_disp = self.client.get("/api/v1/export/orders", headers={"Authorization": "Bearer jwt_dispatcher"})
        self.assertEqual(r_disp.status_code, 200)
        self.assertEqual(r_disp.json()["total"], 1)

    def test_app_token_lifecycle_hash_storage_headers_and_revocation(self):
        # Tạo App Token mới cho phần mềm kế toán / ERP
        r_create = self.client.post(
            "/api/v1/admin/app-tokens",
            json={"name": "Phan mem Ke toan ERP", "description": "Đồng bộ chuyến & phiếu cân", "expires_in_days": 365},
        )
        self.assertEqual(r_create.status_code, 201)
        body = r_create.json()
        raw_tok = body["app_token"]
        self.assertTrue(raw_tok.startswith("sm_live_"))
        self.assertEqual(len(self.state["tokens"]), 1)
        # Tuyệt đối không lưu plaintext token trong DB
        self.assertNotEqual(self.state["tokens"][0]["token_hash"], raw_tok)
        self.assertEqual(len(self.state["tokens"][0]["token_hash"]), 64)

        # Liệt kê token không lộ chuỗi raw_token
        r_list = self.client.get("/api/v1/admin/app-tokens")
        self.assertEqual(r_list.status_code, 200)
        self.assertNotIn("app_token", r_list.json()["items"][0])

        # Gọi API qua cả 3 kiểu Header chuẩn của phần mềm bên thứ 3
        for hdrs in (
            {"X-App-Token": raw_tok},
            {"X-API-Key": raw_tok},
            {"Authorization": f"Bearer {raw_tok}"},
        ):
            res = self.client.get("/api/v1/export/orders", headers=hdrs)
            self.assertEqual(res.status_code, 200)
            self.assertEqual(res.json()["auth_mode"], "app_token")

        self.assertEqual(self.state["tokens"][0]["usage_count"], 3)

        # Thu hồi App Token -> lập tức bị từ chối 401
        r_rev = self.client.delete(f"/api/v1/admin/app-tokens/{body['id']}")
        self.assertEqual(r_rev.status_code, 200)
        r_after = self.client.get("/api/v1/export/orders", headers={"X-App-Token": raw_tok})
        self.assertEqual(r_after.status_code, 401)

    def test_datasets_json_and_excel_follow_appendix01_rules(self):
        r_create = self.client.post("/api/v1/admin/app-tokens", json={"name": "PowerQuery"})
        tok = r_create.json()["app_token"]
        hdr = {"X-App-Token": tok}

        # 1. Orders + Mốc giờ + Phiếu cân/giao
        orders_json = self.client.get("/api/v1/export/orders?month=2026-12", headers=hdr).json()
        self.assertEqual(orders_json["items"][0]["wait_at_delivery_minutes"], 150.0)
        self.assertEqual(
            orders_json["items"][0]["weigh_slip_photo_url"],
            "https://saomai-api.type.vn/uploads/orders/b2.jpg",
        )

        milestones = self.client.get("/api/v1/export/trip-milestones?month=2026-12", headers=hdr).json()
        self.assertTrue(milestones["items"][0]["over_120m_flag"])

        slips = self.client.get("/api/v1/export/slips?slip_type=weigh_slip", headers=hdr).json()
        self.assertEqual(slips["total"], 1)
        self.assertEqual(slips["items"][0]["slip_code"], "PC-8899")

        # 2. Kiểm tra 5 ảnh đầu ngày: ẩn 5 ảnh khi bị rejected, giữ nguyên URL tuyệt đối khi approved
        insp = self.client.get("/api/v1/export/daily-inspections", headers=hdr).json()["items"]
        self.assertEqual(insp[0]["img_dashboard"], "https://saomai-api.type.vn/uploads/f5.jpg")
        self.assertIsNone(insp[1]["img_front_underbody"])
        self.assertIsNone(insp[1]["img_dashboard"])

        # 3. Tuân thủ tháng (TuanThuThang): 9/10 = 90% -> 100%; 8/10 = 80% -> 50%; RENTAL -> Không áp dụng
        comp = self.client.get("/api/v1/export/monthly-compliance?month=2026-12", headers=hdr).json()["items"]
        self.assertEqual(comp[0]["allowance_pct"], 100)
        self.assertEqual(comp[1]["allowance_pct"], 50)
        self.assertIsNone(comp[2]["allowance_pct"])
        self.assertEqual(comp[2]["allowance_label"], "Không áp dụng")

        # 4. Danh mục tài xế không bao giờ rò rỉ password_hash
        drvs = self.client.get("/api/v1/export/drivers", headers=hdr).json()["items"]
        self.assertNotIn("password_hash", drvs[0])

        # 5. Xuất Excel đơn lẻ (?format=excel) và Xuất trọn bộ 5 sheet Phụ lục 01 (/api/v1/export/all/excel)
        r_xlsx_single = self.client.get("/api/v1/export/orders?month=2026-12&format=excel", headers=hdr)
        self.assertEqual(r_xlsx_single.status_code, 200)
        wb1 = openpyxl.load_workbook(BytesIO(r_xlsx_single.content))
        self.assertEqual(wb1.sheetnames, ["Don_hang_giao_nhan"])
        self.assertEqual(wb1["Don_hang_giao_nhan"]["B4"].value, "SM-202612-01")

        r_xlsx_all = self.client.get("/api/v1/export/all/excel?month=2026-12", headers=hdr)
        self.assertEqual(r_xlsx_all.status_code, 200)
        wb_all = openpyxl.load_workbook(BytesIO(r_xlsx_all.content))
        self.assertEqual(
            wb_all.sheetnames,
            [
                "1_Don_hang_Giao_nhan",
                "2_Kiem_tra_5_anh",
                "3_Cap_dau",
                "4_Bao_hong_Su_co",
                "5_Tuan_thu_thang",
            ],
        )


if __name__ == "__main__":
    unittest.main()
