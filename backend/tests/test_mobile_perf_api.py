import os
import sys
import unittest
from unittest.mock import patch

BACKEND_DIR = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
if BACKEND_DIR not in sys.path:
    sys.path.insert(0, BACKEND_DIR)
os.environ.setdefault("UPLOAD_DIR", os.path.join(BACKEND_DIR, "uploads"))

import main as m


class _RecordingCursor:
    def __init__(self, rows=None):
        self.rows = rows if rows is not None else []
        self.executed = []
        self.closed = False

    def execute(self, sql, params=None):
        self.executed.append((sql, params))

    def fetchall(self):
        return list(self.rows)

    def fetchone(self):
        return self.rows[0] if self.rows else None

    def close(self):
        self.closed = True


class _RecordingConn:
    def __init__(self, rows=None):
        self.cur = _RecordingCursor(rows=rows)
        self.closed = False

    def cursor(self):
        return self.cur

    def close(self):
        self.closed = True


class _FakeRawPoolConn:
    def __init__(self, status=None, autocommit=False, closed=0):
        self.status = status
        self.autocommit = autocommit
        self.closed = closed
        self.rollbacks = 0

    def rollback(self):
        self.rollbacks += 1
        self.status = m.pg_extensions.STATUS_READY

    def close(self):
        self.closed = 1


class _FakePool:
    def __init__(self):
        self.returned = []

    def putconn(self, conn, close=False):
        self.returned.append((conn, close))


