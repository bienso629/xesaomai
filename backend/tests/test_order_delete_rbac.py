import sys
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

BACKEND_DIR = Path(__file__).resolve().parents[1]
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

import main as backend_main


def _make_conn(existing_order):
    cur = MagicMock()
    cur.fetchone.return_value = existing_order
    conn = MagicMock()
    conn.cursor.return_value = cur
    return conn, cur


class DeleteOrderRbacTests(unittest.TestCase):
    def test_denies_dispatcher_driver_and_mechanic(self):
        forbidden_users = [
            {"username": "dieuphoi_tan", "roles": ["dispatcher"]},
            {"username": "tx_01", "roles": ["driver"]},
            {"username": "kt_01", "roles": ["mechanic"]},
            {"username": "random_user", "roles": []},
        ]
        for user in forbidden_users:
            with self.subTest(user=user):
                with patch.object(backend_main, "get_db") as get_db_mock:
                    with self.assertRaises(backend_main.HTTPException) as ctx:
                        backend_main.delete_order(101, current_user=user)
                self.assertEqual(ctx.exception.status_code, 403)
                self.assertIn("admin", ctx.exception.detail.lower())
                self.assertIn("quản lý", ctx.exception.detail.lower())
                get_db_mock.assert_not_called()

    def test_allows_admin_and_manager_including_uppercase_roles(self):
        allowed_users = [
            {"username": "admin", "roles": []},
            {"username": "Admin", "roles": []},
            {"username": "user_admin", "roles": ["admin"]},
            {"username": "ql_lam", "roles": ["manager"]},
            {"username": "ql_oanh", "roles": ["MANAGER"]},
            {"username": "ql_kiem_dp", "roles": ["dispatcher", "manager"]},
        ]
        for user in allowed_users:
            with self.subTest(user=user):
                conn, cur = _make_conn({"id": 101, "order_code": "ORD-101", "status": "waiting"})
                with patch.object(backend_main, "get_db", return_value=conn):
                    res = backend_main.delete_order(101, current_user=user)
                self.assertEqual(res["status"], "success")
                self.assertIn("ORD-101", res["message"])
                conn.commit.assert_called_once()
                sqls = [c.args[0] for c in cur.execute.call_args_list]
                self.assertTrue(any("DELETE FROM orders WHERE id = %s" in s for s in sqls))

    def test_rejects_completed_order_and_missing_order_for_manager(self):
        manager = {"username": "ql_lam", "roles": ["manager"]}

        conn_404, _ = _make_conn(None)
        with patch.object(backend_main, "get_db", return_value=conn_404):
            with self.assertRaises(backend_main.HTTPException) as ctx_404:
                backend_main.delete_order(999, current_user=manager)
        self.assertEqual(ctx_404.exception.status_code, 404)

        conn_400, cur_400 = _make_conn({"id": 102, "order_code": "ORD-102", "status": "completed"})
        with patch.object(backend_main, "get_db", return_value=conn_400):
            with self.assertRaises(backend_main.HTTPException) as ctx_400:
                backend_main.delete_order(102, current_user=manager)
        self.assertEqual(ctx_400.exception.status_code, 400)
        self.assertFalse(any("DELETE FROM" in c.args[0] for c in cur_400.execute.call_args_list))


if __name__ == "__main__":
    unittest.main()
