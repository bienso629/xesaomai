import asyncio
import json
import unittest
from datetime import date, datetime, timedelta, timezone
from urllib.parse import urlsplit

from fastapi import Depends, FastAPI, HTTPException

from zalo_order_requests_module import (
    parse_zalo_customer_order_text,
    record_created_order_for_zalo_request,
    register_zalo_order_requests_routes,
)

VN_TZ = timezone(timedelta(hours=7))


class _MiniAsgiResponse:
    def __init__(self, status_code: int, body: bytes):
        self.status_code = status_code
        self.content = body

    def json(self):
        return json.loads(self.content.decode("utf-8"))


class _MiniAsgiClient:
    def __init__(self, app: FastAPI):
        self.app = app

    def request(self, method: str, url: str, headers=None, json_body=None) -> _MiniAsgiResponse:
        parts = urlsplit(url)
        raw_headers = [(b"host", b"testserver")]
        body_bytes = b""
        if json_body is not None:
            body_bytes = json.dumps(json_body).encode("utf-8")
            raw_headers.append((b"content-type", b"application/json"))
        for k, v in (headers or {}).items():
            raw_headers.append((k.lower().encode("latin-1"), str(v).encode("latin-1")))

        scope = {
            "type": "http",
            "asgi": {"version": "3.0"},
            "http_version": "1.1",
            "method": method.upper(),
            "scheme": "http",
            "path": parts.path,
            "raw_path": parts.path.encode("utf-8"),
            "query_string": parts.query.encode("utf-8"),
            "headers": raw_headers,
            "client": ("127.0.0.1", 51000),
            "server": ("testserver", 80),
        }
        status_code = 500
        chunks = []
        sent = False

        async def receive():
            nonlocal sent
            if not sent:
                sent = True
                return {"type": "http.request", "body": body_bytes, "more_body": False}
            return {"type": "http.disconnect"}

        async def send(msg):
            nonlocal status_code
            if msg["type"] == "http.response.start":
                status_code = msg["status"]
            elif msg["type"] == "http.response.body":
                chunks.append(msg.get("body", b""))

        asyncio.run(self.app(scope, receive, send))
        return _MiniAsgiResponse(status_code, b"".join(chunks))


