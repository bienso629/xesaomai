import sys
import unittest
from datetime import date, timedelta
from pathlib import Path
from unittest.mock import MagicMock, patch

BACKEND_DIR = Path(__file__).resolve().parents[1]
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

import main as backend_main


def _make_conn():
    conn = MagicMock()
    cur = MagicMock()
    conn.cursor.return_value = cur
    return conn, cur


class RestRequestSchedulerTests(unittest.TestCase):
    """Báo nghỉ không tự đổi trạng thái xe (Admin/Quản lý tự chọn); scheduler chỉ đóng yêu cầu hết hạn."""

    def test_approve_future_rest_does_not_touch_vehicle(self):
        """Duyệt nghỉ bắt đầu trong tương lai -> KHÔNG đổi trạng thái xe."""
        conn, cur = _make_conn()
        rest_req = {
            "id": 6,
            "plate_number": "50E-151.64",
            "driver_id": 10,
            "status": "pending",
            "rest_start_date": date.today() + timedelta(days=1),
            "return_work_date": date.today() + timedelta(days=2),
            "driver_username": "taixe_test",
            "driver_name": "Tài xế Test",
        }
        cur.fetchone.side_effect = [rest_req, None]  # (1) rest_request, (2) users
        cur.fetchall.return_value = [dict(rest_req, status="approved")]

        body = backend_main.RestRequestReview(action="approve", note="")
        user = {"id": 99, "roles": ["dispatcher"], "full_name": "Điều phối Test"}
        with patch.object(backend_main, "get_db", return_value=conn), \
             patch.object(backend_main, "log_driver_activity"), \
             patch.object(backend_main, "_emit_event") as emit_mock:
            result = backend_main.review_rest_request(6, body, user)

        self.assertEqual(result["status"], "approved")
        sqls = [c.args[0] for c in cur.execute.call_args_list if c.args]
        self.assertFalse(any("UPDATE vehicles" in s for s in sqls))
        self.assertEqual(len([s for s in sqls if "SET status = 'approved'" in s]), 1)
        self.assertFalse(
            any(c.args and c.args[0] == "vehicle_status_updated" for c in emit_mock.call_args_list)
        )

    def test_approve_rest_started_today_does_not_touch_vehicle(self):
        """Duyệt khi ngày nghỉ đã bắt đầu -> vẫn KHÔNG tự đổi trạng thái xe để Admin tự chọn."""
        conn, cur = _make_conn()
        rest_req = {
            "id": 7,
            "plate_number": "50E-477.23",
            "driver_id": 11,
            "status": "pending",
            "rest_start_date": date.today(),
            "return_work_date": date.today() + timedelta(days=1),
            "driver_username": "taixe_test",
            "driver_name": "Tài xế Test",
        }
        cur.fetchone.side_effect = [rest_req, None]  # (1) rest_request, (2) users
        cur.fetchall.return_value = [dict(rest_req, status="approved")]

        body = backend_main.RestRequestReview(action="approve", note="")
        user = {"id": 99, "roles": ["dispatcher"], "full_name": "Điều phối Test"}
        with patch.object(backend_main, "get_db", return_value=conn), \
             patch.object(backend_main, "log_driver_activity"), \
             patch.object(backend_main, "_emit_event") as emit_mock:
            result = backend_main.review_rest_request(7, body, user)

        self.assertEqual(result["status"], "approved")
        sqls = [c.args[0] for c in cur.execute.call_args_list if c.args]
        self.assertFalse(any("UPDATE vehicles" in s for s in sqls))
        self.assertFalse(
            any(c.args and c.args[0] == "vehicle_status_updated" for c in emit_mock.call_args_list)
        )

    def test_scheduler_tick_closes_expired_without_changing_vehicle(self):
        """Nhịp định thời: KHÔNG đổi trạng thái xe, chỉ đóng yêu cầu nghỉ đã hết hạn thành completed."""
        conn, cur = _make_conn()
        today = date.today()
        cur.fetchall.return_value = [
            {
                "plate_number": "50E-329.52",
                "return_work_date": today - timedelta(days=1),
                "driver_id": 12,
            }
        ]

        with patch.object(backend_main, "_emit_event") as emit_mock:
            result = backend_main._rest_request_scheduler_tick(conn)

        self.assertEqual(result["activated"], [])
        self.assertEqual(result["completed"], ["50E-329.52"])
        sqls = [c.args[0] for c in cur.execute.call_args_list if c.args]
        self.assertFalse(any("UPDATE vehicles" in s for s in sqls))
        self.assertTrue(any("SET status = 'completed'" in s for s in sqls))
        self.assertFalse(
            any(c.args and c.args[0] == "vehicle_status_updated" for c in emit_mock.call_args_list)
        )
        conn.commit.assert_called()

    def test_scheduler_tick_noop_when_nothing_due(self):
        conn, cur = _make_conn()
        cur.fetchall.return_value = []
        with patch.object(backend_main, "_emit_event"):
            result = backend_main._rest_request_scheduler_tick(conn)
        self.assertEqual(result, {"activated": [], "completed": []})
        sqls = [c.args[0] for c in cur.execute.call_args_list if c.args]
        self.assertFalse(any("UPDATE vehicles" in s for s in sqls))
        conn.commit.assert_called()

    def test_scheduler_never_updates_vehicles(self):
        """Dù có dữ liệu yêu cầu đến ngày nghỉ hay hết hạn, scheduler không bao giờ UPDATE vehicles."""
        conn, cur = _make_conn()
        today = date.today()
        cur.fetchall.return_value = [
            {
                "plate_number": "50H-919.49",
                "return_work_date": today,
                "driver_id": 19,
            }
        ]
        with patch.object(backend_main, "_emit_event") as emit_mock:
            result = backend_main._rest_request_scheduler_tick(conn)
        self.assertEqual(result["activated"], [])
        self.assertEqual(result["completed"], ["50H-919.49"])
        sqls = [c.args[0] for c in cur.execute.call_args_list if c.args]
        self.assertFalse(any("UPDATE vehicles" in s for s in sqls))
        self.assertFalse(
            any(c.args and c.args[0] == "vehicle_status_updated" for c in emit_mock.call_args_list)
        )


