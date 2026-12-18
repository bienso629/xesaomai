import json
import sys
import unittest
from pathlib import Path
from unittest.mock import patch

from fastapi import HTTPException

BACKEND_DIR = Path(__file__).resolve().parents[1]
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

import main as backend_main


def _make_photo_gps(count: int):
    return [
        {
            "step": i + 1,
            "name": f"Bước {i + 1}",
            "url": f"/uploads/step_{i + 1}.jpg",
            "lat": 10.75 + i * 0.0001,
            "lng": 106.75 + i * 0.0001,
            "accuracy": 8.0,
            "captured_at": "2026-12-17T05:10:00.000Z",
        }
        for i in range(count)
    ]


class InspectionSubmitEightPhotosTests(unittest.TestCase):
    def _run_submit(self, photo_count: int, manual_km: float = 125480.0):
        inserted = {}

        class FakeCur:
            def execute(self, query, params=None):
                if "INSERT INTO kiem_tra_dau_ngay" in query:
                    inserted["params"] = params

            def fetchone(self):
                return {
                    "id": 999,
                    "plate_number": "50E-477.23",
                    "check_date": "2026-12-12",
                    "flag_status": "pending",
                    "km_confirmed": manual_km,
                    "km_ocr": manual_km,
                    "photo_gps": json.loads(inserted["params"][-1]),
                }

            def close(self):
                pass

        class FakeConn:
            def cursor(self):
                return FakeCur()

            def commit(self):
                pass

            def rollback(self):
                pass

            def close(self):
                pass

        insp = backend_main.InspectionSubmit(
            check_date="2026-12-12",
            plate_number="50E-477.23",
            img_front_underbody="/uploads/step_1.jpg",
            img_rear_underbody="/uploads/step_2.jpg",
            img_left_side="/uploads/step_3.jpg",
            img_right_side="/uploads/step_4.jpg",
            img_dashboard=f"/uploads/step_{photo_count}.jpg",
            gps_lat=10.75,
            gps_lng=106.75,
            gps_accuracy=8.0,
            device_id="DEV-ANDROID-DRIVER",
            km_ocr=manual_km,
            km_confirmed=manual_km,
            photo_gps=_make_photo_gps(photo_count),
        )

        with (
            patch.object(backend_main, "get_db", return_value=FakeConn()),
            patch.object(backend_main, "resolve_or_run_verified_taplo_odo", return_value={}),
            patch.object(backend_main, "_record_vehicle_odo_history"),
            patch.object(backend_main, "_emit_event"),
            patch.object(backend_main, "_fill_inspection_taplo_ocr_background"),
        ):
            created = backend_main.submit_inspection(
                insp,
                current_user={"id": 22, "username": "taixe_test", "full_name": "Tài xế Test"},
            )
        return created, inserted

    def test_submit_8_photos_manual_km_succeeds(self):
        created, inserted = self._run_submit(photo_count=8, manual_km=125480.0)
        self.assertEqual(created["id"], 999)
        self.assertEqual(len(created["photo_gps"]), 8)
        self.assertEqual(created["km_confirmed"], 125480.0)
        self.assertEqual(len(json.loads(inserted["params"][-1])), 8)

    def test_submit_5_photos_legacy_still_succeeds(self):
        created, _ = self._run_submit(photo_count=5, manual_km=98000.0)
        self.assertEqual(len(created["photo_gps"]), 5)

    def test_submit_invalid_photo_count_returns_400(self):
        with self.assertRaises(HTTPException) as ctx:
            self._run_submit(photo_count=3, manual_km=125480.0)
        self.assertEqual(ctx.exception.status_code, 400)
        self.assertIn("5 hoặc 8 ảnh", str(ctx.exception.detail))


if __name__ == "__main__":
    unittest.main()
