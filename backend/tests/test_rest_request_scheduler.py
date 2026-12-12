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
    """Bộ định thời Báo nghỉ: bật 'inactive' đúng ngày bắt đầu nghỉ, trả 'ready' khi đến ngày làm việc lại."""

    def test_approve_future_rest_does_not_touch_vehicle(self):
        """Duyệt nghỉ bắt đầu trong tương lai -> KHÔNG đổi trạng thái xe."""
        conn, cur = _make_conn()
        # fetchone lần 1: rest_requests theo id; lần 2: vehicles.status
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
        veh = {"status": "ready"}
        cur.fetchone.side_effect = [rest_req, None, veh]  # (1) rest_request, (2) users, (3) vehicles
        # fetchall sau UPDATE (kết quả review): trả bản ghi đã duyệt
        cur.fetchall.return_value = [dict(rest_req, status="approved")]

        body = backend_main.RestRequestReview(action="approve", note="")
        user = {"id": 99, "roles": ["dispatcher"], "full_name": "Điều phối Test"}
        with patch.object(backend_main, "get_db", return_value=conn), \
             patch.object(backend_main, "log_driver_activity"), \
             patch.object(backend_main, "_emit_event"):
            result = backend_main.review_rest_request(6, body, user)

        self.assertEqual(result["status"], "approved")
        sqls = [c.args[0] for c in cur.execute.call_args_list if c.args]
        update_vehicles = [
            s for s in sqls
            if "UPDATE vehicles" in s and "vehicle_status_updated" in s
        ]
        # Không có lệnh UPDATE vehicles nào khi ngày nghỉ chưa bắt đầu
        self.assertEqual(len(update_vehicles), 0)
        # Yêu cầu vẫn được đánh dấu approved
        approved_updates = [s for s in sqls if "SET status = 'approved'" in s]
        self.assertEqual(len(approved_updates), 1)

    def test_approve_rest_started_today_activates_immediately(self):
        """Duyệt khi ngày nghỉ đã bắt đầu (trong ngày nghỉ) -> bật 'inactive' ngay."""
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
        veh = {"status": "ready"}
        cur.fetchone.side_effect = [rest_req, None, veh]  # (1) rest_request, (2) users, (3) vehicles
        cur.fetchall.return_value = [dict(rest_req, status="approved")]

        body = backend_main.RestRequestReview(action="approve", note="")
        user = {"id": 99, "roles": ["dispatcher"], "full_name": "Điều phối Test"}
        with patch.object(backend_main, "get_db", return_value=conn), \
             patch.object(backend_main, "log_driver_activity"), \
             patch.object(backend_main, "_emit_event"):
            backend_main.review_rest_request(7, body, user)

        sqls = [c.args[0] for c in cur.execute.call_args_list if c.args]
        activate_updates = [
            s for s in sqls
            if "UPDATE vehicles" in s and "vehicle_status_updated" in s
        ]
        self.assertEqual(len(activate_updates), 1)

    def test_scheduler_tick_activates_and_completes(self):
        """Nhịp định thời: bật xe 'ready' đủ điều kiện nghỉ; đóng yêu cầu khi đến ngày làm việc lại."""
        conn, cur = _make_conn()
        today = date.today()
        # Gọi lần 1: danh sách yêu cầu approved đã đến ngày nghỉ (xe đang ready)
        # Gọi lần 2: danh sách yêu cầu approved đã qua nghỉ (xe inactive do hệ thống)
        cur.fetchall.side_effect = [
            [
                {
                    "plate_number": "50E-151.64",
                    "rest_start_date": today,
                    "return_work_date": today + timedelta(days=1),
                    "driver_id": 10,
                    "vehicle_status": "ready",
                }
            ],
            [
                {
                    "plate_number": "50E-329.52",
                    "return_work_date": today - timedelta(days=1),
                    "driver_id": 12,
                    "vehicle_status": "inactive",
                    "vehicle_status_updated": "2026-12-01 08:00:00+07",
                }
            ],
        ]

        with patch.object(backend_main, "_emit_event"):
            result = backend_main._rest_request_scheduler_tick(conn)

        self.assertEqual(result["activated"], ["50E-151.64"])
        self.assertEqual(result["completed"], ["50E-329.52"])
        sqls = [c.args[0] for c in cur.execute.call_args_list if c.args]
        # Đã chuyển inactive cho xe đủ điều kiện
        self.assertTrue(
            any(
                "SET status = %s" in s and "WHERE plate_number = %s AND status = %s" in s
                for s in sqls
            )
        )
        # Đã đóng yêu cầu nghỉ hết hạn thành completed
        self.assertTrue(any("SET status = 'completed'" in s for s in sqls))
        # Đã trả xe về ready và xóa dấu vết vehicle_status_updated
        self.assertTrue(
            any("vehicle_status_updated = NULL" in s for s in sqls)
        )
        conn.commit.assert_called()

    def test_scheduler_tick_noop_when_nothing_due(self):
        conn, cur = _make_conn()
        cur.fetchall.side_effect = [[], []]
        with patch.object(backend_main, "_emit_event"):
            result = backend_main._rest_request_scheduler_tick(conn)
        self.assertEqual(result, {"activated": [], "completed": []})
        conn.commit.assert_called()

    def test_scheduler_skips_non_ready_vehicles(self):
        """Xe đã ở trạng thái khác (inactive/maintenance/stopped) thì không đụng đến."""
        conn, cur = _make_conn()
        today = date.today()
        cur.fetchall.side_effect = [
            [
                {
                    "plate_number": "51H-665.69",
                    "rest_start_date": today,
                    "return_work_date": today + timedelta(days=2),
                    "driver_id": None,
                    "vehicle_status": "maintenance",
                }
            ],
            [],
        ]
        with patch.object(backend_main, "_emit_event"):
            result = backend_main._rest_request_scheduler_tick(conn)
        self.assertEqual(result["activated"], [])
        self.assertEqual(result["completed"], [])
        sqls = [c.args[0] for c in cur.execute.call_args_list if c.args]
        self.assertFalse(any("UPDATE vehicles" in s for s in sqls))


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
