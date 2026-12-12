import sys
import unittest
from pathlib import Path
from unittest.mock import MagicMock, patch

BACKEND_DIR = Path(__file__).resolve().parents[1]
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

import main as backend_main


class InspectionUnmonitorTests(unittest.TestCase):
    """Điều phối bấm "Bỏ Theo Dõi": API map 'unmonitored' -> 'none' (trở về trạng thái bình thường)."""

    def _make_record(self):
        return {
            "id": 1,
            "plate_number": "50H-000.00",
            "driver_id": 10,
            "flag_status": "monitored",
            "flag_reason": "theo doi",
        }

    def _run_review(self, flag_status):
        record = self._make_record()
        conn = MagicMock()
        cur = MagicMock()
        conn.cursor.return_value = cur
        # fetchone lần 1 (sau UPDATE) trả về bản ghi đã cập nhật trạng thái
        updated = dict(record, flag_status=("none" if flag_status == "unmonitored" else flag_status))
        cur.fetchone.return_value = updated
        review = backend_main.InspectionReview(flag_status=flag_status, flag_reason="n")
        user = {"id": 99, "roles": ["dispatcher"]}
        with patch.object(backend_main, "get_db", return_value=conn), \
             patch.object(backend_main, "log_driver_activity"), \
             patch.object(backend_main, "_emit_event"):
            result = backend_main.review_inspection(1, review, user)
        return cur, result

    def test_unmonitored_maps_to_none(self):
        cur, result = self._run_review("unmonitored")
        sql_params = cur.execute.call_args_list[0].args[1]
        self.assertEqual(sql_params[0], "none")
        self.assertEqual(result["flag_status"], "none")

    def test_monitored_kept_as_is(self):
        cur, _ = self._run_review("monitored")
        sql_params = cur.execute.call_args_list[0].args[1]
        self.assertEqual(sql_params[0], "monitored")

    def test_approved_kept_as_is(self):
        cur, _ = self._run_review("approved")
        sql_params = cur.execute.call_args_list[0].args[1]
        self.assertEqual(sql_params[0], "approved")


if __name__ == "__main__":
    unittest.main()
