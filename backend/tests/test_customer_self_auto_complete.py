import sys
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

BACKEND_DIR = Path(__file__).resolve().parents[1]
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

import main as backend_main


class _FakeCreateOrderCursor:
    def __init__(self):
        self.last_sql = None
        self.last_params = None
        self._one = None

    def execute(self, sql, params=None):
        s = " ".join(sql.split()).lower()
        self.last_sql = s
        self.last_params = params or ()
        if s.startswith("insert into orders"):
            self._one = {
                "id": 999,
                "order_code": self.last_params[0],
                "customer_code": self.last_params[1],
                "factory_code": self.last_params[2],
                "product_id": self.last_params[3],
                "product_detail": self.last_params[4],
                "transport_type": self.last_params[5],
                "carrier_name": self.last_params[6],
                "customer_group_id": self.last_params[7],
                "pickup_address": self.last_params[8],
                "pickup_lat": self.last_params[9],
                "pickup_lng": self.last_params[10],
                "delivery_address": self.last_params[11],
                "delivery_lat": self.last_params[12],
                "delivery_lng": self.last_params[13],
                "pickup_radius_m": self.last_params[14],
                "delivery_radius_m": self.last_params[15],
                "assigned_vehicle_plate": self.last_params[16],
                "assigned_driver_id": self.last_params[17],
                "cargo_weight_tons": self.last_params[18],
                "status": self.last_params[19],
            }
        else:
            self._one = None

    def fetchone(self):
        return self._one

    def close(self):
        pass


class CreateOrderCustomerSelfAutoCompleteTests(unittest.TestCase):
    def _run_create(self, transport_type):
        cur = _FakeCreateOrderCursor()
        conn = MagicMock()
        conn.cursor.return_value = cur
        payload = backend_main.OrderCreate(
            order_code="ORD-TEST-01",
            customer_code="KH_A",
            factory_code="NM_A",
            product_id=1,
            transport_type=transport_type,
            pickup_address="Nhà máy A",
            delivery_address="Trạm A",
            assigned_vehicle_plate="50H-999.99",
            cargo_weight_tons=30.0,
        )
        dispatcher = {"username": "dieuphoi", "roles": ["dispatcher"]}
        with patch.object(backend_main, "get_db", return_value=conn), \
             patch.object(backend_main, "_find_vehicle", return_value=None), \
             patch.object(backend_main, "_vehicle_driver_id", return_value=None), \
             patch.object(backend_main, "_vehicle_is_resting", return_value=False), \
             patch.object(backend_main, "_lookup_customer_zalo_info", return_value={}):
            res = backend_main.create_order(payload, current_user=dispatcher)
        conn.commit.assert_called_once()
        return res, cur

    def test_customer_self_creates_as_completed(self):
        for raw_type in ("CUSTOMER_SELF", " customer_self "):
            with self.subTest(raw_type=raw_type):
                res, cur = self._run_create(raw_type)
                self.assertEqual(res["transport_type"], "CUSTOMER_SELF")
                self.assertEqual(res["status"], "completed")
                self.assertEqual(cur.last_params[19], "completed")

    def test_internal_and_rental_keep_assigned_status(self):
        for raw_type in ("INTERNAL", "RENTAL", None):
            with self.subTest(raw_type=raw_type):
                res, cur = self._run_create(raw_type)
                expected = (raw_type or "INTERNAL").upper()
                self.assertEqual(res["transport_type"], expected)
                self.assertEqual(res["status"], "assigned")
                self.assertEqual(cur.last_params[19], "assigned")


if __name__ == "__main__":
    unittest.main()
