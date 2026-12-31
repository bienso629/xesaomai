import asyncio
import csv
import io
import os
import shutil
import sys
import tempfile
import unittest
import zipfile
from datetime import datetime, timedelta, timezone
from urllib.parse import urlencode

BACKEND_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if BACKEND_DIR not in sys.path:
    sys.path.insert(0, BACKEND_DIR)

from fastapi import FastAPI
import driver_photos_export_module as export_mod

VN_TZ = timezone(timedelta(hours=7))


class _MiniAsgiResponse:
    def __init__(self, status_code: int, headers: dict, body: bytes):
        self.status_code = status_code
        self.headers = {k.lower(): v for k, v in headers.items()}
        self.body = body


class _MiniAsgiClient:
    def __init__(self, app: FastAPI):
        self.app = app

    def get(self, path: str, params: dict | None = None) -> _MiniAsgiResponse:
        qs = urlencode({k: v for k, v in (params or {}).items() if v is not None})
        scope = {
            "type": "http",
            "asgi": {"version": "3.0"},
            "http_version": "1.1",
            "method": "GET",
            "scheme": "http",
            "path": path,
            "raw_path": path.encode("ascii"),
            "query_string": qs.encode("utf-8"),
            "headers": [],
            "client": ("127.0.0.1", 12345),
            "server": ("testserver", 80),
        }

        status_code = 500
        resp_headers: dict[str, str] = {}
        chunks: list[bytes] = []

        async def receive():
            return {"type": "http.request", "body": b"", "more_body": False}

        async def send(message):
            nonlocal status_code, resp_headers
            if message["type"] == "http.response.start":
                status_code = message["status"]
                resp_headers = {
                    k.decode("latin-1"): v.decode("latin-1")
                    for k, v in message.get("headers", [])
                }
            elif message["type"] == "http.response.body":
                chunks.append(message.get("body", b""))

        asyncio.run(self.app(scope, receive, send))
        return _MiniAsgiResponse(status_code, resp_headers, b"".join(chunks))


class _FakePhotoCursor:
    def __init__(self, data_by_table: dict):
        self.data_by_table = data_by_table
        self._rows: list[dict] = []

    def execute(self, query: str, params=()):
        q = " ".join(query.lower().split())
        if "from kiem_tra_dau_ngay" in q:
            self._rows = list(self.data_by_table.get("kiem_tra_dau_ngay", []))
        elif "from orders" in q:
            self._rows = list(self.data_by_table.get("orders", []))
        elif "from fuel_requests" in q:
            self._rows = list(self.data_by_table.get("fuel_requests", []))
        elif "from bao_hong" in q:
            self._rows = list(self.data_by_table.get("bao_hong", []))
        elif "from cap_dau" in q:
            self._rows = list(self.data_by_table.get("cap_dau", []))
        elif "from chung_tu_chuyen" in q:
            self._rows = list(self.data_by_table.get("chung_tu_chuyen", []))
        elif "from vehicle_odo_history" in q:
            self._rows = list(self.data_by_table.get("vehicle_odo_history", []))
        else:
            self._rows = []

    def fetchall(self):
        return self._rows

    def close(self):
        pass


class _FakePhotoConn:
    def __init__(self, data_by_table: dict):
        self.data_by_table = data_by_table

    def cursor(self):
        return _FakePhotoCursor(self.data_by_table)

    def close(self):
        pass


