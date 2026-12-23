import os
import shutil
import sys
import unittest
from datetime import datetime, timedelta, timezone
from unittest.mock import MagicMock, patch

from PIL import Image

BACKEND_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if BACKEND_DIR not in sys.path:
    sys.path.insert(0, BACKEND_DIR)

import slip_watermark_module as swm
import main as backend_main


class TestSlipWatermark(unittest.TestCase):
    def setUp(self):
        self.tmp_dir = os.path.join(BACKEND_DIR, "_tmp_test_wm_uploads")
        self.orders_dir = os.path.join(self.tmp_dir, "orders")
        os.makedirs(self.orders_dir, exist_ok=True)

    def tearDown(self):
        if os.path.exists(self.tmp_dir):
            shutil.rmtree(self.tmp_dir, ignore_errors=True)

    def test_format_helpers_and_tonnage_resolution(self):
        self.assertEqual(swm.format_vn_tonnage_label(34.32), "34,32 tấn (34.320 kg)")
        self.assertEqual(swm.format_vn_tonnage_label(30.0), "30 tấn (30.000 kg)")
        self.assertEqual(swm.format_vn_tonnage_label(None), "Chưa xác định")

        self.assertEqual(
            swm.format_gps_label(10.7769, 106.7009, 12.4),
            "10.776900, 106.700900 (±12 m)",
        )
        self.assertEqual(
            swm.format_gps_label(10.7769, 106.7009, None),
            "10.776900, 106.700900",
        )
        self.assertEqual(swm.format_gps_label(0.0, 0.0, 10.0), "Chưa có tọa độ")
        self.assertEqual(swm.format_gps_label(None, 106.7), "Chưa có tọa độ")

        # Ưu tiên OCR B4 -> weigh_slip_tonnage (chuẩn hóa kg > 500) -> cargo_weight_tons
        self.assertEqual(
            swm.resolve_delivery_slip_tonnage_tons(
                ocr_extracted={"readable": True, "net_weight_tons": 34.32},
                weigh_slip_tonnage=35.0,
                cargo_weight_tons=30.0,
            ),
            34.32,
        )
        self.assertEqual(
            swm.resolve_delivery_slip_tonnage_tons(
                ocr_extracted={"readable": False},
                weigh_slip_tonnage=34150.0,
                cargo_weight_tons=30.0,
            ),
            34.15,
        )
        self.assertEqual(
            swm.resolve_delivery_slip_tonnage_tons(
                ocr_extracted=None,
                weigh_slip_tonnage=None,
                cargo_weight_tons=32.5,
            ),
            32.5,
        )

        # Kiểm tra định dạng thời điểm giao hàng (UTC -> +07, +07 không bị cộng đúp, fallback OCR)
        tz_vn = timezone(timedelta(hours=7))
        self.assertEqual(
            swm.format_delivered_at_label(datetime(2026, 12, 22, 7, 15, tzinfo=timezone.utc)),
            "14:15 22/12/2026",
        )
        self.assertEqual(
            swm.format_delivered_at_label(datetime(2026, 12, 22, 14, 15, tzinfo=tz_vn)),
            "14:15 22/12/2026",
        )
        self.assertEqual(
            swm.format_delivered_at_label(
                None,
                ocr_extracted={"readable": True, "slip_date": "22/12/2026", "weigh_out_time": "08:30:10"},
            ),
            "08:30:10 22/12/2026",
        )
        self.assertEqual(swm.format_delivered_at_label(None), "Chưa xác định")

        # Kiểm tra ưu tiên Địa chỉ giao (order -> fallback OCR nếu trống/giữ chỗ)
        self.assertEqual(
            swm.resolve_delivery_address(
                order_delivery_address="Đức Linh L.Đồng - X. Đức Linh",
                ocr_extracted={"readable": True, "delivery_address": "Bình Thuận, Bình Thuận"},
            ),
            "Đức Linh L.Đồng - X. Đức Linh",
        )
        self.assertEqual(
            swm.resolve_delivery_address(
                order_delivery_address="Chờ cập nhật điểm giao",
                ocr_extracted={"readable": True, "delivery_address": "KCN Công Nghệ Cao Long Thành"},
            ),
            "KCN Công Nghệ Cao Long Thành",
        )
        self.assertIsNone(swm.resolve_delivery_address(order_delivery_address="", ocr_extracted=None))

    def test_watermark_appends_footer_preserves_original_and_handles_narrow_images(self):
        for w, h in ((360, 240), (640, 480), (1600, 1200)):
            src = os.path.join(self.orders_dir, f"slip_{w}.jpg")
            im = Image.new("RGB", (w, h), (245, 245, 245))
            im.save(src, format="JPEG", quality=95)
            orig_bytes = open(src, "rb").read()

            info = swm.watermark_delivery_slip_image(
                src,
                tonnage_tons=34.32,
                delivered_at=datetime(2026, 12, 22, 14, 21, tzinfo=timezone(timedelta(hours=7))),
                gps_lat=10.776912,
                gps_lng=106.700934,
                gps_accuracy=14.2,
                delivery_address="Xuân PĐ (HĐH BD / H-40CN) - KCN Đất Cuốc, Tân Uyên, Bình Dương",
            )
            self.assertEqual(info["delivered_at_label"], "14:21 22/12/2026")
            self.assertIn("KCN Đất Cuốc", info["address_label"])
            self.assertTrue(os.path.isfile(info["output_path"]))
            self.assertTrue(info["output_path"].endswith(f"slip_{w}_zalo_wm.jpg"))
            # Ảnh gốc tuyệt đối không bị ghi đè
            self.assertEqual(open(src, "rb").read(), orig_bytes)
            # Canvas chỉ mở rộng xuống dưới để không che bất kỳ điểm ảnh nào của phiếu
            self.assertEqual(info["width"], w)
            self.assertGreater(info["height"], h)
            with Image.open(info["output_path"]) as out_im:
                # Kiểm tra pixel góc trên của dải footer có vạch nhấn màu amber (#F5A400)
                accent_px = out_im.getpixel((w // 2, h + 1))
                self.assertGreater(accent_px[0], 200)
                self.assertGreater(accent_px[1], 130)
                self.assertLess(accent_px[2], 60)

    def test_resolve_local_upload_file_blocks_traversal(self):
        valid = os.path.join(self.orders_dir, "ok.jpg")
        with open(valid, "wb") as f:
            f.write(b"abc")
        self.assertEqual(
            swm.resolve_local_upload_file(self.tmp_dir, "/uploads/orders/ok.jpg"),
            os.path.realpath(valid),
        )
        self.assertIsNone(swm.resolve_local_upload_file(self.tmp_dir, "/uploads/../../etc/passwd"))
        self.assertIsNone(swm.resolve_local_upload_file(self.tmp_dir, "https://cdn.example.com/a.jpg"))

    def test_dispatch_step4_runs_ocr_on_clean_photo_then_sends_watermarked_url(self):
        src = os.path.join(self.orders_dir, "order_999_delivery_slip.jpg")
        Image.new("RGB", (640, 480), (250, 250, 250)).save(src, format="JPEG", quality=92)

        cur = MagicMock()
        cur.fetchone.return_value = {
            "delivery_slip_time": datetime(2026, 12, 22, 7, 25, tzinfo=timezone.utc),
            "delivery_slip_gps_captured_at": None,
            "delivery_slip_gps_lat": 10.823099,
            "delivery_slip_gps_lng": 106.629664,
            "delivery_slip_gps_accuracy": 9.8,
            "delivery_address": "Đức Linh L.Đồng - X. Đức Linh",
            "weigh_slip_tonnage": 34.0,
            "cargo_weight_tons": 30.0,
            "delivery_slip_ocr_json": None,
        }
        conn = MagicMock()
        conn.cursor.return_value = cur

        fake_ocr = {
            "success": True,
            "readable": True,
            "summary": "KL 34,32 tấn",
            "zalo_section": "--- OCR ---\n- Net: 34,32 tấn",
            "extracted": {
                "readable": True,
                "net_weight_tons": 34.32,
                "net_weight_kg": 34320.0,
            },
        }

        class _SyncThread:
            def __init__(self, target, daemon=True):
                self._target = target

            def start(self):
                self._target()

        with patch.object(backend_main, "UPLOAD_DIR", self.tmp_dir), \
             patch.object(backend_main, "_is_zalo_oa_enabled", return_value=True), \
             patch.object(backend_main.threading, "Thread", _SyncThread), \
             patch.object(backend_main, "get_db", return_value=conn), \
             patch.object(backend_main, "run_order_slip_ocr", return_value=fake_ocr) as ocr_mock, \
             patch.object(backend_main, "_save_order_slip_ocr_result"), \
             patch.object(
                 backend_main,
                 "_zalo_send_group_photo_message",
                 return_value={"ok": True, "mode": "media"},
             ) as send_mock, \
             patch.object(backend_main, "_update_order_zalo_push_result"):
            backend_main._dispatch_order_step_zalo_background(
                order_id=999,
                ptype="delivery_slip",
                group_id="614a90dc56b3bfede6a2",
                group_name="TEST GỬI ẢNH",
                message_text="B4 done",
                image_url="https://saomai-api.type.vn/uploads/orders/order_999_delivery_slip.jpg",
                photo_path="/uploads/orders/order_999_delivery_slip.jpg",
                plate_number="50H-891.21",
                order_code="SM-999",
                actor="Tài xế A",
            )

        # OCR luôn đọc ảnh gốc sạch trước
        self.assertEqual(ocr_mock.call_args.kwargs["photo_url"], "/uploads/orders/order_999_delivery_slip.jpg")
        # Ảnh đẩy Zalo OA là bản sao đã watermark có đuôi _zalo_wm.jpg
        sent_url = send_mock.call_args.kwargs["image_url"]
        self.assertIn("/uploads/orders/order_999_delivery_slip_zalo_wm.jpg?v=", sent_url)
        wm_file = os.path.join(self.orders_dir, "order_999_delivery_slip_zalo_wm.jpg")
        self.assertTrue(os.path.isfile(wm_file))
        with Image.open(wm_file) as im_wm:
            self.assertEqual(im_wm.size[0], 640)
            self.assertGreater(im_wm.size[1], 480)

    def test_resend_step4_also_sends_watermarked_image_url(self):
        src = os.path.join(self.orders_dir, "b4_904.jpg")
        Image.new("RGB", (640, 480), (240, 240, 240)).save(src, format="JPEG", quality=92)

        staff = {"username": "admin", "full_name": "Quản trị", "roles": ["admin"]}
        ord_row = {
            "id": 904,
            "order_code": "SM-904",
            "assigned_vehicle_plate": "50H-882.60",
            "driver_name": "Lê Văn Tùng",
            "product_name": "Tro bay",
            "delivery_slip_photo_url": "/uploads/orders/b4_904.jpg",
            "delivery_slip_time": datetime(2026, 12, 22, 7, 30, tzinfo=timezone.utc),
            "delivery_slip_note": "Đã giao đủ",
            "delivery_slip_gps_captured_at": None,
            "delivery_slip_gps_lat": 10.678901,
            "delivery_slip_gps_lng": 107.123456,
            "delivery_slip_gps_accuracy": 11.0,
            "delivery_address": "Đồng Tâm (La Gi / I.EF) - P. La Gi, Lâm Đồng",
            "weigh_slip_tonnage": 33.88,
            "delivery_slip_ocr_json": {"readable": True, "net_weight_tons": 33.88},
        }
        cur = MagicMock()
        cur.fetchone.return_value = ord_row
        conn = MagicMock()
        conn.cursor.return_value = cur

        with patch.object(backend_main, "UPLOAD_DIR", self.tmp_dir), \
             patch.object(backend_main, "_is_zalo_oa_enabled", return_value=True), \
             patch.object(backend_main, "get_db", return_value=conn), \
             patch.object(
                 backend_main,
                 "_resolve_order_zalo_group",
                 return_value={"group_id": "g1", "group_name": "G1", "customer_name": "KH"},
             ), \
             patch.object(
                 backend_main,
                 "_zalo_send_group_photo_message",
                 return_value={"ok": True, "mode": "media"},
             ) as send_mock, \
             patch.object(backend_main, "_update_order_zalo_push_result"):
            resp = backend_main.resend_order_step_to_zalo(
                904,
                backend_main.OrderZaloResendRequest(photo_type="delivery_slip"),
                current_user=staff,
            )

        self.assertTrue(resp["success"])
        self.assertIn("/uploads/orders/b4_904_zalo_wm.jpg?v=", send_mock.call_args.kwargs["image_url"])


if __name__ == "__main__":
    unittest.main()
