import gzip
import json
import os
import sys
import threading
import time
import unittest
from datetime import date, datetime
from decimal import Decimal

os.environ.setdefault("UPLOAD_DIR", os.path.join(os.path.dirname(os.path.dirname(__file__)), "uploads"))
BACKEND_DIR = os.path.dirname(os.path.dirname(__file__))
if BACKEND_DIR not in sys.path:
    sys.path.insert(0, BACKEND_DIR)

from fastapi import FastAPI, Request
from fastapi.middleware.gzip import GZipMiddleware
from fastapi.testclient import TestClient

import microcache_module as mc


class TestMicroCache(unittest.TestCase):
    def setUp(self):
        mc.invalidate_microcache()

    def tearDown(self):
        mc.invalidate_microcache()

    def _make_app(self, counter: dict, ttl: float = 5.0):
        app = FastAPI()
        app.add_middleware(GZipMiddleware, minimum_size=1000, compresslevel=5)

        @app.middleware("http")
        async def _inv(request: Request, call_next):
            response = await call_next(request)
            if request.method in ("POST", "PUT", "PATCH", "DELETE") and response.status_code < 400:
                mc.invalidate_for_mutation_path(request.url.path)
            return response

        @app.get("/api/v1/orders")
        def orders(request: Request, role: str = "admin", uid: int = 1):
            key = ("driver", uid) if role == "driver" else ("all",)

            def _build():
                counter["calls"] += 1
                time.sleep(0.05)
                return [
                    {
                        "id": i,
                        "role": role,
                        "weight": Decimal("34.34"),
                        "created_at": datetime(2026, 12, 26, 9, 0, 0),
                        "day": date(2026, 12, 26),
                        "note": "phiếu giao hàng " * 10,
                    }
                    for i in range(25)
                ]

            return mc.cached_json_response(request, "orders", key, _build, ttl=ttl)

        @app.post("/api/v1/orders")
        def create_order():
            return {"ok": True}

        @app.post("/api/v1/orders/export-excel")
        def export_orders():
            return {"ok": True}

        @app.put("/api/v1/orders/1")
        def fail_update_order():
            from fastapi import HTTPException
            raise HTTPException(status_code=400, detail="bad")

        @app.post("/api/v1/auth/login")
        def login():
            return {"ok": True}

        @app.get("/api/v1/shifts/active")
        def shifts(request: Request):
            def _build():
                counter["shift_calls"] += 1
                return [{"id": 1, "name": "Ca sáng"}]

            return mc.cached_json_response(request, "shifts_active", ("all",), _build, ttl=ttl)

        return app

    def test_hit_miss_and_no_double_gzip(self):
        counter = {"calls": 0, "shift_calls": 0}
        client = TestClient(self._make_app(counter))

        r1 = client.get("/api/v1/orders", headers={"Accept-Encoding": "gzip"})
        self.assertEqual(r1.status_code, 200)
        self.assertEqual(r1.headers.get("X-MicroCache"), "MISS")
        self.assertEqual(r1.headers.get("Content-Encoding"), "gzip")
        data1 = r1.json()
        self.assertEqual(len(data1), 25)
        self.assertAlmostEqual(data1[0]["weight"], 34.34)
        self.assertEqual(data1[0]["day"], "2026-12-26")

        # Verify raw ASGI bytes were NOT double-gzipped
        raw_content = r1.headers.get("content-length")
        self.assertIsNotNone(raw_content)

        r2 = client.get("/api/v1/orders", headers={"Accept-Encoding": "gzip"})
        self.assertEqual(r2.status_code, 200)
        self.assertEqual(r2.headers.get("X-MicroCache"), "HIT")
        self.assertEqual(r2.headers.get("Content-Encoding"), "gzip")
        self.assertEqual(r2.json(), data1)
        self.assertEqual(counter["calls"], 1)

        # Client rejecting gzip receives plain JSON
        r3 = client.get("/api/v1/orders", headers={"Accept-Encoding": "identity"})
        self.assertEqual(r3.status_code, 200)
        self.assertEqual(r3.headers.get("X-MicroCache"), "HIT")
        self.assertIsNone(r3.headers.get("Content-Encoding"))
        self.assertEqual(r3.json(), data1)
        self.assertEqual(counter["calls"], 1)

    def test_single_flight_prevents_stampede(self):
        counter = {"calls": 0, "shift_calls": 0}
        app = self._make_app(counter)
        client = TestClient(app)
        results = []
        errors = []

        def _worker():
            try:
                resp = client.get("/api/v1/orders", headers={"Accept-Encoding": "gzip"})
                results.append((resp.status_code, resp.headers.get("X-MicroCache"), len(resp.json())))
            except Exception as exc:
                errors.append(exc)

        threads = [threading.Thread(target=_worker) for _ in range(6)]
        for t in threads:
            t.start()
        for t in threads:
            t.join()

        self.assertEqual(errors, [])
        self.assertEqual(len(results), 6)
        self.assertTrue(all(st == 200 and n == 25 for st, _, n in results))
        self.assertEqual(counter["calls"], 1)

    def test_role_isolation_and_small_payload(self):
        counter = {"calls": 0, "shift_calls": 0}
        client = TestClient(self._make_app(counter))

        r_admin = client.get("/api/v1/orders?role=admin&uid=1")
        r_drv1 = client.get("/api/v1/orders?role=driver&uid=10")
        r_drv2 = client.get("/api/v1/orders?role=driver&uid=20")
        self.assertEqual(r_admin.json()[0]["role"], "admin")
        self.assertEqual(r_drv1.json()[0]["role"], "driver")
        self.assertEqual(r_drv2.json()[0]["role"], "driver")
        self.assertEqual(counter["calls"], 3)

        r_shift = client.get("/api/v1/shifts/active", headers={"Accept-Encoding": "gzip"})
        self.assertEqual(r_shift.status_code, 200)
        self.assertIsNone(r_shift.headers.get("Content-Encoding"))
        self.assertEqual(r_shift.json(), [{"id": 1, "name": "Ca sáng"}])

    def test_invalidation_on_writes_and_skip_paths(self):
        counter = {"calls": 0, "shift_calls": 0}
        client = TestClient(self._make_app(counter))

        client.get("/api/v1/orders")
        client.get("/api/v1/shifts/active")
        self.assertEqual(counter["calls"], 1)
        self.assertEqual(counter["shift_calls"], 1)

        # Skipped paths do NOT invalidate
        client.post("/api/v1/orders/export-excel")
        client.post("/api/v1/auth/login")
        client.put("/api/v1/orders/1")  # 400 error -> must NOT invalidate
        self.assertEqual(client.get("/api/v1/orders").headers.get("X-MicroCache"), "HIT")
        self.assertEqual(client.get("/api/v1/shifts/active").headers.get("X-MicroCache"), "HIT")

        # Valid order write invalidates orders, NOT shifts
        client.post("/api/v1/orders")
        self.assertEqual(client.get("/api/v1/orders").headers.get("X-MicroCache"), "MISS")
        self.assertEqual(client.get("/api/v1/shifts/active").headers.get("X-MicroCache"), "HIT")
        self.assertEqual(counter["calls"], 2)
        self.assertEqual(counter["shift_calls"], 1)

    def test_ttl_expiration_and_none_request_compat(self):
        counter = {"calls": 0, "shift_calls": 0}
        client = TestClient(self._make_app(counter, ttl=0.12))

        self.assertEqual(client.get("/api/v1/shifts/active").headers.get("X-MicroCache"), "MISS")
        self.assertEqual(client.get("/api/v1/shifts/active").headers.get("X-MicroCache"), "HIT")
        time.sleep(0.16)
        self.assertEqual(client.get("/api/v1/shifts/active").headers.get("X-MicroCache"), "MISS")

        raw = mc.cached_json_response(None, "orders", ("x",), lambda: {"direct": True})
        self.assertEqual(raw, {"direct": True})

    def test_accepts_gzip_q_zero(self):
        raw = b'{"x":"' + b"a" * 1500 + b'"}'
        gz = gzip.compress(raw)
        self.assertEqual(len(json.loads(gzip.decompress(gz))), 1)

        class _FakeReq:
            def __init__(self, ae):
                self.headers = {"accept-encoding": ae}

        self.assertFalse(mc._accepts_gzip(_FakeReq("gzip;q=0")))
        self.assertTrue(mc._accepts_gzip(_FakeReq("br, gzip;q=0.8")))
        self.assertFalse(mc._accepts_gzip(_FakeReq("deflate")))

    def test_mutation_path_resolution(self):
        self.assertEqual(
            mc.resolve_invalidation_namespaces("/api/v1/inspection/submit"),
            ("inspections", "reports_summary"),
        )
        self.assertEqual(
            mc.resolve_invalidation_namespaces("/api/v1/inspections/12/review"),
            ("inspections", "reports_summary"),
        )
        self.assertEqual(
            mc.resolve_invalidation_namespaces("/api/v1/fuel-requests/5/review"),
            ("fuel_requests", "reports_summary"),
        )
        self.assertEqual(
            mc.resolve_invalidation_namespaces("/api/v1/fuel/confirm"),
            ("fuel_requests", "reports_summary"),
        )
        self.assertEqual(
            mc.resolve_invalidation_namespaces("/api/v1/zalo-oa/webhook"),
            ("orders", "reports_summary"),
        )
        self.assertEqual(
            mc.resolve_invalidation_namespaces("/api/v1/carriers/3"),
            mc.ALL_NAMESPACES,
        )
        self.assertEqual(
            mc.resolve_invalidation_namespaces("/api/v1/orders/export-excel"),
            (),
        )

    def test_invalidation_during_inflight_build_does_not_poison_cache(self):
        started = threading.Event()
        proceed = threading.Event()
        holder = {"value": "stale"}

        class _FakeReq:
            headers = {"accept-encoding": "identity"}

        def _slow_builder():
            started.set()
            proceed.wait(timeout=5.0)
            return {"v": holder["value"]}

        t = threading.Thread(
            target=lambda: mc.cached_json_response(_FakeReq(), "orders", ("race",), _slow_builder, ttl=10.0)
        )
        t.start()
        self.assertTrue(started.wait(timeout=2.0))
        holder["value"] = "fresh"
        mc.invalidate_microcache("orders")
        proceed.set()
        t.join(timeout=2.0)

        # Next read must NOT receive the stale value
        resp = mc.cached_json_response(_FakeReq(), "orders", ("race",), lambda: {"v": holder["value"]}, ttl=10.0)
        self.assertEqual(resp.headers.get("X-MicroCache"), "MISS")
        self.assertEqual(json.loads(resp.body), {"v": "fresh"})


if __name__ == "__main__":
    unittest.main()
