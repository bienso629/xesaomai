import sys
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

BACKEND_DIR = Path(__file__).resolve().parents[1]
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

import main as backend_main


class _FakeUpdateOrderCursor:
    def __init__(self, existing):
        self.existing = dict(existing)
        self.update_sql = None
        self.update_params = None
        self._one = None

    def execute(self, sql, params=None):
        s = " ".join(sql.split())
        sl = s.lower()
        params = params or ()
        if sl.startswith("select * from orders where id = %s"):
            self._one = dict(self.existing)
        elif sl.startswith("update orders set"):
            self.update_sql = s
            self.update_params = params
            updated = dict(self.existing)
            if "note = %s" in sl:
                set_part = s.split("SET ", 1)[1].split(" WHERE ", 1)[0]
                assignments = [part.strip() for part in set_part.split(",")]
                pidx = 0
                for a in assignments:
                    if "%s" in a:
                        col = a.split("=", 1)[0].strip()
                        updated[col] = params[pidx]
                        pidx += 1
            self._one = updated
        else:
            self._one = None

    def fetchone(self):
        return self._one

    def close(self):
        pass


class UpdateOrderNoteTests(unittest.TestCase):
    def _run_update(self, payload_dict, existing=None):
        existing = existing or {
            "id": 701,
            "order_code": "ORD-701",
            "status": "assigned",
            "note": "Ghi chú cũ",
        }
        cur = _FakeUpdateOrderCursor(existing)
        conn = MagicMock()
        conn.cursor.return_value = cur
        payload = backend_main.OrderUpdate(**payload_dict)
        dispatcher = {"username": "dieuphoi", "roles": ["dispatcher"]}
        with patch.object(backend_main, "get_db", return_value=conn):
            res = backend_main.update_order(701, payload, current_user=dispatcher)
        return res, cur

    def test_sets_and_trims_note(self):
        res, cur = self._run_update({"note": "  Giao buổi sáng  "})
        self.assertIn("note = %s", cur.update_sql)
        self.assertEqual(cur.update_params[0], "Giao buổi sáng")
        self.assertEqual(res["note"], "Giao buổi sáng")

    def test_clears_note_on_empty_or_null(self):
        for raw in ("   ", None):
            with self.subTest(raw=raw):
                res, cur = self._run_update({"note": raw})
                self.assertIn("note = %s", cur.update_sql)
                self.assertIsNone(cur.update_params[0])
                self.assertIsNone(res["note"])

    def test_omitting_note_preserves_existing_note(self):
        res, cur = self._run_update({"status": "in_progress"})
        self.assertNotIn("note = %s", cur.update_sql)
        self.assertEqual(res["note"], "Ghi chú cũ")


if __name__ == "__main__":
    unittest.main()
