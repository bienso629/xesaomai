import json
import sys
import unittest
from datetime import datetime, timezone
from pathlib import Path
from unittest.mock import MagicMock, patch

BACKEND_DIR = Path(__file__).resolve().parents[1]
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

import main as backend_main


class DeliveryFourStepsAndZaloTests(unittest.TestCase):
    def test_normalize_order_photo_type_aliases(self):
        self.assertEqual(backend_main._normalize_order_photo_type("pump_before"), "pump_slip_before")
        self.assertEqual(backend_main._normalize_order_photo_type("factory_in"), "pump_slip_before")
        self.assertEqual(backend_main._normalize_order_photo_type("B1"), "pump_slip_before")

        self.assertEqual(backend_main._normalize_order_photo_type("weigh"), "weigh_slip")
        self.assertEqual(backend_main._normalize_order_photo_type("factory_out"), "weigh_slip")
        self.assertEqual(backend_main._normalize_order_photo_type("b2"), "weigh_slip")

        self.assertEqual(backend_main._normalize_order_photo_type("arrival"), "arrival_photo")
        self.assertEqual(backend_main._normalize_order_photo_type("site_arrival"), "arrival_photo")
        self.assertEqual(backend_main._normalize_order_photo_type("b3"), "arrival_photo")

        self.assertEqual(backend_main._normalize_order_photo_type("delivery"), "delivery_slip")
        self.assertEqual(backend_main._normalize_order_photo_type("delivery_done"), "delivery_slip")
        self.assertEqual(backend_main._normalize_order_photo_type("b4"), "delivery_slip")

    def test_strict_4_step_sequence_validation(self):
        empty_order = {
            "pump_slip_before_photo_url": None,
            "weigh_slip_photo_url": None,
            "arrival_photo_url": None,
            "delivery_slip_photo_url": None,
        }
        # B1 luôn hợp lệ trên đơn mới
        self.assertIsNone(backend_main._validate_delivery_step_sequence(empty_order, "pump_slip_before"))
        # B2, B3, B4 bị chặn khi chưa xong B1
        err_b2 = backend_main._validate_delivery_step_sequence(empty_order, "weigh_slip")
        self.assertIsNotNone(err_b2)
        self.assertIn("B1. Vào nhà máy", err_b2)

        err_b3 = backend_main._validate_delivery_step_sequence(empty_order, "arrival_photo")
        self.assertIsNotNone(err_b3)
        self.assertIn("B1. Vào nhà máy", err_b3)

        err_b4 = backend_main._validate_delivery_step_sequence(empty_order, "delivery_slip")
        self.assertIsNotNone(err_b4)
        self.assertIn("B1. Vào nhà máy", err_b4)

        # Sau B1 -> B2 hợp lệ, B1 chụp lại vẫn hợp lệ, B3 vẫn bị chặn
        after_b1 = {**empty_order, "pump_slip_before_photo_url": "/uploads/orders/b1.jpg"}
        self.assertIsNone(backend_main._validate_delivery_step_sequence(after_b1, "pump_slip_before"))
        self.assertIsNone(backend_main._validate_delivery_step_sequence(after_b1, "weigh_slip"))
        err_b3_after_b1 = backend_main._validate_delivery_step_sequence(after_b1, "arrival_photo")
        self.assertIsNotNone(err_b3_after_b1)
        self.assertIn("B2. Ra nhà máy", err_b3_after_b1)

        # Sau B2 -> B3 hợp lệ, B4 vẫn bị chặn
        after_b2 = {**after_b1, "weigh_slip_photo_url": "/uploads/orders/b2.jpg"}
        self.assertIsNone(backend_main._validate_delivery_step_sequence(after_b2, "arrival_photo"))
        err_b4_after_b2 = backend_main._validate_delivery_step_sequence(after_b2, "delivery_slip")
        self.assertIsNotNone(err_b4_after_b2)
        self.assertIn("B3. Đến công trình", err_b4_after_b2)

        # Sau B3 -> B4 hợp lệ
        after_b3 = {**after_b2, "arrival_photo_url": "/uploads/orders/b3.jpg"}
        self.assertIsNone(backend_main._validate_delivery_step_sequence(after_b3, "delivery_slip"))

        # Báo hỏng / sửa chữa không bị chặn bởi chuỗi giao hàng
        self.assertIsNone(backend_main._validate_delivery_step_sequence(empty_order, "breakdown"))
        self.assertIsNone(backend_main._validate_delivery_step_sequence(empty_order, "repair"))

    def test_geo_warning_does_not_block_when_out_of_radius(self):
        order = {
            "pickup_lat": 10.7769,
            "pickup_lng": 106.7009,
            "pickup_radius_m": 1500,
            "delivery_lat": 11.1234,
            "delivery_lng": 107.5678,
            "delivery_radius_m": 1500,
        }
        # Trong bán kính -> không có cảnh báo
        self.assertIsNone(
            backend_main._evaluate_order_photo_geo_warning(order, "pump_slip_before", 10.7770, 106.7010)
        )
        self.assertIsNone(
            backend_main._evaluate_order_photo_geo_warning(order, "arrival_photo", 11.1235, 107.5679)
        )
        # Vượt quá bán kính -> chỉ trả về chuỗi cảnh báo (không ném HTTPException)
        warn_b1 = backend_main._evaluate_order_photo_geo_warning(order, "pump_slip_before", 10.9000, 106.9000)
        self.assertIsNotNone(warn_b1)
        self.assertIn("vượt quá bán kính cho phép", warn_b1)

        warn_b2 = backend_main._evaluate_order_photo_geo_warning(order, "weigh_slip", 10.9000, 106.9000)
        self.assertIsNotNone(warn_b2)
        self.assertIn("vượt quá bán kính cho phép", warn_b2)

        warn_b3 = backend_main._evaluate_order_photo_geo_warning(order, "arrival_photo", 10.7770, 106.7010)
        self.assertIsNotNone(warn_b3)
        self.assertIn("vượt quá bán kính cho phép", warn_b3)

        warn_b4 = backend_main._evaluate_order_photo_geo_warning(order, "delivery_slip", 10.7770, 106.7010)
        self.assertIsNotNone(warn_b4)
        self.assertIn("vượt quá bán kính cho phép", warn_b4)

    def test_unified_zalo_message_for_all_4_steps(self):
        order = {
            "id": 999,
            "order_code": "5010654848",
            "assigned_vehicle_plate": "50H-449.66",
            "customer_code": "KH-SAOMAI",
            "product_detail": "Xi măng PCB40 rời",
            "pickup_address": "Nhà máy Xi măng Nghi Sơn",
            "delivery_address": "Công trình Cầu Mỹ Thuận",
        }
        ts = datetime(2026, 11, 24, 3, 15, tzinfo=timezone.utc)  # 10:15 GMT+7

        msg_b1 = backend_main._format_order_step_zalo_message(
            order,
            "pump_slip_before",
            "Nguyễn Văn A",
            customer_name="Công ty Đại Á Châu",
            product_name="Xi măng rời",
            odo_km=125480,
            event_time=ts,
        )
        self.assertIn("[CẬP NHẬT GIAO HÀNG - B1. Vào nhà máy]", msg_b1)
        self.assertIn("Đồng hồ taplo", msg_b1)
        self.assertIn("125.480 km", msg_b1)
        self.assertIn("10:15 24/11/2026", msg_b1)

        msg_b2 = backend_main._format_order_step_zalo_message(
            order,
            "weigh_slip",
            "Nguyễn Văn A",
            tonnage=32.5,
            slip_code="PC-8821",
            event_time=ts,
        )
        self.assertIn("[CẬP NHẬT GIAO HÀNG - B2. Ra nhà máy]", msg_b2)
        self.assertIn("Phiếu cân", msg_b2)
        self.assertIn("32.5 tấn", msg_b2)
        self.assertIn("PC-8821", msg_b2)

        msg_b3 = backend_main._format_order_step_zalo_message(
            order,
            "arrival_photo",
            "Nguyễn Văn A",
            odo_km=125620,
            event_time=ts,
        )
        self.assertIn("[CẬP NHẬT GIAO HÀNG - B3. Đến công trình]", msg_b3)
        self.assertIn("Đồng hồ taplo", msg_b3)
        self.assertIn("125.620 km", msg_b3)

        msg_b4 = backend_main._format_order_step_zalo_message(
            order,
            "delivery_slip",
            "Nguyễn Văn A",
            note="Khách đã ký nhận đủ",
            event_time=ts,
        )
        self.assertIn("[CẬP NHẬT GIAO HÀNG - B4. Giao hàng xong]", msg_b4)
        self.assertIn("Biên bản giao hàng", msg_b4)
        self.assertIn("Khách đã ký nhận đủ", msg_b4)

    def test_zalo_order_push_is_disabled_by_default(self):
        self.assertFalse(backend_main.ZALO_OA_ORDER_PUSH_ENABLED)

    def test_zalo_oa_connection_switch_defaults_off_and_blocks_when_disabled(self):
        self.assertFalse(backend_main._parse_bool_setting(None, default=False))
        self.assertFalse(backend_main._parse_bool_setting("false", default=False))
        self.assertTrue(backend_main._parse_bool_setting("true", default=False))
        self.assertTrue(backend_main._parse_bool_setting("1", default=False))

        # Khi công tắc kết nối Zalo OA đang TẮT -> _require_zalo_oa_enabled ném HTTP 403
        with patch.object(backend_main, "_is_zalo_oa_enabled", return_value=False):
            with self.assertRaises(backend_main.HTTPException) as ctx:
                backend_main._require_zalo_oa_enabled()
            self.assertEqual(ctx.exception.status_code, 403)
            self.assertIn("Cấu hình Zalo OA", ctx.exception.detail)

        # Khi công tắc kết nối Zalo OA đang BẬT -> cho phép đi tiếp
        with patch.object(backend_main, "_is_zalo_oa_enabled", return_value=True):
            backend_main._require_zalo_oa_enabled()

    def test_zalo_oa_config_role_guard_allows_only_admin_manager_dispatcher(self):
        for role in ("admin", "manager", "dispatcher"):
            user = {"username": f"user_{role}", "roles": [role]}
            self.assertEqual(backend_main.require_dispatch_staff(user), user)

        for denied_role in ("driver", "mechanic", "viewer"):
            denied_user = {"username": f"user_{denied_role}", "roles": [denied_role]}
            with self.assertRaises(backend_main.HTTPException) as ctx:
                backend_main.require_dispatch_staff(denied_user)
            self.assertEqual(ctx.exception.status_code, 403)

    def test_zalo_group_messaging_strictly_blocked_when_connection_off(self):
        # 1. Helper _zalo_send_group_photo_message không gọi Zalo API khi công tắc đang tắt
        with patch.object(backend_main, "_is_zalo_oa_enabled", return_value=False), \
             patch.object(backend_main.requests, "post") as post_mock:
            res = backend_main._zalo_send_group_photo_message(
                "grp_01",
                "Test message",
                image_url="https://saomai-api.type.vn/uploads/orders/b1.jpg",
            )
            self.assertFalse(res["ok"])
            self.assertTrue(res.get("disabled"))
            self.assertIn("không thể gửi tin nhắn lên nhóm Zalo OA", res["error"])
            post_mock.assert_not_called()

        # 2. Endpoint POST /api/v1/zalo-oa/chat-groups/{group_id}/message trả 403 khi tắt
        staff = {"username": "admin", "roles": ["admin"]}
        body = backend_main.ZaloGroupMessageIn(text="Xin chào nhóm")
        with patch.object(backend_main, "_is_zalo_oa_enabled", return_value=False), \
             patch.object(backend_main.requests, "post") as post_mock:
            with self.assertRaises(backend_main.HTTPException) as ctx:
                backend_main.zalo_oa_send_group_message("grp_01", body, current_user=staff)
            self.assertEqual(ctx.exception.status_code, 403)
            self.assertIn("không thể gửi tin nhắn lên nhóm Zalo OA", ctx.exception.detail)
            post_mock.assert_not_called()

        # 3. Endpoint POST /api/v1/orders/{order_id}/zalo-resend trả 403 khi tắt kết nối
        resend_body = backend_main.OrderZaloResendRequest(photo_type="pump_slip_before")
        with patch.object(backend_main, "_is_zalo_oa_enabled", return_value=False), \
             patch.object(backend_main.requests, "post") as post_mock:
            with self.assertRaises(backend_main.HTTPException) as ctx:
                backend_main.resend_order_step_to_zalo(101, resend_body, current_user=staff)
            self.assertEqual(ctx.exception.status_code, 403)
            self.assertIn("không thể gửi tin nhắn lên nhóm Zalo OA", ctx.exception.detail)
            post_mock.assert_not_called()

        # 4. Worker nền _dispatch_order_step_zalo_background không spawn thread và không gửi khi tắt
        with patch.object(backend_main, "_is_zalo_oa_enabled", return_value=False), \
             patch.object(backend_main, "_update_order_zalo_push_result") as upd_mock, \
             patch.object(backend_main.threading, "Thread") as thread_mock:
            backend_main._dispatch_order_step_zalo_background(
                order_id=101,
                ptype="pump_slip_before",
                group_id="grp_01",
                group_name="Nhóm A",
                message_text="Hello",
                image_url="https://saomai-api.type.vn/uploads/orders/b1.jpg",
            )
            thread_mock.assert_not_called()
            upd_mock.assert_called_once()
            self.assertEqual(upd_mock.call_args.args[2], "skipped_disabled")

    def test_zalo_send_group_photo_message_media_and_fallback(self):
        mock_ok = MagicMock()
        mock_ok.json.return_value = {"error": 0, "message": "Success", "data": {"message_id": "m1"}}

        with patch.object(backend_main, "_is_zalo_oa_enabled", return_value=True), \
             patch.object(backend_main, "_zalo_access_token", return_value="tok_123"), \
             patch.object(backend_main, "_zalo_appsecret_proof", return_value="proof_xyz"), \
             patch.object(backend_main.requests, "post", return_value=mock_ok) as post_mock:
            res = backend_main._zalo_send_group_photo_message(
                "grp_01",
                "[CẬP NHẬT GIAO HÀNG - B1. Vào nhà máy]",
                image_url="https://saomai-api.type.vn/uploads/orders/b1.jpg",
            )
            self.assertTrue(res["ok"])
            self.assertEqual(res["mode"], "media")
            sent_body = json.loads(post_mock.call_args.kwargs["data"])
            self.assertEqual(sent_body["recipient"]["group_id"], "grp_01")
            self.assertEqual(sent_body["message"]["attachment"]["payload"]["template_type"], "media")
            self.assertEqual(
                sent_body["message"]["attachment"]["payload"]["elements"][0]["url"],
                "https://saomai-api.type.vn/uploads/orders/b1.jpg",
            )

        # Kiểm tra cơ chế fallback text kèm link ảnh khi Zalo từ chối media attachment
        mock_media_err = MagicMock()
        mock_media_err.json.return_value = {"error": -201, "message": "Invalid image url"}
        mock_fb_ok = MagicMock()
        mock_fb_ok.json.return_value = {"error": 0, "message": "Success"}
        with patch.object(backend_main, "_is_zalo_oa_enabled", return_value=True), \
             patch.object(backend_main, "_zalo_access_token", return_value="tok_123"), \
             patch.object(backend_main, "_zalo_appsecret_proof", return_value="proof_xyz"), \
             patch.object(backend_main.requests, "post", side_effect=[mock_media_err, mock_fb_ok]):
            res_fb = backend_main._zalo_send_group_photo_message(
                "grp_01",
                "Test caption",
                image_url="https://saomai-api.type.vn/uploads/orders/b2.jpg",
            )
            self.assertTrue(res_fb["ok"])
            self.assertEqual(res_fb["mode"], "text_fallback")


if __name__ == "__main__":
    unittest.main()
