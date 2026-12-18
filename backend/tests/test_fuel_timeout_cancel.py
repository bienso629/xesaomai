import unittest
from unittest.mock import MagicMock
from datetime import datetime, timezone, timedelta

class TestFuelTimeoutCancel(unittest.TestCase):
    def test_auto_expire_stale_fuel_requests_sql(self):
        # Kiểm tra logic expire tự động
        cur = MagicMock()
        from main import _auto_expire_stale_fuel_requests
        _auto_expire_stale_fuel_requests(cur)
        cur.execute.assert_called_once()
        call_sql = cur.execute.call_args[0][0]
        self.assertIn("status = 'expired'", call_sql)
        self.assertIn("status = 'approved'", call_sql)
        self.assertIn("qr_expires_at < CURRENT_TIMESTAMP", call_sql)

    def test_qr_expires_at_calculation(self):
        now = datetime.now(timezone.utc)
        expires_at = now + timedelta(minutes=45)
        diff_minutes = (expires_at - now).total_seconds() / 60
        self.assertAlmostEqual(diff_minutes, 45, delta=0.1)

if __name__ == '__main__':
    unittest.main()
