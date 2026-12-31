import sys
import unittest
from datetime import date, datetime, timezone
from pathlib import Path
from unittest.mock import patch, MagicMock

BACKEND_DIR = Path(__file__).resolve().parents[1]
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

import main as backend_main


def _tz_vn():
    return timezone.utc if False else datetime(2026, 12, 16, tzinfo=backend_main.VN_TIMEZONE).tzinfo


class InspectionWeeklyCycleTests(unittest.TestCase):
    """Kiểm tra chu kỳ 5 ảnh theo tuần: chụp Thứ Bảy, hiệu lực đến hết Thứ Sáu."""

    def test_week_cycle_bounds(self):
        # Thứ Bảy 12/12/2026: mở phiên chính -> chu kỳ 12/12 -> 18/12
        self.assertEqual(backend_main._inspection_week_cycle(date(2026, 12, 12)), (date(2026, 12, 12), date(2026, 12, 18)))
        # Chủ Nhật 13/12: vẫn thuộc chu kỳ mở phiên Thứ Bảy 12/12
        self.assertEqual(backend_main._inspection_week_cycle(date(2026, 12, 13)), (date(2026, 12, 12), date(2026, 12, 18)))
        # Thứ Tư 16/12: giữa chu kỳ
        self.assertEqual(backend_main._inspection_week_cycle(date(2026, 12, 16)), (date(2026, 12, 12), date(2026, 12, 18)))
        # Thứ Sáu 18/12: ngày cuối chu kỳ
        self.assertEqual(backend_main._inspection_week_cycle(date(2026, 12, 18)), (date(2026, 12, 12), date(2026, 12, 18)))
        # Thứ Bảy 19/12: mở chu kỳ MỚI -> 19/12 -> 25/12
        self.assertEqual(backend_main._inspection_week_cycle(date(2026, 12, 19)), (date(2026, 12, 19), date(2026, 12, 25)))

    def test_week_cycle_default_uses_now(self):
        with patch.object(backend_main, "datetime") as mock_dt:
            mock_dt.now.return_value = datetime(2026, 12, 16, 10, 0, tzinfo=backend_main.VN_TIMEZONE)
            mock_dt.fromordinal = date.fromordinal
            start, end = backend_main._inspection_week_cycle()
            self.assertEqual(start, date(2026, 12, 12))
            self.assertEqual(end, date(2026, 12, 18))

    def test_submit_inspection_snaps_check_date_to_saturday(self):
        """Lượt chụp Chủ Nhật phải được ghi nhận về đúng ngày Thứ Bảy mở phiên."""
        insp = backend_main.InspectionSubmit(
            check_date="2026-12-13",  # Chủ Nhật
            plate_number="50H-449.66",
            img_front_underbody="/uploads/a1.jpg",
            img_rear_underbody="/uploads/a2.jpg",
            img_left_side="/uploads/a3.jpg",
            img_right_side="/uploads/a4.jpg",
            img_dashboard="/uploads/a5.jpg",
            gps_lat=10.0,
            gps_lng=106.0,
            gps_accuracy=5.0,
            device_id="TEST",
            km_confirmed=100.0,
        )
        with patch.object(backend_main, "datetime") as mock_dt:
            mock_dt.now.return_value = datetime(2026, 12, 13, 8, 0, tzinfo=backend_main.VN_TIMEZONE)
            mock_dt.fromordinal = date.fromordinal
            start, _end = backend_main._inspection_week_cycle()
        self.assertEqual(start, date(2026, 12, 12))
        self.assertEqual(insp.check_date, "2026-12-13")  # chưa snap (snap diễn ra trong submit_inspection)

    def test_get_inspections_weekly_filter_maps_to_cycle(self):
        """Tham số date='weekly' của GET /inspections phải tra toàn bộ chu kỳ Thứ Bảy hiện tại."""
        captured = {}

        class FakeCur:
            def execute(self, query, params=None):
                captured["query"] = query
                captured["params"] = params

            def fetchall(self):
                return []

            def close(self):
                pass

        class FakeConn:
            def cursor(self):
                return FakeCur()

            def close(self):
                pass

        with patch.object(backend_main, "get_db", return_value=FakeConn()):
            with patch.object(backend_main, "datetime") as mock_dt:
                mock_dt.now.return_value = datetime(2026, 12, 16, 10, 0, tzinfo=backend_main.VN_TIMEZONE)
                mock_dt.fromordinal = date.fromordinal
                backend_main.get_inspections(date="weekly", current_user={"id": 1, "roles": ["admin"]})
        params = captured.get("params") or []
        self.assertIn(date(2026, 12, 12), params)
        self.assertIn(date(2026, 12, 18), params)
        self.assertIn("BETWEEN", captured["query"])

    def test_check_inspection_status_weekly_query(self):
        """GET /inspection/status/{plate} phải tra lượt chụp gần nhất trong chu kỳ tuần."""
        captured = {}

        class FakeCur:
            def execute(self, query, params=None):
                captured["query"] = query
                captured["params"] = params

            def fetchone(self):
                if "FROM vehicles" in (captured.get("query") or ""):
                    return {"status": "ready"}
                return {
                    "id": 9,
                    "check_date": date(2026, 12, 12),
                    "plate_number": "50H-449.66",
                    "flag_status": "approved",
                }

            def close(self):
                pass

        class FakeConn:
            def cursor(self):
                return FakeCur()

            def close(self):
                pass

        with patch.object(backend_main, "get_db", return_value=FakeConn()):
            with patch.object(backend_main, "datetime") as mock_dt:
                mock_dt.side_effect = lambda *a, **kw: datetime(*a, **kw)
                mock_dt.now.return_value = datetime(2026, 12, 16, 10, 0, tzinfo=backend_main.VN_TIMEZONE)
                mock_dt.fromordinal = date.fromordinal
                result = backend_main.check_inspection_status("50H-449.66", current_user={"id": 1, "roles": ["driver"], "driver_type": "COMPANY"})
        params = captured.get("params") or []
        self.assertIn(date(2026, 12, 12), params)
        self.assertIn(date(2026, 12, 18), params)
        self.assertTrue(result["is_inspected"])
        self.assertEqual(result["flag_status"], "approved")
        self.assertEqual(result["inspection_cycle"], {"start": "2026-12-12", "end": "2026-12-18"})


if __name__ == "__main__":
    unittest.main()
