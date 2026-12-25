import asyncio
import json
import sys
import unittest
from pathlib import Path

from fastapi import FastAPI, HTTPException

BACKEND_DIR = Path(__file__).resolve().parents[1]
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

from carriers_module import (
    CarrierPayload,
    CarrierZaloGroupIn,
    _normalize_zalo_groups,
    register_carriers_routes,
)


class _MiniResp:
    def __init__(self, status_code: int, body: bytes):
        self.status_code = status_code
        self.content = body

    def json(self):
        return json.loads(self.content.decode("utf-8"))


class _MiniClient:
    def __init__(self, app: FastAPI):
        self.app = app

    def request(self, method: str, path: str, json_body=None) -> _MiniResp:
        body = b""
        headers = [(b"host", b"testserver")]
        if json_body is not None:
            body = json.dumps(json_body).encode("utf-8")
            headers.append((b"content-type", b"application/json"))
        scope = {
            "type": "http",
            "asgi": {"version": "3.0"},
            "http_version": "1.1",
            "method": method.upper(),
            "scheme": "http",
            "path": path,
            "raw_path": path.encode("utf-8"),
            "query_string": b"",
            "headers": headers,
            "client": ("127.0.0.1", 51001),
            "server": ("testserver", 80),
        }
        status = 500
        chunks = []
        sent = False

        async def receive():
            nonlocal sent
            if not sent:
                sent = True
                return {"type": "http.request", "body": body, "more_body": False}
            return {"type": "http.disconnect"}

        async def send(msg):
            nonlocal status
            if msg["type"] == "http.response.start":
                status = msg["status"]
            elif msg["type"] == "http.response.body":
                chunks.append(msg.get("body", b""))

        asyncio.run(self.app(scope, receive, send))
        return _MiniResp(status, b"".join(chunks))


