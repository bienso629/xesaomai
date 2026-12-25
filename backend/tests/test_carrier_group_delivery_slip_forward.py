"""Kiểm thử cơ chế theo dõi nhóm Zalo OA đơn vị vận chuyển (xe thuê ngoài):
bóc tách phiếu giao Bước 4, cập nhật đơn hàng và chuyển tiếp sang nhóm Zalo OA khách hàng.
"""

from __future__ import annotations

import os
import sys
import unittest
from unittest.mock import MagicMock, patch

sys.path.insert(0, os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
import main  # noqa: E402


class _FakeCursor:
    def __init__(self, db: "_FakeDb"):
        self.db = db
        self._rows = []
        self.rowcount = 0

    def execute(self, sql, params=None):
        q = " ".join(str(sql).split())
        self.db.queries.append((q, params))
        self._rows = []
        self.rowcount = 0

        if "FROM zalo_oa_group_messages m" in q:
            msg_id = params[0]
            row = self.db.messages.get(msg_id)
            self._rows = [dict(row)] if row else []
            return

        if "FROM carrier_zalo_groups cz" in q:
            gid = params[0]
            names = self.db.carrier_groups.get(gid, [])
            self._rows = [{"name": n} for n in names]
            return

        if "FROM orders o" in q and "LEFT JOIN customers c" in q:
            # Ưu tiên 2: tìm các đơn mở theo khoảng ngày
            self._rows = [
                dict(o)
                for o in self.db.orders.values()
                if o.get("status") not in ("completed", "delivered", "cancelled")
            ]
            return

        if "FROM orders o" in q and "LEFT JOIN products p" in q:
            oid = params[0]
            row = self.db.orders.get(oid)
            self._rows = [dict(row)] if row else []
            return

        if q.startswith("SELECT * FROM orders"):
            self._rows = []
            return

        if "FROM customers" in q and "WHERE is_active = TRUE" in q:
            code = str(params[0] or "").strip().lower()
            for c in self.db.customers:
                if c.get("code", "").lower() == code or c.get("name", "").lower() == code:
                    self._rows = [dict(c)]
                    return
            return

        if q.startswith("SELECT name FROM zalo_oa_chat_groups"):
            gid = params[0]
            if gid in self.db.group_names:
                self._rows = [{"name": self.db.group_names[gid]}]
            return

        if q.startswith("UPDATE zalo_oa_group_messages"):
            msg_id = params[-1]
            if msg_id in self.db.messages:
                self.db.messages[msg_id]["slip_check_status"] = params[0]
                self.db.messages[msg_id]["slip_check_order_id"] = params[1]
                self.db.messages[msg_id]["slip_check_order_code"] = params[2]
                self.db.messages[msg_id]["slip_check_summary"] = params[3]
                self.rowcount = 1
            return

        if q.startswith("UPDATE orders SET"):
            oid = params[-1]
            if oid in self.db.orders:
                if "status = %s" in q or "status = 'completed'" in q:
                    self.db.orders[oid]["status"] = "completed"
                if "delivery_slip_zalo_status" in q:
                    self.db.orders[oid]["delivery_slip_zalo_status"] = params[0]
                self.rowcount = 1
            return

    def fetchone(self):
        return self._rows[0] if self._rows else None

    def fetchall(self):
        return list(self._rows)

    def close(self):
        pass


class _FakeConn:
    def __init__(self, db: "_FakeDb"):
        self.db = db

    def cursor(self):
        return _FakeCursor(self.db)

    def commit(self):
        self.db.commits += 1

    def rollback(self):
        pass

    def close(self):
        pass


class _FakeDb:
    def __init__(self):
        self.queries = []
        self.commits = 0
        self.messages = {}
        self.orders = {}
        self.carrier_groups = {}
        self.customers = []
        self.group_names = {}

    def get_conn(self):
        return _FakeConn(self)


def _sample_delivery_ocr(plate="50F-212.22", order_no=None):
    return {
        "success": True,
        "readable": True,
        "summary": "Phiếu giao hàng xi măng rời 30 tấn",
        "extracted": {
            "readable": True,
            "document_type": "Phiếu giao hàng",
            "plate_number": plate,
            "delivery_order_no": order_no,
            "net_weight_tons": 30.0,
            "receiver_signed": True,
            "summary": "Phiếu giao hàng xi măng rời 30 tấn",
        },
    }


class TestCarrierGroupDeliverySlipForward(unittest.TestCase):
    def setUp(self):
        self.db = _FakeDb()
        self.db.carrier_groups["carrier-gid-huyhoang"] = ["Huy Hoàng"]
        self.db.group_names["carrier-gid-huyhoang"] = "PHIẾU GIAO HUY HOÀNG-SAO MAI"
        self.db.group_names["cust-gid-longgiang"] = "NHÓM KHÁCH HÀNG LONG GIANG"
        self.db.customers.append(
            {
                "id": 10,
                "code": "Long Giang",
                "name": "Công ty Long Giang",
                "zalo_group_id": "cust-gid-longgiang",
                "zalo_group_name": "NHÓM KHÁCH HÀNG LONG GIANG",
            }
        )
        self.db.messages[9001] = {
            "id": 9001,
            "group_id": "carrier-gid-huyhoang",
            "group_name": "PHIẾU GIAO HUY HOÀNG-SAO MAI",
            "direction": "incoming",
            "sender_name": "Tài xế thuê ngoài",
            "msg_type": "image",
            "text_content": "",
            "attachments": [{"type": "image", "url": "https://cdn.zalo.me/slip.jpg"}],
            "slip_check_status": "",
            "sent_at": "2026-12-25T10:00:00+07:00",
        }

    def _mock_http_ok(self):
        resp = MagicMock()
        resp.status_code = 200
        resp.content = b"\xff\xd8\xff" + b"0" * 2048
        resp.headers = {"Content-Type": "image/jpeg"}
        return resp

    def test_matches_rental_order_by_carrier_and_forwards_b4_to_customer_group(self):
        # 2 đơn cùng biển số 50F-212.22 nhưng chỉ 1 đơn RENTAL thuộc Huy Hoàng
        self.db.orders[1] = {
            "id": 1,
            "order_code": "INT-001",
            "transport_type": "INTERNAL",
            "carrier_name": "",
            "assigned_vehicle_plate": "50F-212.22",
            "customer_code": "KH Nội Bộ",
            "customer_group_id": "cust-gid-other",
            "status": "assigned",
            "delivery_slip_zalo_status": None,
            "created_at": "2026-12-25T08:00:00+07:00",
        }
        self.db.orders[2157] = {
            "id": 2157,
            "order_code": "TN26125039",
            "transport_type": "RENTAL",
            "carrier_name": "Huy Hoàng",
            "assigned_vehicle_plate": "50F-212.22",
            "customer_code": "Long Giang",
            "customer_group_id": "cust-gid-longgiang",
            "pickup_address": "Cẩm Phả",
            "delivery_address": "CT Trung Lương - Mỹ Thuận",
            "product_name": "Xi măng rời",
            "status": "assigned",
            "delivery_slip_zalo_status": None,
            "created_at": "2026-12-25T09:00:00+07:00",
        }

        dispatched = []

        def fake_apply(cur, ord_row, extracted, **kwargs):
            ord_id = ord_row["id"]
            self.db.orders[ord_id]["status"] = "completed"
            self.db.orders[ord_id]["delivery_slip_photo_url"] = kwargs["photo_url"]
            return {"updated_fields": ["cargo_weight_tons"], "warnings": [], "changes": {}}

        with (
            patch.object(main, "get_db", side_effect=self.db.get_conn),
            patch.object(main.requests, "get", return_value=self._mock_http_ok()),
            patch.object(main, "run_order_slip_ocr", return_value=_sample_delivery_ocr()),
            patch.object(main, "_save_zalo_slip_image_to_uploads", return_value="/uploads/orders/b4_2157.jpg"),
            patch.object(main, "apply_slip_ocr_to_order", side_effect=fake_apply),
            patch.object(main, "log_driver_activity"),
            patch.object(main, "_emit_event"),
            patch.object(main, "_dispatch_order_step_zalo_background", side_effect=lambda **kw: dispatched.append(kw)),
            patch.object(main, "ZALO_OA_ORDER_TEST_GROUP_ID", ""),
        ):
            res = main._verify_and_complete_order_from_zalo_message(9001, force=False)

        self.assertTrue(res["success"])
        self.assertEqual(res["slip_check_status"], "completed_order")
        self.assertEqual(res["order_id"], 2157)
        self.assertEqual(res["customer_forward"]["status"], "queued")
        self.assertEqual(res["customer_forward"]["group_id"], "cust-gid-longgiang")
        self.assertEqual(len(dispatched), 1)
        self.assertEqual(dispatched[0]["order_id"], 2157)
        self.assertEqual(dispatched[0]["ptype"], "delivery_slip")
        self.assertEqual(dispatched[0]["group_id"], "cust-gid-longgiang")
        self.assertIsNotNone(dispatched[0]["existing_ocr_json"])
        self.assertIn("TN26125039", dispatched[0]["message_text"])

    def test_already_completed_order_without_sent_status_still_forwards_once(self):
        self.db.orders[2093] = {
            "id": 2093,
            "order_code": "7201374299",
            "transport_type": "RENTAL",
            "carrier_name": "Huy Hoàng",
            "assigned_vehicle_plate": "50H-90624",
            "customer_code": "Long Giang",
            "customer_group_id": "cust-gid-longgiang",
            "status": "completed",
            "delivery_slip_photo_url": "/uploads/orders/b4_2093.jpg",
            "delivery_slip_zalo_status": None,
            "created_at": "2026-12-25T07:00:00+07:00",
        }
        dispatched = []

        with (
            patch.object(main, "get_db", side_effect=self.db.get_conn),
            patch.object(main.requests, "get", return_value=self._mock_http_ok()),
            patch.object(main, "run_order_slip_ocr", return_value=_sample_delivery_ocr(plate="50H-90624", order_no="7201374299")),
            patch.object(main, "_save_zalo_slip_image_to_uploads", return_value="/uploads/orders/b4_2093_new.jpg"),
            patch.object(main, "_find_matching_order_for_zalo_slip", return_value={"status": "matched", "order": self.db.orders[2093], "match_method": "order_code", "reason": ""}),
            patch.object(main, "apply_slip_ocr_to_order", return_value={"updated_fields": [], "warnings": [], "changes": {}}),
            patch.object(main, "log_driver_activity"),
            patch.object(main, "_dispatch_order_step_zalo_background", side_effect=lambda **kw: dispatched.append(kw)),
            patch.object(main, "ZALO_OA_ORDER_TEST_GROUP_ID", ""),
        ):
            res = main._verify_and_complete_order_from_zalo_message(9001, force=False)

        self.assertEqual(res["slip_check_status"], "already_completed")
        self.assertEqual(res["customer_forward"]["status"], "queued")
        self.assertEqual(len(dispatched), 1)

        # Đã gửi rồi -> lần sau (force=False) không gửi trùng
        self.db.orders[2093]["delivery_slip_zalo_status"] = "sent"
        with (
            patch.object(main, "get_db", side_effect=self.db.get_conn),
            patch.object(main.requests, "get", return_value=self._mock_http_ok()),
            patch.object(main, "run_order_slip_ocr", return_value=_sample_delivery_ocr(plate="50H-90624", order_no="7201374299")),
            patch.object(main, "_save_zalo_slip_image_to_uploads", return_value="/uploads/orders/b4_2093_new.jpg"),
            patch.object(main, "_find_matching_order_for_zalo_slip", return_value={"status": "matched", "order": self.db.orders[2093], "match_method": "order_code", "reason": ""}),
            patch.object(main, "apply_slip_ocr_to_order", return_value={"updated_fields": [], "warnings": [], "changes": {}}),
            patch.object(main, "_dispatch_order_step_zalo_background", side_effect=lambda **kw: dispatched.append(kw)),
        ):
            res2 = main._verify_and_complete_order_from_zalo_message(9001, force=False)
        self.assertTrue(res2.get("cached"))
        self.assertEqual(len(dispatched), 1)

    def test_does_not_forward_weigh_slip_or_customer_group_message(self):
        dispatched = []
        self.db.orders[2157] = {
            "id": 2157,
            "order_code": "TN26125039",
            "transport_type": "RENTAL",
            "carrier_name": "Huy Hoàng",
            "assigned_vehicle_plate": "50F-212.22",
            "customer_code": "Long Giang",
            "customer_group_id": "cust-gid-longgiang",
            "status": "assigned",
            "delivery_slip_zalo_status": None,
        }
        # Phiếu cân từ nhóm carrier -> không forward như phiếu giao B4
        weigh_res = {
            "status": None,
        }
        with (
            patch.object(main, "get_db", side_effect=self.db.get_conn),
            patch.object(main, "_dispatch_order_step_zalo_background", side_effect=lambda **kw: dispatched.append(kw)),
        ):
            weigh_res = main._maybe_forward_carrier_delivery_slip_to_customer(
                order_id=2157,
                source_group_id="carrier-gid-huyhoang",
                source_group_name="Huy Hoàng",
                carrier_names=["Huy Hoàng"],
                doc_kind="weigh_slip",
                saved_photo_url="/uploads/orders/b2.jpg",
                ocr_extracted={},
                sender_name="Tài xế",
                actor="auto",
            )
            cust_res = main._maybe_forward_carrier_delivery_slip_to_customer(
                order_id=2157,
                source_group_id="cust-gid-longgiang",
                source_group_name="Long Giang",
                carrier_names=[],
                doc_kind="delivery_slip",
                saved_photo_url="/uploads/orders/b4.jpg",
                ocr_extracted={},
                sender_name="Khách",
                actor="auto",
            )
        self.assertEqual(weigh_res["status"], "not_delivery_slip")
        self.assertEqual(cust_res["status"], "not_carrier_group")
        self.assertEqual(len(dispatched), 0)

    def test_retries_on_http_202_and_handles_missing_customer_group(self):
        self.db.orders[2155] = {
            "id": 2155,
            "order_code": "TN26125038",
            "transport_type": "RENTAL",
            "carrier_name": "Huy Hoàng",
            "assigned_vehicle_plate": "50H-908.75",
            "customer_code": "Chưa có nhóm",
            "customer_group_id": "",
            "status": "assigned",
            "delivery_slip_zalo_status": None,
            "created_at": "2026-12-25T09:00:00+07:00",
        }
        resp_202 = MagicMock(status_code=202, content=b"", headers={})
        resp_200 = self._mock_http_ok()
        status_updates = []

        with (
            patch.object(main, "get_db", side_effect=self.db.get_conn),
            patch.object(main.requests, "get", side_effect=[resp_202, resp_200]) as mock_get,
            patch.object(main.time, "sleep"),
            patch.object(main, "run_order_slip_ocr", return_value=_sample_delivery_ocr(plate="50H-908.75")),
            patch.object(main, "_save_zalo_slip_image_to_uploads", return_value="/uploads/orders/b4_2155.jpg"),
            patch.object(main, "apply_slip_ocr_to_order", return_value={"updated_fields": [], "warnings": [], "changes": {}}),
            patch.object(main, "log_driver_activity"),
            patch.object(main, "_emit_event"),
            patch.object(main, "_update_order_zalo_push_result", side_effect=lambda *a, **kw: status_updates.append((a, kw))),
            patch.object(main, "ZALO_OA_ORDER_TEST_GROUP_ID", ""),
        ):
            res = main._verify_and_complete_order_from_zalo_message(9001, force=False)

        self.assertEqual(mock_get.call_count, 2)
        self.assertEqual(res["slip_check_status"], "completed_order")
        self.assertEqual(res["customer_forward"]["status"], "skipped_no_group")
        self.assertEqual(len(status_updates), 1)
        self.assertEqual(status_updates[0][0][2], "skipped_no_group")


if __name__ == "__main__":
    unittest.main()