class MobilePerfApiTests(unittest.TestCase):
    def test_gzip_middleware_uses_level_5(self):
        gzip_mw = [mw for mw in m.app.user_middleware if mw.cls is m.GZipMiddleware]
        self.assertTrue(gzip_mw)
        self.assertEqual(gzip_mw[0].kwargs.get("compresslevel"), 5)

    def test_orders_compact_and_plate_or_driver_filter(self):
        sample_order = {
            "id": 10,
            "order_code": "ORD-10",
            "assigned_vehicle_plate": "50E-477.23",
            "assigned_driver_id": 7,
            "pickup_lat": 10.7,
            "pickup_lng": 106.7,
            "delivery_lat": 10.8,
            "delivery_lng": 106.8,
            "weigh_slip_ocr_json": '{"big": 1}',
            "delivery_slip_ocr_json": '{"big": 2}',
            "weigh_slip_ocr_summary": "summary w",
            "delivery_slip_ocr_summary": "summary d",
        }
        conn = _RecordingConn(rows=[sample_order])
        with patch.object(m, "get_db", return_value=conn):
            compact_rows = m.get_orders(
                plate_number="50e-477.23",
                driver_id=7,
                match_plate_or_driver=True,
                compact=True,
                limit=50,
                current_user={"id": 2, "username": "dp", "roles": ["dispatcher"]},
            )
        sql, params = conn.cur.executed[0]
        self.assertIn("OR o.assigned_driver_id = %s", sql)
        self.assertIn("LIMIT %s", sql)
        self.assertIn("CASE WHEN LOWER(COALESCE(o.status", sql)
        self.assertEqual(params, ("50E47723", 7, 50))
        self.assertEqual(len(compact_rows), 1)
        row = compact_rows[0]
        self.assertIn("photo_geo_check", row)
        for field in m._ORDER_COMPACT_DROP_FIELDS:
            self.assertNotIn(field, row)

    def test_orders_auto_scopes_and_compacts_for_driver_only(self):
        sample_order = {
            "id": 20,
            "order_code": "ORD-20",
            "assigned_vehicle_plate": "50E-477.23",
            "assigned_driver_id": 15,
            "weigh_slip_ocr_json": '{"big": 1}',
            "delivery_slip_ocr_json": '{"big": 2}',
            "weigh_slip_ocr_summary": "w",
            "delivery_slip_ocr_summary": "d",
        }

        class _DriverCursor(_RecordingCursor):
            def execute(self, sql, params=None):
                self.executed.append((sql, params))
                if "FROM vehicles WHERE default_driver_id" in sql:
                    self._next = [{"plate_number": "50E-477.23"}]
                else:
                    self._next = [sample_order]

            def fetchall(self):
                return list(getattr(self, "_next", []))

        class _DriverConn(_RecordingConn):
            def __init__(self):
                self.cur = _DriverCursor()
                self.closed = False

        conn = _DriverConn()
        with patch.object(m, "get_db", return_value=conn):
            rows = m.get_orders(
                plate_number="50H-999.99",  # client cũ/giả gửi biển khác vẫn bị khóa về đúng xe tài xế
                driver_id=999,
                current_user={"id": 15, "username": "tx15", "roles": ["driver"]},
            )
        self.assertEqual(len(conn.cur.executed), 2)
        order_sql, order_params = conn.cur.executed[1]
        self.assertIn("o.assigned_driver_id = %s OR", order_sql)
        self.assertIn("= ANY(%s)", order_sql)
        self.assertEqual(order_params, (15, ["50E47723"]))
        self.assertEqual(len(rows), 1)
        for field in m._ORDER_COMPACT_DROP_FIELDS:
            self.assertNotIn(field, rows[0])

    def test_inspections_auto_scopes_for_driver_only(self):
        class _DriverInspCursor(_RecordingCursor):
            def execute(self, sql, params=None):
                self.executed.append((sql, params))
                if "FROM vehicles WHERE default_driver_id" in sql:
                    self._next = [{"plate_number": "50E-477.23"}]
                else:
                    self._next = [{"id": 5}]

            def fetchall(self):
                return list(getattr(self, "_next", []))

        class _DriverInspConn(_RecordingConn):
            def __init__(self):
                self.cur = _DriverInspCursor()
                self.closed = False

        conn = _DriverInspConn()
        with patch.object(m, "get_db", return_value=conn):
            rows = m.get_inspections(
                date=None,
                plate_number="50H-999.99",
                limit=30,
                current_user={"id": 15, "username": "tx15", "roles": ["driver"]},
            )
        self.assertEqual(len(rows), 1)
        sql, params = conn.cur.executed[1]
        self.assertIn("k.driver_id = %s OR", sql)
        self.assertIn("= ANY(%s)", sql)
        self.assertIn("LIMIT %s", sql)
        self.assertEqual(params, (15, ["50E47723"], 30))

    def test_is_driver_only_user_roles(self):
        self.assertTrue(m._is_driver_only_user({"username": "tx1", "roles": ["driver"]}))
        self.assertFalse(m._is_driver_only_user({"username": "admin", "roles": ["driver"]}))
        self.assertFalse(m._is_driver_only_user({"username": "dp1", "roles": ["driver", "dispatcher"]}))
        self.assertFalse(m._is_driver_only_user({"username": "m1", "roles": ["manager"]}))
        self.assertFalse(m._is_driver_only_user({"username": "gs1", "roles": ["gas_station"]}))
        self.assertFalse(m._is_driver_only_user({"username": "mc1", "roles": ["mechanic"]}))

    def test_orders_default_keeps_ocr_fields_unfiltered(self):
        sample_order = {
            "id": 11,
            "order_code": "ORD-11",
            "weigh_slip_ocr_json": '{"keep": true}',
            "delivery_slip_ocr_json": '{"keep": true}',
            "weigh_slip_ocr_summary": "w",
            "delivery_slip_ocr_summary": "d",
        }
        conn = _RecordingConn(rows=[sample_order])
        with patch.object(m, "get_db", return_value=conn):
            rows = m.get_orders(
                current_user={"id": 1, "username": "admin", "roles": ["admin"]}
            )
        sql, params = conn.cur.executed[0]
        self.assertNotIn("WHERE", sql)
        self.assertNotIn("LIMIT", sql)
        self.assertEqual(params, ())
        self.assertEqual(rows[0]["delivery_slip_ocr_json"], '{"keep": true}')

    def test_inspections_supports_driver_or_plate_and_limit(self):
        conn = _RecordingConn(rows=[{"id": 1}])
        with patch.object(m, "get_db", return_value=conn):
            rows = m.get_inspections(
                date=None,
                plate_number="50E-477.23",
                driver_id=12,
                match_plate_or_driver=True,
                limit=30,
                current_user={"id": 2, "username": "dp", "roles": ["dispatcher"]},
            )
        self.assertEqual(len(rows), 1)
        sql, params = conn.cur.executed[0]
        self.assertIn("(k.plate_number ILIKE %s OR k.driver_id = %s)", sql)
        self.assertIn("LIMIT %s", sql)
        self.assertEqual(params, ("%50E-477.23%", 12, 30))

    def test_get_vehicles_dispatches_sync_in_background(self):
        conn = _RecordingConn(rows=[{"plate_number": "50E-477.23"}])
        with patch.object(m, "get_db", return_value=conn), \
             patch.object(m, "_dispatch_fleet_sync_background") as mock_bg, \
             patch.object(m, "sync_fleet_vehicles") as mock_sync:
            rows = m.get_vehicles(
                include_inactive=True,
                current_user={"id": 1, "username": "admin", "roles": ["admin"]},
            )
        self.assertEqual(len(rows), 1)
        mock_bg.assert_called_once_with()
        mock_sync.assert_not_called()

    def test_pooled_connection_returns_cleanly_and_is_idempotent(self):
        pool_obj = _FakePool()
        raw = _FakeRawPoolConn(status=m.pg_extensions.STATUS_IN_TRANSACTION, autocommit=True)
        wrapped = m._PooledConnection(pool_obj, raw)
        wrapped.close()
        wrapped.close()
        self.assertEqual(raw.rollbacks, 1)
        self.assertFalse(raw.autocommit)
        self.assertEqual(len(pool_obj.returned), 1)
        self.assertEqual(pool_obj.returned[0], (raw, False))
        self.assertEqual(wrapped.closed, 1)


if __name__ == "__main__":
    unittest.main()