class _FakeCarrierCursor:
    def __init__(self, store):
        self.store = store
        self._rows = []

    def execute(self, sql, params=None):
        s = " ".join(sql.split()).lower()
        params = params or ()
        if s.startswith("select group_id, coalesce"):
            self._rows = list(self.store["zalo_groups"].values())
        elif s.startswith("select c.* from carriers c"):
            self._rows = list(self.store["carriers"].values())
        elif "from carrier_zalo_groups cz" in s and "any(%s)" in s:
            cids = set(params[0])
            out = []
            for row in self.store["links"]:
                if row["carrier_id"] in cids:
                    g = self.store["zalo_groups"].get(row["group_id"], {})
                    out.append({
                        "carrier_id": row["carrier_id"],
                        "group_id": row["group_id"],
                        "group_name": g.get("name") or row["group_name"] or row["group_id"],
                        "member_count": g.get("member_count"),
                    })
            self._rows = out
        elif "from carrier_zalo_groups cz" in s and "where cz.carrier_id = %s" in s:
            cid = int(params[0])
            out = []
            for row in self.store["links"]:
                if row["carrier_id"] == cid:
                    g = self.store["zalo_groups"].get(row["group_id"], {})
                    out.append({
                        "group_id": row["group_id"],
                        "group_name": g.get("name") or row["group_name"] or row["group_id"],
                        "member_count": g.get("member_count"),
                    })
            self._rows = out
        elif "select lower(trim(carrier_name)) as cname" in s:
            self._rows = [{"cname": k, "cnt": v} for k, v in self.store["order_counts"].items()]
        elif "select count(*) as cnt from orders" in s:
            key = (params[0] or "").strip().lower()
            self._rows = [{"cnt": self.store["order_counts"].get(key, 0)}]
        elif "select id from carriers where lower(trim(name)) = lower(trim(%s)) and id <> %s" in s:
            target = params[0].strip().lower()
            exclude = int(params[1])
            hits = [c for c in self.store["carriers"].values() if c["name"].strip().lower() == target and c["id"] != exclude]
            self._rows = [{"id": hits[0]["id"]}] if hits else []
        elif "select id from carriers where lower(trim(name)) = lower(trim(%s))" in s:
            target = params[0].strip().lower()
            hits = [c for c in self.store["carriers"].values() if c["name"].strip().lower() == target]
            self._rows = [{"id": hits[0]["id"]}] if hits else []
        elif s.startswith("select * from carriers where id = %s"):
            c = self.store["carriers"].get(int(params[0]))
            self._rows = [dict(c)] if c else []
        elif s.startswith("select id, name from carriers where id = %s"):
            c = self.store["carriers"].get(int(params[0]))
            self._rows = [{"id": c["id"], "name": c["name"]}] if c else []
        elif s.startswith("select id from carriers where id = %s"):
            c = self.store["carriers"].get(int(params[0]))
            self._rows = [{"id": c["id"]}] if c else []
        elif s.startswith("insert into carriers"):
            cid = self.store["next_id"]
            self.store["next_id"] += 1
            self.store["carriers"][cid] = {
                "id": cid,
                "code": params[0],
                "name": params[1],
                "contact_person": params[2],
                "phone": params[3],
                "email": params[4],
                "tax_code": params[5],
                "address": params[6],
                "note": params[7],
                "is_active": params[8],
            }
            self._rows = [{"id": cid}]
        elif s.startswith("update carriers"):
            cid = int(params[-1])
            c = self.store["carriers"][cid]
            c["code"], c["name"], c["contact_person"], c["phone"] = params[0], params[1], params[2], params[3]
            c["email"], c["tax_code"], c["address"], c["note"], c["is_active"] = params[4], params[5], params[6], params[7], params[8]
            self._rows = []
        elif s.startswith("delete from carrier_zalo_groups where carrier_id = %s"):
            cid = int(params[0])
            self.store["links"] = [x for x in self.store["links"] if x["carrier_id"] != cid]
            self._rows = []
        elif s.startswith("select group_id, name from zalo_oa_chat_groups where group_id = any(%s)"):
            gids = set(params[0])
            self._rows = [
                {"group_id": gid, "name": g["name"]}
                for gid, g in self.store["zalo_groups"].items()
                if gid in gids
            ]
        elif s.startswith("insert into carrier_zalo_groups"):
            cid, gid, gname = int(params[0]), params[1], params[2]
            self.store["links"] = [
                x for x in self.store["links"] if not (x["carrier_id"] == cid and x["group_id"] == gid)
            ]
            self.store["links"].append({"carrier_id": cid, "group_id": gid, "group_name": gname})
            self._rows = []
        elif s.startswith("delete from carriers where id = %s"):
            cid = int(params[0])
            self.store["carriers"].pop(cid, None)
            self.store["links"] = [x for x in self.store["links"] if x["carrier_id"] != cid]
            self._rows = []
        else:
            raise AssertionError(f"Unexpected SQL: {sql}")

    def fetchone(self):
        return self._rows[0] if self._rows else None

    def fetchall(self):
        return list(self._rows)

    def close(self):
        pass


class _FakeConn:
    def __init__(self, store):
        self.store = store

    def cursor(self):
        return _FakeCarrierCursor(self.store)

    def commit(self):
        pass

    def rollback(self):
        pass

    def close(self):
        pass