class ZaloOrderRequestParserTests(unittest.TestCase):
    def setUp(self):
        self.ref_dt = datetime(2026, 12, 13, 13, 0, tzinfo=VN_TZ)

    def test_parses_slot_per_vehicle_tonnage(self):
        msg = (
            "Ngày mai 14/12/2026 công trường xin cấp\n"
            "+ 7h: 3 (40 tấn/xe)\n"
            "Xe xi măng phục vụ khoan CDM [@fc65cca08fce66903fdf]"
        )
        res = parse_zalo_customer_order_text(msg, sender_name="Kiều Anh", sent_at=self.ref_dt)
        self.assertIsNotNone(res)
        self.assertEqual(res["vehicle_count"], 3)
        self.assertEqual(res["tonnage_per_vehicle"], 40.0)
        self.assertEqual(res["total_tonnage"], 120.0)
        self.assertEqual(res["delivery_date_hint"], date(2026, 12, 14))
        self.assertEqual(res["product_category_code"], "XI_MANG_ROI")

    def test_parses_customer_self_pickup_with_tractor_plate_and_ignores_mooc_and_phone(self):
        msg = (
            "Ngày 13/12/2026 Triệu Khánh lấy 1 xe xi măng tại nhà máy Insee THỊ VẢI.\n"
            "Đầu 49B 33572, mooc 49RM 00903- A HÙNG: 0326.490.779-- xe 35 tấn\n"
            "[@8224885662717007986] Anh lên ms giúp em ạ!"
        )
        res = parse_zalo_customer_order_text(msg, sender_name="Hoa Sâm", sent_at=self.ref_dt)
        self.assertIsNotNone(res)
        self.assertEqual(res["vehicle_count"], 1)
        self.assertEqual(res["tonnage_per_vehicle"], 35.0)
        self.assertEqual(res["total_tonnage"], 35.0)
        self.assertEqual(res["vehicle_plate_hint"], "49B-335.72")
        self.assertEqual(res["transport_type_hint"], "CUSTOMER_SELF")
        self.assertEqual(res["brand_hint"], "Insee")

    def test_parses_multi_code_request_for_customer_plate(self):
        msg = "- Cấp cho xe 51E-03242 mooc 50RM-09229: 03 mã insee ( 33t) nhé A@Hoàng [@8224885662717007986]"
        res = parse_zalo_customer_order_text(msg, sender_name="Huynh Nguyen Tuan Lam", sent_at=self.ref_dt)
        self.assertIsNotNone(res)
        self.assertEqual(res["vehicle_count"], 3)
        self.assertEqual(res["code_count"], 3)
        self.assertEqual(res["tonnage_per_vehicle"], 33.0)
        self.assertEqual(res["total_tonnage"], 99.0)
        self.assertEqual(res["vehicle_plate_hint"], "51E-032.42")

    def test_parses_daily_schedule_plan_with_total_vehicles(self):
        msg = (
            "Em báo kế hoạch nhập xe măng ngày 13/12/2026 :\n"
            "10:00: 01 xe xi măng 30t\n"
            "13:00: 01 xe xi măng 30t\n"
            "16:00: 01 xe xi măng 30t\n"
            "Tổng cộng 03 xe xm"
        )
        res = parse_zalo_customer_order_text(msg, sender_name="Nguyen Minhtuan", sent_at=self.ref_dt)
        self.assertIsNotNone(res)
        self.assertEqual(res["vehicle_count"], 3)
        self.assertEqual(res["tonnage_per_vehicle"], 30.0)
        self.assertEqual(res["total_tonnage"], 90.0)

    def test_parses_enumerated_vehicles_and_total_tonnage(self):
        msg = (
            "Đơn đặt hàng ngày 13/12/2026\n"
            "Loại XM: PCB40bfs Hà Tiên\n"
            "Số lượng: 60 tấn ( Bên trái tuyến)\n"
            "Giờ nhận hàng xe 1: 8h00; 30 tấn ( trái tuyến)\n"
            "Xe 2: 14h00 ( trái tuyến)\n"
            "SĐT liên hệ: 0363066566 ( Mr Luyện)"
        )
        res = parse_zalo_customer_order_text(msg, sender_name="Đỗ Đình Luyện", sent_at=self.ref_dt)
        self.assertIsNotNone(res)
        self.assertEqual(res["vehicle_count"], 2)
        self.assertEqual(res["tonnage_per_vehicle"], 30.0)
        self.assertEqual(res["total_tonnage"], 60.0)
        self.assertEqual(res["brand_hint"], "Hà Tiên")

    def test_parses_tro_bay_implicit_single_vehicle(self):
        msg = "Dạ mai nhập dùm e xe tro bay ạ [@3972583478509312119]"
        res = parse_zalo_customer_order_text(msg, sender_name="Tuong Vy", sent_at=self.ref_dt)
        self.assertIsNotNone(res)
        self.assertEqual(res["vehicle_count"], 1)
        self.assertEqual(res["product_category_code"], "TRO_BAY")

        msg_with_yesterday = (
            "[@3972583478509312119] hôm nay cg về giúp cho a 1 xe tro bay nữa nha e , "
            "cả ngày hôm qua chạy hàng ko có tro bay rồi , tối hôm qua đc 1 xe sáng nay chạy gần hết rồi"
        )
        res2 = parse_zalo_customer_order_text(msg_with_yesterday, sender_name="Quách Phong", sent_at=self.ref_dt)
        self.assertIsNotNone(res2)
        self.assertEqual(res2["vehicle_count"], 1)

    def test_rejects_staff_replies_bbgn_questions_and_payments(self):
        negatives = [
            ("Hoàng Quân", "[@4646037041595692076] 3 xe em ko hứa chắc được anh"),
            ("Tân Điều Phối Sao Mai", "7201367661"),
            ("Lê Anh Dũng", "13/12/2026: BBGN xi măng phần đường CDM. Khối lượng: 35,74 tấn."),
            ("Ba Nha", "Xe bên em bao nhiêu tấn vậy?"),
            ("Nguyễn Nga", "@ cấp mã cho c nhé thứ 3 c ck 500tr"),
            ("Lephong", "tổng là 3 xe"),
        ]
        for sender, txt in negatives:
            with self.subTest(sender=sender, txt=txt):
                self.assertIsNone(
                    parse_zalo_customer_order_text(txt, sender_name=sender, sent_at=self.ref_dt)
                )


