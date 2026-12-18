import os
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

BACKEND_DIR = Path(__file__).resolve().parents[1]
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

os.environ.setdefault("UPLOAD_DIR", str(BACKEND_DIR.parent / "uploads"))

from fastapi import HTTPException
from pydantic import ValidationError

import main as backend_main


class _FakeFuelCursor:
    def __init__(self, row: dict):
        self.row = dict(row)
        self.updated_params = None
        self._last_result = None

    def execute(self, sql, params=None):
        q = " ".join(str(sql).split()).lower()
        if q.startswith("select * from fuel_requests where id ="):
            self._last_result = dict(self.row)
            return
        if q.startswith("select username, full_name from users where id ="):
            self._last_result = {"username": "taixe_cu", "full_name": "Nguyễn Văn Cu"}
            return
        if q.startswith("update fuel_requests"):
            self.updated_params = params
            self.row["status"] = "completed"
            self.row["after_taplo_photo_url"] = params[0]
            self.row["after_odo_km"] = params[1]
            self.row["fuel_tank_photo_url"] = params[5]
            self.row["fuel_receipt_photo_url"] = params[6]
            self.row["liters_filled"] = params[7]
            self._last_result = None
            return
        self._last_result = None

    def fetchone(self):
        return self._last_result

    def fetchall(self):
        return [dict(self.row)]

    def close(self):
        pass


class _FakeFuelConn:
    def __init__(self, cursor: _FakeFuelCursor):
        self._cursor = cursor
        self.committed = False
        self.rolled_back = False

    def cursor(self):
        return self._cursor

    def commit(self):
        self.committed = True

    def rollback(self):
        self.rolled_back = True

    def close(self):
        pass


class TestFuelRequest4Photos(unittest.TestCase):
    def test_ddl_includes_fuel_tank_photo_url_column_and_migration(self):
        joined = "\n".join(backend_main.FUEL_REQUESTS_DDL)
        self.assertIn("fuel_tank_photo_url TEXT", joined)
        self.assertIn(
            "ALTER TABLE fuel_requests ADD COLUMN IF NOT EXISTS fuel_tank_photo_url TEXT",
            joined,
        )

    def test_model_requires_fuel_tank_photo_url(self):
        with self.assertRaises(ValidationError):
            backend_main.FuelRequestComplete(
                after_taplo_photo_url="/uploads/taplo_after.jpg",
                fuel_receipt_photo_url="/uploads/receipt.jpg",
                after_odo_km=123500,
            )

    def test_complete_rejects_empty_fuel_tank_photo_url(self):
        body = backend_main.FuelRequestComplete(
            after_taplo_photo_url="/uploads/taplo_after.jpg",
            fuel_tank_photo_url="   ",
            fuel_receipt_photo_url="/uploads/receipt.jpg",
            after_odo_km=123500,
        )
        with self.assertRaises(HTTPException) as ctx:
            backend_main.complete_fuel_request(
                request_id=99,
                body=body,
                current_user={"id": 7, "username": "taixe_cu", "full_name": "Nguyễn Văn Cu"},
            )
        self.assertEqual(ctx.exception.status_code, 400)
        self.assertIn("03 ảnh sau khi đổ dầu", ctx.exception.detail)
        self.assertIn("Miệng bình dầu đầy", ctx.exception.detail)

    def test_complete_saves_all_3_post_fuel_photos_and_hides_qr(self):
        approved_row = {
            "id": 99,
            "plate_number": "50F-220.83",
            "driver_id": 7,
            "driver_name": "Nguyễn Văn Cu",
            "order_code": None,
            "before_taplo_photo_url": "/uploads/taplo_before.jpg",
            "before_odo_km": 123000.0,
            "status": "approved",
            "qr_image_url": "/uploads/qr_50F22083.png",
            "ai_anomaly_note": None,
        }
        shared_cursor = _FakeFuelCursor(approved_row)
        conns = []

        def fake_get_db():
            c = _FakeFuelConn(shared_cursor)
            conns.append(c)
            return c

        body = backend_main.FuelRequestComplete(
            after_taplo_photo_url="/uploads/taplo_after.jpg",
            fuel_tank_photo_url="/uploads/tank_full.jpg",
            fuel_receipt_photo_url="/uploads/receipt.jpg",
            after_odo_km=123500.0,
            liters_filled=180.0,
            note="Đã đổ đầy bình",
        )

        with (
            patch.object(backend_main, "get_db", side_effect=fake_get_db),
            patch.object(
                backend_main,
                "resolve_or_run_verified_taplo_odo",
                return_value={"success": True, "odo_km": 123500.0, "anomaly": False},
            ),
            patch.object(backend_main, "log_driver_activity"),
            patch.object(backend_main, "_record_vehicle_odo_history"),
            patch.object(backend_main, "_emit_event"),
            patch.object(backend_main, "trigger_fuel_ocr_background"),
            patch.object(
                backend_main,
                "_fetch_fuel_requests",
                side_effect=lambda cur, **kw: [
                    backend_main._format_fuel_request_row(shared_cursor.row, include_qr_for_manager=False)
                ],
            ),
        ):
            res = backend_main.complete_fuel_request(
                request_id=99,
                body=body,
                current_user={"id": 7, "username": "taixe_cu", "full_name": "Nguyễn Văn Cu"},
            )

        self.assertTrue(conns[-1].committed)
        self.assertEqual(shared_cursor.updated_params[0], "/uploads/taplo_after.jpg")
        self.assertEqual(shared_cursor.updated_params[5], "/uploads/tank_full.jpg")
        self.assertEqual(shared_cursor.updated_params[6], "/uploads/receipt.jpg")
        self.assertEqual(res["status"], "completed")
        self.assertFalse(res["qr_visible"])
        self.assertEqual(res["before_taplo_photo_url"], "/uploads/taplo_before.jpg")
        self.assertEqual(res["after_taplo_photo_url"], "/uploads/taplo_after.jpg")
        self.assertEqual(res["fuel_tank_photo_url"], "/uploads/tank_full.jpg")
        self.assertEqual(res["fuel_receipt_photo_url"], "/uploads/receipt.jpg")


if __name__ == "__main__":
    unittest.main()