class CarriersModuleTests(unittest.TestCase):
    def setUp(self):
        self.role = "dispatcher"
        self.store = {
            "next_id": 2,
            "carriers": {
                1: {
                    "id": 1,
                    "code": "DV01",
                    "name": "Huy Hoàng",
                    "contact_person": "Anh Hoàng",
                    "phone": "0909111222",
                    "email": None,
                    "tax_code": None,
                    "address": None,
                    "note": None,
                    "is_active": True,
                }
            },
            "zalo_groups": {
                "g1": {"group_id": "g1", "name": "Nhóm Huy Hoàng 1", "member_count": 8, "status": "enabled"},
                "g2": {"group_id": "g2", "name": "Nhóm Huy Hoàng 2", "member_count": 12, "status": "enabled"},
            },
            "links": [{"carrier_id": 1, "group_id": "g1", "group_name": "Nhóm Huy Hoàng 1"}],
            "order_counts": {"huy hoàng": 109},
        }
        app = FastAPI()

        def fake_dispatch():
            if self.role not in ("admin", "manager", "dispatcher"):
                raise HTTPException(status_code=403, detail="Forbidden")
            return {"username": self.role, "roles": [self.role]}

        def fake_admin_or_manager():
            if self.role not in ("admin", "manager"):
                raise HTTPException(status_code=403, detail="Admin/Manager only")
            return {"username": self.role, "roles": [self.role]}

        register_carriers_routes(
            app,
            get_db=lambda: _FakeConn(self.store),
            require_dispatch_staff=fake_dispatch,
            require_admin_or_manager=fake_admin_or_manager,
        )
        self.client = _MiniClient(app)

    def test_normalize_zalo_groups_dedupes(self):
        p = CarrierPayload(
            name="Test",
            zalo_groups=[
                CarrierZaloGroupIn(group_id="g1", group_name=""),
                CarrierZaloGroupIn(group_id=" g1 ", group_name="Nhóm 1"),
                CarrierZaloGroupIn(group_id="g2", group_name="Nhóm 2"),
                CarrierZaloGroupIn(group_id="   ", group_name="Rỗng"),
            ],
        )
        res = _normalize_zalo_groups(p)
        self.assertEqual(res, [{"group_id": "g1", "group_name": "Nhóm 1"}, {"group_id": "g2", "group_name": "Nhóm 2"}])

    def test_crud_multi_zalo_groups_and_duplicate_name_guard(self):
        r_list = self.client.request("GET", "/api/v1/carriers")
        self.assertEqual(r_list.status_code, 200)
        items = r_list.json()
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0]["order_count"], 109)
        self.assertEqual(items[0]["zalo_group_ids"], ["g1"])

        # Chặn tự thêm nhóm Zalo OA chưa đồng bộ về hệ thống -> 400
        r_unsynced = self.client.request(
            "POST",
            "/api/v1/carriers",
            json_body={
                "code": "DV02",
                "name": "Nhật Khang",
                "zalo_groups": [{"group_id": "g_manual", "group_name": "Nhóm tự nhập"}],
            },
        )
        self.assertEqual(r_unsynced.status_code, 400)
        self.assertIn("chưa được đồng bộ", r_unsynced.json()["detail"])

        # Tạo mới với 2 nhóm Zalo OA đã đồng bộ
        r_create = self.client.request(
            "POST",
            "/api/v1/carriers",
            json_body={
                "code": "DV02",
                "name": "Nhật Khang",
                "phone": "0912345678",
                "zalo_groups": [
                    {"group_id": "g1", "group_name": "tên cũ"},
                    {"group_id": "g2", "group_name": "tên cũ 2"},
                ],
            },
        )
        self.assertEqual(r_create.status_code, 200)
        created = r_create.json()
        self.assertEqual(created["zalo_group_ids"], ["g1", "g2"])
        # Tên nhóm g1 được resolve từ zalo_oa_chat_groups
        g1 = next(g for g in created["zalo_groups"] if g["group_id"] == "g1")
        self.assertEqual(g1["group_name"], "Nhóm Huy Hoàng 1")

        # Chặn trùng tên không phân biệt hoa/thường
        r_dup = self.client.request("POST", "/api/v1/carriers", json_body={"name": "huy hoàng"})
        self.assertEqual(r_dup.status_code, 409)

        # Cập nhật sang 2 nhóm Zalo OA khác
        r_upd = self.client.request(
            "PUT",
            f"/api/v1/carriers/{created['id']}",
            json_body={
                "code": "DV02",
                "name": "Nhật Khang",
                "zalo_group_ids": ["g1", "g2"],
            },
        )
        self.assertEqual(r_upd.status_code, 200)
        self.assertEqual(r_upd.json()["zalo_group_ids"], ["g1", "g2"])

        # Điều phối không được xóa -> 403
        self.role = "dispatcher"
        r_del_403 = self.client.request("DELETE", f"/api/v1/carriers/{created['id']}")
        self.assertEqual(r_del_403.status_code, 403)

        # Quản lý được xóa -> 200
        self.role = "manager"
        r_del = self.client.request("DELETE", f"/api/v1/carriers/{created['id']}")
        self.assertEqual(r_del.status_code, 200)
        self.assertNotIn(created["id"], self.store["carriers"])


if __name__ == "__main__":
    unittest.main()