class _FakeReqCursor:
    def __init__(self, store):
        self.store = store
        self._rows = []

    def execute(self, sql, params=None):
        s = " ".join(sql.split()).lower()
        params = params or ()
        if "count(*) filter" in s and "pending_vehicles" in s:
            items = list(self.store["reqs"].values())
            pending = [x for x in items if x["status"] == "pending"]
            self._rows = [{
                "pending_count": len(pending),
                "ordered_count": sum(1 for x in items if x["status"] == "ordered"),
                "ignored_count": sum(1 for x in items if x["status"] == "ignored"),
                "pending_vehicles": sum(x.get("vehicle_count") or 1 for x in pending),
                "pending_tonnage": sum(x.get("total_tonnage") or 0 for x in pending),
            }]
        elif "select count(*) as cnt from zalo_oa_order_requests r" in s:
            items = self._filter_reqs(s, params)
            self._rows = [{"cnt": len(items)}]
        elif "select r.*, g.name as live_group_name" in s:
            items = self._filter_reqs(s, params[:-2])
            self._rows = items
        elif "from customers" in s and "zalo_group_id" in s:
            self._rows = [{"id": 10, "code": "KH_TH", "name": "Thành Huy", "product_code": "PCB40", "zalo_group_id": "g1"}]
        elif "count(*) filter" in s:
            items = list(self.store["reqs"].values())
            self._rows = [{
                "pending_count": sum(1 for x in items if x["status"] == "pending"),
                "ordered_count": sum(1 for x in items if x["status"] == "ordered"),
                "ignored_count": sum(1 for x in items if x["status"] == "ignored"),
            }]
        elif "select distinct r.group_id" in s:
            self._rows = [{"group_id": "g1", "name": "THÀNH HUY - SAO MAI"}]
        elif "select id, vehicle_count, status, created_order_ids from zalo_oa_order_requests" in s:
            req_id = int(params[0])
            row = self.store["reqs"].get(req_id)
            self._rows = [dict(row)] if row else []
        elif "select * from zalo_oa_order_requests where id = %s" in s:
            req_id = int(params[0])
            row = self.store["reqs"].get(req_id)
            self._rows = [dict(row)] if row else []
        elif s.startswith("update zalo_oa_order_requests set created_order_ids"):
            orders_json, new_st, uid, uname, req_id = params
            row = self.store["reqs"][int(req_id)]
            row["created_order_ids"] = json.loads(orders_json)
            row["status"] = new_st
            row["handled_by_id"] = uid
            row["handled_by_name"] = uname
            self._rows = [dict(row)]
        elif s.startswith("update zalo_oa_order_requests set"):
            req_id = int(params[-1])
            row = self.store["reqs"][req_id]
            if "status = %s" in s:
                row["status"] = params[0]
            self._rows = [dict(row)]
        else:
            self._rows = []

    def _filter_reqs(self, s, params):
        items = list(self.store["reqs"].values())
        if "r.status = %s" in s and params:
            items = [x for x in items if x["status"] == params[0]]
        return items

    def fetchone(self):
        return self._rows[0] if self._rows else None

    def fetchall(self):
        return list(self._rows)

    def close(self):
        pass


class _FakeReqConn:
    def __init__(self, store):
        self.store = store

    def cursor(self):
        return _FakeReqCursor(self.store)

    def commit(self):
        pass

    def close(self):
        pass