if __name__ == "__main__":
    unittest.main()


class CancelApprovedRestRequestTests(unittest.TestCase):
    """Hủy yêu cầu Báo nghỉ: pending luôn được; approved chỉ được khi chưa đến ngày nghỉ."""

    def _run_cancel(self, rest_req):
        conn, cur = _make_conn()
        cur.fetchone.side_effect = [rest_req, None]  # (1) rest_request, (2) users
        cur.fetchall.return_value = [dict(rest_req, status="cancelled")]
        user = {"id": 10, "roles": ["driver"], "full_name": "Tài xế Test"}
        with patch.object(backend_main, "get_db", return_value=conn), \
             patch.object(backend_main, "log_driver_activity"), \
             patch.object(backend_main, "_emit_event"):
            return backend_main.cancel_rest_request(6, user)

    def test_cancel_pending_ok(self):
        rr = {
            "id": 6, "plate_number": "50E-151.64", "driver_id": 10,
            "status": "pending",
            "rest_start_date": date.today() + timedelta(days=1),
            "return_work_date": date.today() + timedelta(days=2),
            "driver_username": "taixe_test", "driver_name": "Tài xế Test",
        }
        result = self._run_cancel(rr)
        self.assertEqual(result["status"], "cancelled")

    def test_cancel_approved_not_started_ok(self):
        rr = {
            "id": 6, "plate_number": "50E-151.64", "driver_id": 10,
            "status": "approved",
            "rest_start_date": date.today() + timedelta(days=1),
            "return_work_date": date.today() + timedelta(days=2),
            "driver_username": "taixe_test", "driver_name": "Tài xế Test",
        }
        result = self._run_cancel(rr)
        self.assertEqual(result["status"], "cancelled")

    def test_cancel_approved_active_blocked(self):
        rr = {
            "id": 6, "plate_number": "50E-151.64", "driver_id": 10,
            "status": "approved",
            "rest_start_date": date.today(),
            "return_work_date": date.today() + timedelta(days=1),
            "driver_username": "taixe_test", "driver_name": "Tài xế Test",
        }
        from fastapi import HTTPException
        with self.assertRaises(HTTPException):
            self._run_cancel(rr)

    def test_cancel_completed_blocked(self):
        rr = {
            "id": 6, "plate_number": "50E-151.64", "driver_id": 10,
            "status": "completed",
            "rest_start_date": date.today() - timedelta(days=2),
            "return_work_date": date.today() - timedelta(days=1),
            "driver_username": "taixe_test", "driver_name": "Tài xế Test",
        }
        from fastapi import HTTPException
        with self.assertRaises(HTTPException):
            self._run_cancel(rr)