class DriverPhotosExportTests(unittest.TestCase):
    def setUp(self):
        self.tmp_root = tempfile.mkdtemp(prefix="test_driver_photos_", dir=BACKEND_DIR)
        self.upload_dir = os.path.join(self.tmp_root, "uploads")
        os.makedirs(os.path.join(self.upload_dir, "orders"), exist_ok=True)
        os.makedirs(os.path.join(self.upload_dir, "gas_station_qr"), exist_ok=True)

        self.outside_file = os.path.join(self.tmp_root, "secret.jpg")
        with open(self.outside_file, "wb") as f:
            f.write(b"SECRET")

        self.files = {
            "insp_front.jpg": b"INSP_FRONT",
            "insp_dash.jpg": b"INSP_DASH",
            "orders/b1.jpg": b"ORD_B1_CONTENT",
            "orders/b4.jpg": b"ORD_B4_CONTENT",
            "orders/b4_zalo_wm.jpg": b"WATERMARK_COPY_SHOULD_SKIP",
            "fuel_before.jpg": b"FUEL_BEFORE",
            "gas_station_qr/qr_50h.png": b"QR_CODE_SHOULD_SKIP",
            "breakdown.jpg": b"BREAKDOWN_PHOTO",
            "manual_odo.jpg": b"MANUAL_ODO_PHOTO",
        }
        for rel, content in self.files.items():
            full = os.path.join(self.upload_dir, rel)
            with open(full, "wb") as f:
                f.write(content)

        # Thêm b2, b3 và ảnh sự cố trên đơn để kiểm thử lọc theo order_steps
        self.files["orders/b2.jpg"] = b"ORD_B2_CONTENT"
        self.files["orders/b3.jpg"] = b"ORD_B3_CONTENT"
        self.files["orders/repair.jpg"] = b"ORD_REPAIR_CONTENT"
        for rel in ("orders/b2.jpg", "orders/b3.jpg", "orders/repair.jpg"):
            with open(os.path.join(self.upload_dir, rel), "wb") as f:
                f.write(self.files[rel])

        self.now_vn = datetime(2026, 12, 23, 10, 0, tzinfo=VN_TZ)
        self.old_vn = datetime(2026, 11, 10, 10, 0, tzinfo=VN_TZ)
        self.db_data = {
            "kiem_tra_dau_ngay": [
                {
                    "id": 101,
                    "plate_number": "50H-449.66",
                    "check_date": self.now_vn.date(),
                    "event_at": self.now_vn,
                    "img_front_underbody": "/uploads/insp_front.jpg",
                    "img_rear_underbody": "/uploads/missing_file.jpg",
                    "img_left_side": "/uploads/../secret.jpg",
                    "img_right_side": None,
                    "img_dashboard": "/uploads/insp_dash.jpg",
                    "actor_name": "Kim Vết",
                }
            ],
            "orders": [
                {
                    "id": 201,
                    "order_code": "SM-201",
                    "assigned_vehicle_plate": "50H-449.66",
                    "created_at": self.now_vn,
                    "pump_slip_before_photo_url": "/uploads/orders/b1.jpg",
                    "pump_slip_before_time": self.now_vn,
                    "delivery_slip_photo_url": "/uploads/orders/b4.jpg",
                    "delivery_slip_time": self.now_vn,
                    "weigh_slip_photo_url": "/uploads/orders/b4_zalo_wm.jpg",
                    "weigh_slip_time": self.now_vn,
                    "arrival_photo_url": None,
                    "arrival_photo_time": None,
                    "pump_slip_photo_url": None,
                    "pump_slip_time": None,
                    "breakdown_photo_url": None,
                    "repair_photo_url": None,
                    "actor_name": "Kim Vết",
                },
                {
                    "id": 202,
                    "order_code": "SM-OLD",
                    "assigned_vehicle_plate": "50E-889.50",
                    "created_at": self.old_vn,
                    "pump_slip_before_photo_url": "/uploads/insp_dash.jpg",  # trùng file kiểm tra xe
                    "pump_slip_before_time": self.old_vn,
                    "delivery_slip_photo_url": None,
                    "delivery_slip_time": None,
                    "weigh_slip_photo_url": None,
                    "weigh_slip_time": None,
                    "arrival_photo_url": None,
                    "arrival_photo_time": None,
                    "pump_slip_photo_url": None,
                    "pump_slip_time": None,
                    "breakdown_photo_url": None,
                    "repair_photo_url": None,
                    "actor_name": "Bùi Văn Phong",
                },
            ],
            "fuel_requests": [
                {
                    "id": 301,
                    "plate_number": "50H-449.66",
                    "driver_name": "Kim Vết",
                    "requested_at": self.now_vn,
                    "completed_at": self.now_vn,
                    "before_taplo_photo_url": "/uploads/fuel_before.jpg",
                    "after_taplo_photo_url": "/uploads/gas_station_qr/qr_50h.png",
                    "fuel_receipt_photo_url": None,
                    "fuel_tank_photo_url": None,
                }
            ],
            "bao_hong": [
                {
                    "id": 401,
                    "plate_number": "50H-449.66",
                    "img_url": "/uploads/breakdown.jpg",
                    "created_at": self.now_vn,
                    "actor_name": "Kim Vết",
                }
            ],
            "vehicle_odo_history": [
                {
                    "id": 501,
                    "plate_number": "50H-449.66",
                    "photo_url": "/uploads/manual_odo.jpg",
                    "extra_photo_url": None,
                    "recorded_by": "Admin",
                    "recorded_at": self.now_vn,
                }
            ],
        }

    def tearDown(self):
        shutil.rmtree(self.tmp_root, ignore_errors=True)

    def _build_client(self, current_user: dict) -> _MiniAsgiClient:
        app = FastAPI()

        def fake_user():
            return current_user

        export_mod.register_driver_photos_export_routes(
            app,
            get_db=lambda: _FakePhotoConn(self.db_data),
            get_current_user=fake_user,
            upload_dir=self.upload_dir,
        )
        return _MiniAsgiClient(app)

    def test_role_guard_allows_only_admin_and_manager(self):
        dispatcher_client = self._build_client(
            {"id": 10, "username": "dieuphoi_tan", "roles": ["dispatcher"]}
        )
        driver_client = self._build_client(
            {"id": 20, "username": "taixe_kimvet", "roles": ["driver"]}
        )
        manager_client = self._build_client(
            {"id": 2, "username": "giamdoc_lam", "roles": ["manager"]}
        )
        admin_client = self._build_client(
            {"id": 1, "username": "admin", "roles": ["admin"]}
        )

        self.assertEqual(dispatcher_client.get("/api/v1/driver-photos/export/summary").status_code, 403)
        self.assertEqual(dispatcher_client.get("/api/v1/driver-photos/export/download").status_code, 403)
        self.assertEqual(driver_client.get("/api/v1/driver-photos/export/summary").status_code, 403)
        self.assertEqual(manager_client.get("/api/v1/driver-photos/export/summary").status_code, 200)
        self.assertEqual(admin_client.get("/api/v1/driver-photos/export/summary").status_code, 200)

    def test_summary_and_download_zip_dedup_excludes_qr_watermark_and_traversal(self):
        client = self._build_client({"id": 1, "username": "admin", "roles": ["admin"]})
        summary_res = client.get("/api/v1/driver-photos/export/summary")
        self.assertEqual(summary_res.status_code, 200)
        import json

        summary = json.loads(summary_res.body.decode("utf-8"))
        # 7 file duy nhất: insp_front, insp_dash, b1, b4, fuel_before, breakdown, manual_odo
        # Bỏ qua: missing_file, ../secret.jpg, b4_zalo_wm.jpg, qr_50h.png và bản trùng insp_dash ở orders
        self.assertEqual(summary["total_files"], 7)
        self.assertEqual(summary["missing_file_count"], 2)  # missing_file.jpg & ../secret.jpg

        dl_res = client.get("/api/v1/driver-photos/export/download")
        self.assertEqual(dl_res.status_code, 200)
        self.assertEqual(dl_res.headers.get("content-type"), "application/zip")
        self.assertEqual(dl_res.headers.get("x-photo-count"), "7")
        self.assertIn("attachment; filename=", dl_res.headers.get("content-disposition", ""))

        with zipfile.ZipFile(io.BytesIO(dl_res.body), "r") as zf:
            names = zf.namelist()
            self.assertIn("manifest.csv", names)
            self.assertEqual(len(names), 8)  # 7 ảnh + manifest.csv
            self.assertFalse(any("secret" in n for n in names))
            self.assertFalse(any("qr_50h" in n for n in names))
            self.assertFalse(any("zalo_wm" in n for n in names))
            self.assertTrue(any(n.startswith("kiem_tra_xe/2026-12-23/") for n in names))
            self.assertTrue(any(n.startswith("don_hang/2026-12-23/") for n in names))
            self.assertTrue(any(n.startswith("do_dau/2026-12-23/") for n in names))
            self.assertTrue(any(n.startswith("bao_hong/2026-12-23/") for n in names))
            self.assertTrue(any(n.startswith("odo_thu_cong/2026-12-23/") for n in names))

            csv_text = zf.read("manifest.csv").decode("utf-8-sig")
            rows = list(csv.reader(io.StringIO(csv_text)))
            self.assertEqual(len(rows), 8)  # 1 header + 7 ảnh

    def test_filters_by_category_date_and_plate_plus_empty_404(self):
        client = self._build_client({"id": 2, "username": "mgr", "roles": ["manager"]})

        # Lọc đơn hàng trong ngày 2026-12-23 -> chỉ b1.jpg & b4.jpg
        res = client.get(
            "/api/v1/driver-photos/export/download",
            params={
                "category": "order",
                "date_from": "2026-12-23",
                "date_to": "2026-12-23",
                "plate_number": "50H44966",
            },
        )
        self.assertEqual(res.status_code, 200)
        self.assertEqual(res.headers.get("x-photo-count"), "2")

        # Biển số không tồn tại -> 404
        res_empty = client.get(
            "/api/v1/driver-photos/export/download",
            params={"plate_number": "99Z-999.99"},
        )
        self.assertEqual(res_empty.status_code, 404)

        # Khoảng ngày ngược -> 400
        res_bad = client.get(
            "/api/v1/driver-photos/export/summary",
            params={"date_from": "2026-12-25", "date_to": "2026-12-20"},
        )
        self.assertEqual(res_bad.status_code, 400)

    def test_filter_order_steps_b1_b2_b3_b4(self):
        self.db_data["orders"][0]["weigh_slip_photo_url"] = "/uploads/orders/b2.jpg"
        self.db_data["orders"][0]["arrival_photo_url"] = "/uploads/orders/b3.jpg"
        self.db_data["orders"][0]["repair_photo_url"] = "/uploads/orders/repair.jpg"
        client = self._build_client({"id": 1, "username": "admin", "roles": ["admin"]})

        # Không truyền order_steps -> lấy đủ B1-B4 + sửa chữa (5 ảnh cho đơn SM-201)
        all_res = client.get(
            "/api/v1/driver-photos/export/summary",
            params={
                "category": "order",
                "date_from": "2026-12-23",
                "date_to": "2026-12-23",
            },
        )
        self.assertEqual(all_res.status_code, 200)
        import json

        all_data = json.loads(all_res.body.decode("utf-8"))
        self.assertEqual(all_data["total_files"], 5)
        self.assertIsNone(all_data["order_steps"])

        # Lọc riêng B2, B4 -> chỉ b2.jpg và b4.jpg, bỏ B1/B3/repair
        sub_res = client.get(
            "/api/v1/driver-photos/export/download",
            params={
                "category": "order",
                "date_from": "2026-12-23",
                "date_to": "2026-12-23",
                "order_steps": "B4, b2",
            },
        )
        self.assertEqual(sub_res.status_code, 200)
        self.assertEqual(sub_res.headers.get("x-photo-count"), "2")
        self.assertIn("order_b2_b4_", sub_res.headers.get("content-disposition", ""))
        with zipfile.ZipFile(io.BytesIO(sub_res.body), "r") as zf:
            names = [n for n in zf.namelist() if n != "manifest.csv"]
            self.assertEqual(len(names), 2)
            self.assertTrue(any("b2_phieu_can" in n for n in names))
            self.assertTrue(any("b4_giao_hang" in n for n in names))
            self.assertFalse(any("b1_vao_nha_may" in n for n in names))
            self.assertFalse(any("b3_den_cong_trinh" in n for n in names))
            self.assertFalse(any("sua_chua_don" in n for n in names))

        # Lọc cả 4 bước b1,b2,b3,b4 -> loại trừ repair.jpg
        b14_res = client.get(
            "/api/v1/driver-photos/export/summary",
            params={
                "category": "order",
                "date_from": "2026-12-23",
                "date_to": "2026-12-23",
                "order_steps": "b1,b2,b3,b4",
            },
        )
        self.assertEqual(b14_res.status_code, 200)
        b14_data = json.loads(b14_res.body.decode("utf-8"))
        self.assertEqual(b14_data["total_files"], 4)
        self.assertEqual(b14_data["order_steps"], ["b1", "b2", "b3", "b4"])

        # Token không hợp lệ -> 400
        bad_res = client.get(
            "/api/v1/driver-photos/export/summary",
            params={"category": "order", "order_steps": "b1,b9"},
        )
        self.assertEqual(bad_res.status_code, 400)


if __name__ == "__main__":
    unittest.main()