class ZaloOrderRequestApiTests(unittest.TestCase):
    def setUp(self):
        self.store = {
            "reqs": {
                1: {
                    "id": 1,
                    "message_id": 3003,
                    "group_id": "g1",
                    "group_name": "THÀNH HUY - SAO MAI",
                    "customer_id": 10,
                    "customer_code": "KH_TH",
                    "customer_name": "Thành Huy",
                    "sender_id": "u1",
                    "sender_name": "Kiều Anh",
                    "raw_text": "+ 7h: 2 (40 tấn/xe) xi măng",
                    "clean_text": "+ 7h: 2 (40 tấn/xe) xi măng",
                    "vehicle_count": 2,
                    "code_count": None,
                    "tonnage_per_vehicle": 40.0,
                    "total_tonnage": 80.0,
                    "product_hint": "Xi măng",
                    "brand_hint": None,
                    "matched_product_id": 2,
                    "transport_type_hint": "INTERNAL",
                    "vehicle_plate_hint": None,
                    "delivery_date_hint": date(2026, 12, 14),
                    "schedule_note": "Khung giờ: 7h",
                    "confidence": "high",
                    "status": "pending",
                    "created_order_ids": [],
                    "message_sent_at": datetime(2026, 12, 13, 13, 3, tzinfo=VN_TZ),
                }
            }
        }
        self.role = "dispatcher"
        app = FastAPI()

        def fake_require_dispatch():
            if self.role not in ("admin", "manager", "dispatcher"):
                raise HTTPException(status_code=403, detail="Forbidden")
            return {"id": 5, "username": "dp1", "full_name": "Điều phối 1", "roles": [self.role]}

        register_zalo_order_requests_routes(
            app,
            get_db=lambda: _FakeReqConn(self.store),
            require_dispatch_staff=fake_require_dispatch,
        )
        self.client = _MiniAsgiClient(app)

    def test_summary_and_list_and_role_guard(self):
        self.role = "driver"
        r403 = self.client.request("GET", "/api/v1/zalo-oa/order-requests/summary")
        self.assertEqual(r403.status_code, 403)

        self.role = "dispatcher"
        rs = self.client.request("GET", "/api/v1/zalo-oa/order-requests/summary")
        self.assertEqual(rs.status_code, 200)
        self.assertEqual(rs.json()["pending_count"], 1)
        self.assertEqual(rs.json()["pending_vehicles"], 2)
        self.assertEqual(rs.json()["pending_tonnage"], 80.0)

        rl = self.client.request("GET", "/api/v1/zalo-oa/order-requests?status=pending")
        self.assertEqual(rl.status_code, 200)
        self.assertEqual(rl.json()["total"], 1)
        self.assertEqual(rl.json()["items"][0]["vehicle_count"], 2)

    def test_linking_orders_keeps_pending_until_dispatcher_marks_ordered(self):
        cur = _FakeReqCursor(self.store)
        u = {"id": 5, "full_name": "Điều phối 1"}
        # Tạo xe thứ 1/2 -> vẫn ở trạng thái pending
        r1 = record_created_order_for_zalo_request(
            cur,
            1,
            {"id": 101, "order_code": "10120", "assigned_vehicle_plate": "50H-449.66", "cargo_weight_tons": 40.0},
            u,
        )
        self.assertEqual(r1["status"], "pending")
        self.assertEqual(len(r1["created_order_ids"]), 1)

        # Tạo xe thứ 2/2 -> vẫn giữ pending để Điều phối chủ động bấm nút Đã xử lý
        r2 = record_created_order_for_zalo_request(
            cur,
            1,
            {"id": 102, "order_code": "10121", "assigned_vehicle_plate": "50H-446.76", "cargo_weight_tons": 40.0},
            u,
        )
        self.assertEqual(r2["status"], "pending")
        self.assertEqual(len(r2["created_order_ids"]), 2)

        # Điều phối bấm Đã xử lý qua PATCH -> chuyển sang ordered
        rp = self.client.request("PATCH", "/api/v1/zalo-oa/order-requests/1", json_body={"status": "ordered"})
        self.assertEqual(rp.status_code, 200)
        self.assertEqual(self.store["reqs"][1]["status"], "ordered")


if __name__ == "__main__":
    unittest.main()
