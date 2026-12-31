import asyncio
import json
import unittest
from datetime import date, datetime, timedelta, timezone
from urllib.parse import urlsplit

from fastapi import Depends, FastAPI, HTTPException

from zalo_order_requests_module import (
    auto_create_waiting_orders_for_request,
    ingest_zalo_message_for_order_request,
    parse_zalo_customer_order_text,
    record_created_order_for_zalo_request,
    register_zalo_order_requests_routes,
    scan_recent_zalo_messages_for_orders,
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
            if len(params) == 2:
                day_start, day_end = params
                items = [
                    x
                    for x in items
                    if (x.get("message_sent_at") or x.get("created_at")) is not None
                    and day_start <= (x.get("message_sent_at") or x.get("created_at")) < day_end
                ]
            pending = [x for x in items if x["status"] == "pending"]
            self._rows = [{
                "pending_count": len(pending),
                "ordered_count": sum(1 for x in items if x["status"] == "ordered"),
                "ignored_count": sum(1 for x in items if x["status"] == "ignored"),
                "pending_vehicles": sum(x.get("vehicle_count") or 1 for x in pending),
                "pending_tonnage": sum(x.get("total_tonnage") or 0 for x in pending),
            }]
        elif "select count(*) as cnt from zalo_oa_order_requests where status = 'pending'" in s:
            items = [x for x in self.store["reqs"].values() if x["status"] == "pending"]
            if len(params) == 2:
                day_start, day_end = params
                items = [
                    x
                    for x in items
                    if (x.get("message_sent_at") or x.get("created_at")) is not None
                    and day_start <= (x.get("message_sent_at") or x.get("created_at")) < day_end
                ]
            self._rows = [{"cnt": len(items)}]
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
            pending_items = [x for x in items if x["status"] == "pending"]
            if len(params) == 2:
                day_start, day_end = params
                pending_items = [
                    x
                    for x in pending_items
                    if (x.get("message_sent_at") or x.get("created_at")) is not None
                    and day_start <= (x.get("message_sent_at") or x.get("created_at")) < day_end
                ]
            self._rows = [{
                "pending_count": len(pending_items),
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
                    "message_sent_at": datetime.now(VN_TZ),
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

    def test_badge_pending_count_only_counts_today(self):
        from unittest.mock import patch

        # Thêm 1 yêu cầu pending từ ngày hôm qua và 1 yêu cầu ordered từ hôm qua
        self.store["reqs"][2] = {
            **self.store["reqs"][1],
            "id": 2,
            "vehicle_count": 5,
            "total_tonnage": 150.0,
            "status": "pending",
            "message_sent_at": datetime.now(VN_TZ) - timedelta(days=1),
        }
        self.store["reqs"][3] = {
            **self.store["reqs"][1],
            "id": 3,
            "status": "ordered",
            "message_sent_at": datetime.now(VN_TZ) - timedelta(days=2),
        }

        rs = self.client.request("GET", "/api/v1/zalo-oa/order-requests/summary")
        self.assertEqual(rs.status_code, 200)
        self.assertEqual(rs.json()["pending_count"], 1)
        self.assertEqual(rs.json()["pending_vehicles"], 2)
        self.assertEqual(rs.json()["pending_tonnage"], 80.0)
        self.assertEqual(rs.json()["ordered_count"], 0)

        rl = self.client.request("GET", "/api/v1/zalo-oa/order-requests?status=pending")
        self.assertEqual(rl.status_code, 200)
        self.assertEqual(rl.json()["pending_count"], 1)
        self.assertEqual(rl.json()["ordered_count"], 1)

        with patch(
            "zalo_order_requests_module.scan_recent_zalo_messages_for_orders",
            return_value={"scanned_messages": 1, "detected_requests": 0, "auto_created_orders": 0},
        ):
            rscan = self.client.request("POST", "/api/v1/zalo-oa/order-requests/scan", json_body={"days": 30})
        self.assertEqual(rscan.status_code, 200)
        self.assertEqual(rscan.json()["pending_count"], 1)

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


class _FakeAutoCreateCursor:
    def __init__(self, store):
        self.store = store
        self._one = None

    def execute(self, sql, params=None):
        s = " ".join(sql.split()).lower()
        params = params or ()
        if "from zalo_oa_order_requests where id = %s for update" in s:
            self._one = dict(self.store["reqs"][params[0]]) if params[0] in self.store["reqs"] else None
        elif "from customers where code = %s" in s:
            self._one = self.store["customers"].get(params[0])
        elif "from locations where" in s:
            name_q = (params[0] or "").lower()
            self._one = self.store["locations"].get(name_q)
        elif s.startswith("insert into orders"):
            order_code = params[0]
            if order_code in self.store["orders_by_code"]:
                self._one = None
            else:
                oid = len(self.store["orders_by_code"]) + 1000
                row = {
                    "id": oid,
                    "order_code": order_code,
                    "customer_code": params[1],
                    "factory_code": params[2],
                    "product_id": params[3],
                    "product_detail": params[4],
                    "transport_type": params[5],
                    "customer_group_id": params[6],
                    "pickup_address": params[7],
                    "pickup_lat": params[8],
                    "pickup_lng": params[9],
                    "pickup_radius_m": params[10],
                    "delivery_address": params[11],
                    "delivery_lat": params[12],
                    "delivery_lng": params[13],
                    "delivery_radius_m": params[14],
                    "receiver_name": params[15],
                    "receiver_phone": params[16],
                    "delivery_hours": params[17],
                    "assigned_vehicle_plate": params[18],
                    "assigned_driver_id": params[19],
                    "cargo_weight_tons": params[20],
                    "status": params[21],
                }
                self.store["orders_by_code"][order_code] = row
                self._one = row
        elif s.startswith("update zalo_oa_order_requests set created_order_ids"):
            created_json, note_txt, rid = params
            r = self.store["reqs"][rid]
            r["created_order_ids"] = json.loads(created_json)
            r["status"] = "ordered"
            r["handled_by_name"] = "Hệ thống tự động (Zalo OA)"
            r["handled_note"] = note_txt
            self._one = dict(r)
        else:
            raise AssertionError(f"Unexpected SQL: {sql}")

    def fetchone(self):
        return self._one


class ZaloOrderAutoCreateTests(unittest.TestCase):
    def _make_store(self):
        return {
            "reqs": {
                10: {
                    "id": 10,
                    "group_id": "grp_1",
                    "group_name": "Nhóm KH A",
                    "customer_code": "KH_A",
                    "vehicle_count": 3,
                    "tonnage_per_vehicle": 40.0,
                    "total_tonnage": 120.0,
                    "product_hint": "Xi măng PCB40 Insee",
                    "brand_hint": "Insee",
                    "matched_product_id": 2,
                    "transport_type_hint": "INTERNAL",
                    "delivery_date_hint": date(2026, 12, 22),
                    "schedule_note": "Khung giờ: 7h",
                    "status": "pending",
                    "created_order_ids": [],
                    "message_sent_at": datetime(2026, 12, 21, 13, 16, tzinfo=VN_TZ),
                }
            },
            "customers": {
                "KH_A": {
                    "code": "KH_A",
                    "pickup_location_name": "In_Thị Vải",
                    "delivery_location_name": "Trạm A",
                    "product_code": "Easy Flow",
                    "contact_person": "Anh Hùng",
                    "phone": "0909123456",
                }
            },
            "locations": {
                "in_thị vải": {
                    "name": "In_Thị Vải",
                    "address": "Thị Vải",
                    "latitude": 10.55,
                    "longitude": 107.01,
                    "radius_m": 500,
                    "delivery_hours": "06:00 – 22:00",
                    "contact_person": None,
                    "phone": None,
                    "mobile": None,
                },
                "trạm a": {
                    "name": "Trạm A",
                    "address": "Bình Dương",
                    "latitude": 10.90,
                    "longitude": 106.70,
                    "radius_m": 300,
                    "delivery_hours": "07:00 – 21:00",
                    "contact_person": "Chị Lan",
                    "phone": "0912345678",
                    "mobile": None,
                },
            },
            "orders_by_code": {},
        }

    def test_auto_creates_waiting_orders_unassigned_and_idempotent(self):
        store = self._make_store()
        cur = _FakeAutoCreateCursor(store)
        created = auto_create_waiting_orders_for_request(
            cur, 10, today_vn=date(2026, 12, 21)
        )
        self.assertEqual(len(created), 3)
        for idx, ord_row in enumerate(created, start=1):
            self.assertEqual(ord_row["order_code"], f"ZLO-2112-R10-0{idx}")
            self.assertEqual(ord_row["status"], "waiting")
            self.assertIsNone(ord_row["assigned_vehicle_plate"])
            self.assertIsNone(ord_row["assigned_driver_id"])
            self.assertEqual(ord_row["cargo_weight_tons"], 40.0)
            self.assertEqual(ord_row["pickup_lat"], 10.55)
            self.assertEqual(ord_row["delivery_lat"], 10.90)
            self.assertEqual(ord_row["receiver_name"], "Chị Lan")
            self.assertEqual(ord_row["delivery_hours"], "07:00 – 21:00")
        self.assertEqual(store["reqs"][10]["status"], "ordered")
        self.assertEqual(len(store["reqs"][10]["created_order_ids"]), 3)

        # Gọi lại lần 2 -> chống trùng, không tạo thêm đơn
        created_again = auto_create_waiting_orders_for_request(
            cur, 10, today_vn=date(2026, 12, 21)
        )
        self.assertEqual(created_again, [])
        self.assertEqual(len(store["orders_by_code"]), 3)

    def test_auto_create_fallback_and_safety_cap(self):
        store = self._make_store()
        store["reqs"][20] = {
            "id": 20,
            "group_id": "grp_new",
            "group_name": "Nhóm Chưa Khớp",
            "customer_code": None,
            "vehicle_count": 35,
            "tonnage_per_vehicle": None,
            "total_tonnage": None,
            "product_hint": None,
            "brand_hint": None,
            "matched_product_id": None,
            "transport_type_hint": "INVALID_TYPE",
            "delivery_date_hint": None,
            "schedule_note": None,
            "status": "pending",
            "created_order_ids": [],
            "message_sent_at": datetime(2026, 12, 21, 14, 0, tzinfo=VN_TZ),
        }
        cur = _FakeAutoCreateCursor(store)
        created = auto_create_waiting_orders_for_request(
            cur, 20, max_vehicles=20, today_vn=date(2026, 12, 21)
        )
        self.assertEqual(len(created), 20)
        self.assertEqual(created[0]["pickup_address"], "Chờ cập nhật điểm nhận")
        self.assertEqual(created[0]["delivery_address"], "Nhóm Chưa Khớp")
        self.assertEqual(created[0]["transport_type"], "INTERNAL")
        self.assertIsNone(created[0]["cargo_weight_tons"])
        self.assertIn("Giới hạn an toàn 20/35 xe", store["reqs"][20]["handled_note"])

    def test_auto_create_customer_self_sets_completed(self):
        store = self._make_store()
        store["reqs"][10]["transport_type_hint"] = "CUSTOMER_SELF"
        cur = _FakeAutoCreateCursor(store)
        created = auto_create_waiting_orders_for_request(
            cur, 10, today_vn=date(2026, 12, 21)
        )
        self.assertEqual(len(created), 3)
        for ord_row in created:
            self.assertEqual(ord_row["transport_type"], "CUSTOMER_SELF")
            self.assertEqual(ord_row["status"], "completed")
        self.assertIn("tự động Hoàn thành", store["reqs"][10]["handled_note"])

    def test_auto_create_blocks_previous_day_and_missing_timestamp(self):
        store = self._make_store()
        cur = _FakeAutoCreateCursor(store)
        # Tin nhắn ngày 2026-12-21 khi ngày hiện tại là 2026-12-24 -> chặn tuyệt đối
        created = auto_create_waiting_orders_for_request(
            cur, 10, today_vn=date(2026, 12, 24)
        )
        self.assertEqual(created, [])
        self.assertEqual(store["reqs"][10]["status"], "pending")
        self.assertEqual(store["orders_by_code"], {})

        # Thiếu cả message_sent_at lẫn created_at -> chặn tuyệt đối
        store["reqs"][10]["message_sent_at"] = None
        store["reqs"][10]["created_at"] = None
        created_missing = auto_create_waiting_orders_for_request(
            cur, 10, today_vn=date(2026, 12, 24)
        )
        self.assertEqual(created_missing, [])
        self.assertEqual(store["orders_by_code"], {})

    def test_ingest_and_scan_strictly_limit_to_today(self):
        from unittest.mock import patch

        msg_past = {
            "id": 9001,
            "group_id": "g1",
            "direction": "incoming",
            "sender_id": "u1",
            "sender_name": "Kiều Anh",
            "msg_type": "text",
            "text_content": "Ngày 23/12/2026 cho 2 xe xi măng 30 tấn",
            "sent_at": datetime(2026, 12, 23, 23, 55, tzinfo=VN_TZ),
            "received_at": datetime(2026, 12, 23, 23, 55, tzinfo=VN_TZ),
            "group_name": "Nhóm KH A",
            "member_display_name": "Kiều Anh",
        }
        msg_today = {
            **msg_past,
            "id": 9002,
            "text_content": "Ngày 24/12/2026 cho 2 xe xi măng 30 tấn",
            "sent_at": datetime(2026, 12, 24, 8, 10, tzinfo=VN_TZ),
            "received_at": datetime(2026, 12, 24, 8, 10, tzinfo=VN_TZ),
        }

        class _IngestCur:
            def __init__(self, row, rows_list=None):
                self.row = row
                self.rows_list = rows_list or []
                self.executed = []

            def execute(self, sql, params=None):
                self.executed.append((sql, params))

            def fetchone(self):
                return self.row

            def fetchall(self):
                return list(self.rows_list)

            def close(self):
                pass

        class _IngestConn:
            def __init__(self, cur):
                self._cur = cur

            def cursor(self):
                return self._cur

            def commit(self):
                pass

            def rollback(self):
                pass

            def close(self):
                pass

        # 1. ingest bỏ qua tin hôm qua khi không force_reparse
        cur_past = _IngestCur(msg_past)
        with patch("zalo_order_requests_module._ingest_msg_row_with_cursor") as ing_mock, \
             patch("zalo_order_requests_module.auto_create_waiting_orders_for_request") as auto_mock:
            out = ingest_zalo_message_for_order_request(
                lambda: _IngestConn(cur_past),
                9001,
                auto_create_orders=True,
                today_vn=date(2026, 12, 24),
            )
        self.assertIsNone(out)
        ing_mock.assert_not_called()
        auto_mock.assert_not_called()

        # 2. ingest force_reparse tin hôm qua vẫn không được auto tạo đơn
        cur_past_force = _IngestCur(msg_past)
        with patch("zalo_order_requests_module._load_internal_staff_names", return_value=set()), \
             patch("zalo_order_requests_module._ingest_msg_row_with_cursor", return_value=55) as ing_mock, \
             patch("zalo_order_requests_module.auto_create_waiting_orders_for_request") as auto_mock:
            out_f = ingest_zalo_message_for_order_request(
                lambda: _IngestConn(cur_past_force),
                9001,
                force_reparse=True,
                auto_create_orders=True,
                today_vn=date(2026, 12, 24),
            )
        self.assertEqual(out_f, 55)
        ing_mock.assert_called_once()
        auto_mock.assert_not_called()

        # 3. ingest tin đúng hôm nay -> tạo đơn với today_vn chuẩn
        cur_today = _IngestCur(msg_today)
        with patch("zalo_order_requests_module._load_internal_staff_names", return_value=set()), \
             patch("zalo_order_requests_module._ingest_msg_row_with_cursor", return_value=56), \
             patch("zalo_order_requests_module.auto_create_waiting_orders_for_request", return_value=[{"id": 1}]) as auto_mock:
            out_t = ingest_zalo_message_for_order_request(
                lambda: _IngestConn(cur_today),
                9002,
                auto_create_orders=True,
                today_vn=date(2026, 12, 24),
            )
        self.assertEqual(out_t, 56)
        auto_mock.assert_called_once_with(cur_today, 56, today_vn=date(2026, 12, 24))

        # 4. scan với days=30, only_today=True -> SQL cutoff là 00:00:00 hôm nay và lọc bỏ tin hôm qua
        cur_scan = _IngestCur(None, rows_list=[msg_past, msg_today])
        with patch("zalo_order_requests_module._load_internal_staff_names", return_value=set()), \
             patch("zalo_order_requests_module._ingest_msg_row_with_cursor", return_value=57) as ing_scan, \
             patch("zalo_order_requests_module.auto_create_waiting_orders_for_request", return_value=[{"id": 2}]) as auto_scan:
            stats = scan_recent_zalo_messages_for_orders(
                lambda: _IngestConn(cur_scan),
                days=30,
                auto_create_orders=True,
                only_today=True,
                today_vn=date(2026, 12, 24),
            )
        self.assertEqual(cur_scan.executed[0][1][0], datetime(2026, 12, 24, 0, 0, 0, tzinfo=VN_TZ))
        self.assertEqual(stats["scanned_messages"], 1)
        self.assertEqual(stats["detected_requests"], 1)
        self.assertEqual(stats["auto_created_orders"], 1)
        self.assertEqual(ing_scan.call_args.args[1]["id"], 9002)
        auto_scan.assert_called_once_with(cur_scan, 57, today_vn=date(2026, 12, 24))

    def test_scan_endpoint_forces_only_today_even_when_client_sends_days_30(self):
        from unittest.mock import patch

        app = FastAPI()

        def fake_dispatch():
            return {"id": 1, "username": "admin", "full_name": "Admin", "roles": ["admin"]}

        register_zalo_order_requests_routes(
            app,
            get_db=lambda: _FakeReqConn({"reqs": {}}),
            require_dispatch_staff=fake_dispatch,
        )
        client = _MiniAsgiClient(app)

        with patch(
            "zalo_order_requests_module.scan_recent_zalo_messages_for_orders",
            return_value={"scanned_messages": 2, "detected_requests": 1, "auto_created_orders": 0},
        ) as scan_mock:
            resp = client.request(
                "POST",
                "/api/v1/zalo-oa/order-requests/scan",
                json_body={"days": 30, "reparse_existing": False, "auto_create_orders": False},
            )
        self.assertEqual(resp.status_code, 200)
        self.assertTrue(resp.json()["success"])
        self.assertIn("hôm nay", resp.json()["message"])
        self.assertEqual(scan_mock.call_args.kwargs["days"], 1)
        self.assertTrue(scan_mock.call_args.kwargs["only_today"])


if __name__ == "__main__":
    unittest.main()
