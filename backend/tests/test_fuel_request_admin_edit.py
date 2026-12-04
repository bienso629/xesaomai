import os
import sys
import unittest
from unittest.mock import MagicMock, patch

BACKEND_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if BACKEND_DIR not in sys.path:
    sys.path.insert(0, BACKEND_DIR)

import main as backend_main


class FuelRequestAdminEditTests(unittest.TestCase):
    def test_require_admin_allows_only_admin_and_rejects_others(self):
        admin_by_user = {"id": 1, "username": "admin", "roles": []}
        admin_by_role = {"id": 2, "username": "duy_it", "roles": ["ADMIN"]}
        self.assertEqual(backend_main.require_admin(admin_by_user), admin_by_user)
        self.assertEqual(backend_main.require_admin(admin_by_role), admin_by_role)

        for role in ("manager", "dispatcher", "driver", "mechanic"):
            non_admin = {"id": 10, "username": f"user_{role}", "roles": [role]}
            with self.assertRaises(backend_main.HTTPException) as ctx:
                backend_main.require_admin(non_admin)
            self.assertEqual(ctx.exception.status_code, 403)
            self.assertIn("admin", ctx.exception.detail.lower())

    def test_admin_update_fuel_request_updates_fields_clears_anomaly_and_syncs_odo(self):
        existing = {
            "id": 10,
            "plate_number": "50E-477.23",
            "gas_station_id": 1,
            "gas_station_name": "CH_Xăng Dầu 17",
            "before_odo_km": 123456.0,
            "after_odo_km": 123789.0,
            "liters_filled": 0.0,
            "status": "completed",
            "request_note": "",
            "approved_note": "",
            "completion_note": "",
            "ai_anomaly_flag": True,
            "ai_anomaly_note": "Lệch ODO",
            "approved_at": "2026-11-20T07:50:00+00:00",
            "completed_at": "2026-11-20T08:15:00+00:00",
        }
        updated_row = {
            **existing,
            "gas_station_id": 2,
            "gas_station_name": "CH_Xăng Dầu 18",
            "before_odo_km": 123450.0,
            "after_odo_km": 123790.0,
            "liters_filled": 185.5,
            "ai_anomaly_flag": False,
            "ai_anomaly_note": None,
        }

        cur = MagicMock()
        cur.fetchone.side_effect = [
            existing,
            {"id": 2, "name": "CH_Xăng Dầu 18"},
        ]
        conn = MagicMock()
        conn.cursor.return_value = cur

        admin_user = {
            "id": 1,
            "username": "admin",
            "full_name": "Quản trị viên",
            "roles": ["admin"],
        }
        body = backend_main.FuelRequestAdminUpdate(
            gas_station_id=2,
            before_odo_km=123450.0,
            after_odo_km=123790.0,
            liters_filled=185.5,
            clear_ai_anomaly=True,
            completion_note="Đã đối chiếu lại phiếu nhận dầu",
            edit_reason="Sửa lại số lít bị thiếu 0.0 -> 185.5 lít",
        )

        with patch.object(backend_main, "get_db", return_value=conn), \
             patch.object(backend_main, "_fetch_fuel_requests", return_value=[updated_row]), \
             patch.object(backend_main, "_emit_event") as emit_mock, \
             patch.object(backend_main, "log_driver_activity") as log_mock:
            res = backend_main.admin_update_fuel_request(10, body, current_user=admin_user)

        self.assertEqual(res["liters_filled"], 185.5)
        self.assertEqual(res["gas_station_name"], "CH_Xăng Dầu 18")
        self.assertFalse(res["ai_anomaly_flag"])
        conn.commit.assert_called_once()
        emit_mock.assert_called_once_with("fuel_request_updated", updated_row)
        log_mock.assert_called_once()
        self.assertEqual(log_mock.call_args.kwargs["action"], "ADMIN_SUA_DO_DAU")
        self.assertIn("185.5", log_mock.call_args.kwargs["action_detail"])

        executed_sqls = [c.args[0] for c in cur.execute.call_args_list]
        self.assertTrue(any("UPDATE fuel_requests SET" in s for s in executed_sqls))
        self.assertTrue(any("ai_anomaly_flag = FALSE" in s for s in executed_sqls))
        self.assertTrue(any("UPDATE vehicle_odo_history" in s and "fuel_before" in s for s in executed_sqls))
        self.assertTrue(any("UPDATE vehicle_odo_history" in s and "fuel_after" in s for s in executed_sqls))

    def test_admin_update_fuel_request_validations(self):
        existing = {
            "id": 11,
            "plate_number": "50E-477.23",
            "before_odo_km": 123500.0,
            "after_odo_km": 123700.0,
            "liters_filled": 100.0,
            "status": "completed",
        }
        admin_user = {"id": 1, "username": "admin", "roles": ["admin"]}

        # 1. ODO sau nhỏ hơn ODO trước -> HTTP 400
        cur1 = MagicMock()
        cur1.fetchone.return_value = existing
        conn1 = MagicMock()
        conn1.cursor.return_value = cur1
        with patch.object(backend_main, "get_db", return_value=conn1):
            with self.assertRaises(backend_main.HTTPException) as ctx:
                backend_main.admin_update_fuel_request(
                    11,
                    backend_main.FuelRequestAdminUpdate(after_odo_km=123000.0),
                    current_user=admin_user,
                )
            self.assertEqual(ctx.exception.status_code, 400)
            self.assertIn("không thể nhỏ hơn", ctx.exception.detail)

        # 2. Số lít âm -> HTTP 400
        cur2 = MagicMock()
        cur2.fetchone.return_value = existing
        conn2 = MagicMock()
        conn2.cursor.return_value = cur2
        with patch.object(backend_main, "get_db", return_value=conn2):
            with self.assertRaises(backend_main.HTTPException) as ctx:
                backend_main.admin_update_fuel_request(
                    11,
                    backend_main.FuelRequestAdminUpdate(liters_filled=-5.0),
                    current_user=admin_user,
                )
            self.assertEqual(ctx.exception.status_code, 400)

        # 3. Trạng thái không hợp lệ -> HTTP 400
        cur3 = MagicMock()
        cur3.fetchone.return_value = existing
        conn3 = MagicMock()
        conn3.cursor.return_value = cur3
        with patch.object(backend_main, "get_db", return_value=conn3):
            with self.assertRaises(backend_main.HTTPException) as ctx:
                backend_main.admin_update_fuel_request(
                    11,
                    backend_main.FuelRequestAdminUpdate(status="invalid_st"),
                    current_user=admin_user,
                )
            self.assertEqual(ctx.exception.status_code, 400)

        # 4. Không tìm thấy bản ghi -> HTTP 404
        cur4 = MagicMock()
        cur4.fetchone.return_value = None
        conn4 = MagicMock()
        conn4.cursor.return_value = cur4
        with patch.object(backend_main, "get_db", return_value=conn4):
            with self.assertRaises(backend_main.HTTPException) as ctx:
                backend_main.admin_update_fuel_request(
                    9999,
                    backend_main.FuelRequestAdminUpdate(liters_filled=50.0),
                    current_user=admin_user,
                )
            self.assertEqual(ctx.exception.status_code, 404)


if __name__ == "__main__":
    unittest.main()
