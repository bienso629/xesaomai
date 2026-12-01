import json
import sys
import unittest
from datetime import datetime, timezone
from io import BytesIO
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

    def test_zalo_order_push_routes_to_test_group_override(self):
        self.assertTrue(backend_main.ZALO_OA_ORDER_PUSH_ENABLED)
        self.assertEqual(backend_main.ZALO_OA_ORDER_TEST_GROUP_ID, "614a90dc56b3bfede6a2")
        self.assertEqual(backend_main.ZALO_OA_ORDER_TEST_GROUP_NAME, "TEST GỬI ẢNH")

        mock_cur = MagicMock()
        order_with_real_group = {
            "id": 1001,
            "customer_code": "KH-REAL",
            "customer_group_id": "grp_real_customer_999",
        }
        # Khi bật override nhóm test -> LUÔN ép gửi về nhóm TEST GỬI ẢNH, giữ nguyên tên khách hàng
        with patch.object(
            backend_main,
            "_lookup_customer_zalo_info",
            return_value={
                "group_id": "grp_real_customer_999",
                "group_name": "NHÓM KHÁCH THẬT",
                "customer_name": "Công ty Khách Thật",
            },
        ):
            resolved = backend_main._resolve_order_zalo_group(mock_cur, order_with_real_group)
        self.assertEqual(resolved["group_id"], "614a90dc56b3bfede6a2")
        self.assertEqual(resolved["group_name"], "TEST GỬI ẢNH")
        self.assertEqual(resolved["customer_name"], "Công ty Khách Thật")
        self.assertTrue(resolved.get("is_test_override"))

        # Khi tắt override nhóm test (để rỗng) -> quay lại gửi đúng nhóm thật của đơn/khách hàng
        with patch.object(backend_main, "ZALO_OA_ORDER_TEST_GROUP_ID", ""), \
             patch.object(
                 backend_main,
                 "_lookup_customer_zalo_info",
                 return_value={
                     "group_id": "grp_real_customer_999",
                     "group_name": "NHÓM KHÁCH THẬT",
                     "customer_name": "Công ty Khách Thật",
                 },
             ):
            resolved_prod = backend_main._resolve_order_zalo_group(mock_cur, order_with_real_group)
        self.assertEqual(resolved_prod["group_id"], "grp_real_customer_999")
        self.assertEqual(resolved_prod["group_name"], "NHÓM KHÁCH THẬT")
        self.assertFalse(resolved_prod.get("is_test_override", False))

    def test_submit_order_attachment_pushes_all_4_steps_to_test_group(self):
        driver = {"id": 57, "username": "taixe_test", "full_name": "Kim Vết", "roles": ["driver"]}
        base_order = {
            "id": 888,
            "order_code": "SM-TEST-888",
            "assigned_vehicle_plate": "50H-449.66",
            "customer_code": "KH-SONADEZI",
            "customer_group_id": "grp_real_should_not_receive",
            "product_id": None,
            "product_detail": "Xi măng PCB40 rời",
            "pickup_address": "Nhà máy Xi măng Nghi Sơn",
            "delivery_address": "Công trình Cầu Mỹ Thuận",
            "pickup_lat": 10.7769,
            "pickup_lng": 106.7009,
            "pickup_radius_m": 2000,
            "delivery_lat": 10.7769,
            "delivery_lng": 106.7009,
            "delivery_radius_m": 2000,
            "status": "assigned",
            "pump_slip_before_photo_url": None,
            "weigh_slip_photo_url": None,
            "arrival_photo_url": None,
            "delivery_slip_photo_url": None,
        }
        steps_spec = [
            ("pump_slip_before", "pump_slip_before_photo_url", "/uploads/orders/b1.jpg", "B1. Vào nhà máy", {"odo_km": 125480}),
            ("weigh_slip", "weigh_slip_photo_url", "/uploads/orders/b2.jpg", "B2. Ra nhà máy", {"tonnage": 31.5, "slip_code": "PC-01"}),
            ("arrival_photo", "arrival_photo_url", "/uploads/orders/b3.jpg", "B3. Đến công trình", {"odo_km": 125620}),
            ("delivery_slip", "delivery_slip_photo_url", "/uploads/orders/b4.jpg", "B4. Giao hàng xong", {"note": "Đã giao đủ"}),
        ]

        current_state = dict(base_order)
        for ptype, photo_col, saved_rel, expected_title, extra_kwargs in steps_spec:
            next_state = {
                **current_state,
                photo_col: saved_rel,
                "status": "completed" if ptype == "delivery_slip" else "in_progress",
            }
            cur = MagicMock()
            cur.fetchone.side_effect = [dict(current_state), dict(next_state)]
            conn = MagicMock()
            conn.cursor.return_value = cur

            payload = backend_main.OrderAttachmentSubmit(
                photo_type=ptype,
                photo_base64=saved_rel,
                gps_lat=10.7769,
                gps_lng=106.7009,
                gps_accuracy=10.0,
                **extra_kwargs,
            )
            with patch.object(backend_main, "get_db", return_value=conn), \
                 patch.object(backend_main, "_save_order_photo", return_value=saved_rel), \
                 patch.object(
                     backend_main,
                     "_lookup_customer_zalo_info",
                     return_value={
                         "group_id": "grp_real_should_not_receive",
                         "group_name": "KHÁCH THẬT",
                         "customer_name": "Công ty Sonadezi",
                     },
                 ), \
                 patch.object(backend_main, "_dispatch_order_step_zalo_background") as dispatch_mock, \
                 patch.object(backend_main, "log_driver_activity"):
                backend_main.submit_order_attachment(888, payload, current_user=driver)

            dispatch_mock.assert_called_once()
            kw = dispatch_mock.call_args.kwargs
            self.assertEqual(kw["order_id"], 888)
            self.assertEqual(kw["ptype"], ptype)
            self.assertEqual(kw["group_id"], "614a90dc56b3bfede6a2")
            self.assertEqual(kw["group_name"], "TEST GỬI ẢNH")
            self.assertTrue(kw["image_url"].endswith(saved_rel))
            self.assertIn(expected_title, kw["message_text"])
            self.assertIn("Công ty Sonadezi", kw["message_text"])
            current_state = next_state

        # Ảnh báo hỏng (breakdown) KHÔNG được đẩy sang nhóm Zalo giao hàng
        cur_bd = MagicMock()
        cur_bd.fetchone.side_effect = [dict(base_order), dict(base_order)]
        conn_bd = MagicMock()
        conn_bd.cursor.return_value = cur_bd
        bd_payload = backend_main.OrderAttachmentSubmit(
            photo_type="breakdown",
            photo_base64="/uploads/orders/bd.jpg",
            note="Xì lốp",
            gps_lat=10.7769,
            gps_lng=106.7009,
            gps_accuracy=10.0,
        )
        with patch.object(backend_main, "get_db", return_value=conn_bd), \
             patch.object(backend_main, "_save_order_photo", return_value="/uploads/orders/bd.jpg"), \
             patch.object(backend_main, "_dispatch_order_step_zalo_background") as dispatch_mock, \
             patch.object(backend_main, "log_driver_activity"):
            backend_main.submit_order_attachment(888, bd_payload, current_user=driver)
        dispatch_mock.assert_not_called()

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

    def test_orders_export_excel_contains_full_order_and_customer_info(self):
        import openpyxl

        orders = [
            {
                "id": 462,
                "order_code": "7201358269",
                "factory_code": "NM-001",
                "created_at": datetime(2026, 11, 25, 2, 10, tzinfo=timezone.utc),
                "status": "in_progress",
                "customer_code": "KH-SONADEZI",
                "customer_group_id": "grp_sonadezi",
                "product_name": "Xi măng rời",
                "product_detail": "Easy Flow",
                "cargo_weight_tons": 30.0,
                "pickup_address": "In_Thị Vải - Tân Thành, Bà Rịa",
                "delivery_address": "Nghĩa Thành",
                "transport_type": "INTERNAL",
                "carrier_name": "",
                "assigned_vehicle_plate": "50H-449.66",
                "driver_name": "Nguyễn Văn Thảo",
                "driver_phone": "0972840341",
                "pump_slip_before_time": datetime(2026, 11, 25, 2, 30, tzinfo=timezone.utc),
                "pump_slip_before_odo_km": 125480.0,
                "weigh_slip_time": datetime(2026, 11, 25, 3, 5, tzinfo=timezone.utc),
                "weigh_slip_code": "PC-991",
                "weigh_slip_tonnage": 31.25,
                "arrival_photo_time": datetime(2026, 11, 25, 5, 0, tzinfo=timezone.utc),
                "arrival_photo_odo_km": 125610.0,
                "delivery_slip_time": datetime(2026, 11, 25, 6, 15, tzinfo=timezone.utc),
                "delivery_slip_note": "Đã ký nhận đủ",
                "has_breakdown": False,
            },
            {
                "id": 459,
                "order_code": "7201358190",
                "factory_code": "NM-002",
                "created_at": datetime(2026, 11, 25, 1, 0, tzinfo=timezone.utc),
                "status": "assigned",
                "customer_code": "",
                "customer_group_id": "grp_fecon",
                "product_name": "Xi măng rời",
                "product_detail": "PCB40",
                "cargo_weight_tons": 28.5,
                "pickup_address": "In_H.Phước - Hiệp Phước",
                "delivery_address": "Fecon Hòa Phát",
                "transport_type": "RENTAL",
                "carrier_name": "Huy Hoàng",
                "assigned_vehicle_plate": "50H-900.41",
                "driver_name": "",
                "driver_phone": "",
                "has_breakdown": True,
                "breakdown_status": "reported",
                "breakdown_reason": "Nứt lốp sau",
            },
        ]
        customers = [
            {
                "id": 10,
                "code": "KH-SONADEZI",
                "name": "Công ty Sonadezi An Bình",
                "tax_code": "3600123456",
                "contact_person": "Anh Minh",
                "phone": "0909123456",
                "email": "minh@sonadezi.vn",
                "address": "KCN Châu Đức, Bà Rịa - Vũng Tàu",
                "zalo_group_id": "grp_sonadezi",
                "zalo_group_name": "SONADEZI - SAO MAI",
                "pickup_location_name": "In_Thị Vải",
                "delivery_location_name": "Nghĩa Thành",
                "product_code": "Easy Flow",
                "note": "Xi măng công nghiệp",
                "is_active": True,
            },
            {
                "id": 11,
                "code": "KH-FECON",
                "name": "Công ty Fecon Raito",
                "tax_code": "0109988776",
                "contact_person": "Chị Lan",
                "phone": "0912333444",
                "email": "lan@fecon.vn",
                "address": "Cần Đước, Long An",
                "zalo_group_id": "grp_fecon",
                "zalo_group_name": "FECON RAITO - SAOMAI",
                "pickup_location_name": "In_H.Phước",
                "delivery_location_name": "Fecon Hòa Phát",
                "product_code": "PCB40",
                "note": "Bê tông nền móng",
                "is_active": True,
            },
        ]

        raw = backend_main._build_orders_excel_workbook_bytes(
            orders=orders,
            customers=customers,
            exported_by="Quản trị viên",
        )
        self.assertTrue(raw.startswith(b"PK"))

        wb = openpyxl.load_workbook(BytesIO(raw))
        self.assertEqual(wb.sheetnames, ["Đơn hàng vận tải", "Thông tin khách hàng"])

        ws_orders = wb["Đơn hàng vận tải"]
        headers = [ws_orders.cell(row=3, column=c).value for c in range(1, ws_orders.max_column + 1)]
        for expected_col in (
            "Mã đơn hàng",
            "Mã khách hàng",
            "Tên khách hàng",
            "Mã số thuế",
            "Người liên hệ",
            "SĐT khách hàng",
            "Email khách hàng",
            "Địa chỉ khách hàng",
            "Nhóm Zalo OA",
            "Group ID Zalo OA",
            "B1. Số Km Taplo",
            "B2. KL thực cân (tấn)",
            "B3. Số Km Taplo",
            "B4. Giao hàng xong (Giờ)",
        ):
            self.assertIn(expected_col, headers)

        col_idx = {name: i + 1 for i, name in enumerate(headers)}
        # Dòng 4 = đơn #1 (khớp trực tiếp qua customer_code)
        self.assertEqual(ws_orders.cell(row=4, column=col_idx["Mã đơn hàng"]).value, "7201358269")
        self.assertEqual(ws_orders.cell(row=4, column=col_idx["Tên khách hàng"]).value, "Công ty Sonadezi An Bình")
        self.assertEqual(ws_orders.cell(row=4, column=col_idx["Mã số thuế"]).value, "3600123456")
        self.assertEqual(ws_orders.cell(row=4, column=col_idx["Người liên hệ"]).value, "Anh Minh")
        self.assertEqual(ws_orders.cell(row=4, column=col_idx["SĐT khách hàng"]).value, "0909123456")
        self.assertEqual(ws_orders.cell(row=4, column=col_idx["Email khách hàng"]).value, "minh@sonadezi.vn")
        self.assertEqual(ws_orders.cell(row=4, column=col_idx["Địa chỉ khách hàng"]).value, "KCN Châu Đức, Bà Rịa - Vũng Tàu")
        self.assertEqual(ws_orders.cell(row=4, column=col_idx["Nhóm Zalo OA"]).value, "SONADEZI - SAO MAI")
        self.assertEqual(ws_orders.cell(row=4, column=col_idx["B1. Số Km Taplo"]).value, 125480.0)
        self.assertEqual(ws_orders.cell(row=4, column=col_idx["B2. KL thực cân (tấn)"]).value, 31.25)

        # Dòng 5 = đơn #2 (khớp fallback qua customer_group_id khi customer_code trống)
        self.assertEqual(ws_orders.cell(row=5, column=col_idx["Mã khách hàng"]).value, "KH-FECON")
        self.assertEqual(ws_orders.cell(row=5, column=col_idx["Tên khách hàng"]).value, "Công ty Fecon Raito")
        self.assertEqual(ws_orders.cell(row=5, column=col_idx["SĐT khách hàng"]).value, "0912333444")
        self.assertIn("Nứt lốp sau", ws_orders.cell(row=5, column=col_idx["Báo hỏng / Sự cố"]).value)

        # Sheet 2: Thông tin khách hàng tổng hợp đủ 2 khách hàng
        ws_cust = wb["Thông tin khách hàng"]
        cust_names = [ws_cust.cell(row=r, column=3).value for r in range(3, ws_cust.max_row + 1)]
        self.assertIn("Công ty Sonadezi An Bình", cust_names)
        self.assertIn("Công ty Fecon Raito", cust_names)

    def test_inspection_submit_does_not_block_on_sync_ai_ocr_when_manual_km_provided(self):
        import vehicle_ai_module

        mock_cur = MagicMock()
        mock_cur.fetchone.return_value = None
        mock_conn = MagicMock()
        mock_conn.cursor.return_value = mock_cur

        # cache_only=True phải trả về ngay lập tức mà KHÔNG gọi run_taplo_photo_ocr đồng bộ
        with patch.object(vehicle_ai_module, "run_taplo_photo_ocr") as sync_ocr_mock:
            res = vehicle_ai_module.resolve_or_run_verified_taplo_odo(
                get_db=lambda: mock_conn,
                upload_dir="/tmp",
                plate_number="50H-449.66",
                photo_url="/uploads/taplo_test.jpg",
                context_label="kiểm tra xe 5 ảnh đầu ngày",
                triggered_by="Tài xế",
                cache_only=True,
            )
            self.assertFalse(res["success"])
            self.assertFalse(res.get("cached"))
            sync_ocr_mock.assert_not_called()

        # submit_inspection với km_confirmed phải gọi cache_only=True và đẩy OCR sang luồng nền
        created_row = {
            "id": 999,
            "plate_number": "50H-449.66",
            "flag_status": "pending",
            "km_ocr": 281470.0,
            "km_confirmed": 281470.0,
        }
        ins_cur = MagicMock()
        ins_cur.fetchone.return_value = created_row
        ins_conn = MagicMock()
        ins_conn.cursor.return_value = ins_cur

        insp = backend_main.InspectionSubmit(
            check_date="2026-11-25",
            plate_number="50H-449.66",
            img_front_underbody="/uploads/1.jpg",
            img_rear_underbody="/uploads/2.jpg",
            img_left_side="/uploads/3.jpg",
            img_right_side="/uploads/4.jpg",
            img_dashboard="/uploads/5.jpg",
            gps_lat=11.1183,
            gps_lng=108.1557,
            gps_accuracy=15.0,
            device_id="DEV-TEST",
            km_ocr=281470.0,
            km_confirmed=281470.0,
        )
        driver = {"id": 57, "username": "taixe_test", "full_name": "Kim Vết", "roles": ["driver"]}

        with patch.object(backend_main, "get_db", return_value=ins_conn), \
             patch.object(backend_main, "_emit_event"), \
             patch.object(
                 backend_main,
                 "resolve_or_run_verified_taplo_odo",
                 return_value={"success": False, "cached": False},
             ) as resolve_mock, \
             patch.object(backend_main, "_fill_inspection_taplo_ocr_background") as bg_mock:
            out = backend_main.submit_inspection(insp, current_user=driver)
            self.assertEqual(out["id"], 999)
            self.assertTrue(resolve_mock.call_args.kwargs.get("cache_only"))
            bg_mock.assert_called_once()

    def test_step4_delivery_slip_auto_completes_order(self):
        existing_order = {
            "id": 777,
            "order_code": "SM-2026-777",
            "assigned_vehicle_plate": "50H-449.66",
            "status": "in_progress",
            "pump_slip_before_photo_url": "/uploads/orders/b1.jpg",
            "weigh_slip_photo_url": "/uploads/orders/b2.jpg",
            "arrival_photo_url": "/uploads/orders/b3.jpg",
            "delivery_slip_photo_url": None,
            "delivery_lat": 10.7769,
            "delivery_lng": 106.7009,
            "delivery_radius_m": 2000,
        }
        completed_order = {
            **existing_order,
            "delivery_slip_photo_url": "/uploads/orders/b4.jpg",
            "status": "completed",
        }

        cur = MagicMock()
        cur.fetchone.side_effect = [existing_order, completed_order]
        conn = MagicMock()
        conn.cursor.return_value = cur

        payload = backend_main.OrderAttachmentSubmit(
            photo_type="delivery_slip",
            photo_base64="/uploads/orders/b4.jpg",
            note="Đã ký nhận đủ",
            gps_lat=10.7769,
            gps_lng=106.7009,
            gps_accuracy=10.0,
        )
        driver = {"id": 57, "username": "taixe_test", "full_name": "Kim Vết", "roles": ["driver"]}

        with patch.object(backend_main, "get_db", return_value=conn), \
             patch.object(backend_main, "_save_order_photo", return_value="/uploads/orders/b4.jpg"), \
             patch.object(backend_main, "_dispatch_order_step_zalo_background") as dispatch_mock, \
             patch.object(backend_main, "log_driver_activity") as log_mock:
            out = backend_main.submit_order_attachment(777, payload, current_user=driver)

        self.assertEqual(out["status"], "completed")
        self.assertEqual(out["delivery_slip_photo_url"], "/uploads/orders/b4.jpg")
        dispatch_mock.assert_called_once()
        self.assertEqual(dispatch_mock.call_args.kwargs["group_id"], "614a90dc56b3bfede6a2")
        self.assertEqual(dispatch_mock.call_args.kwargs["ptype"], "delivery_slip")
        update_sql = cur.execute.call_args_list[1].args[0]
        self.assertIn("SET delivery_slip_photo_url = %s", update_sql)
        self.assertIn("THEN 'completed'", update_sql)
        self.assertIn("Hoàn thành đơn hàng", log_mock.call_args.kwargs.get("action_detail", ""))


if __name__ == "__main__":
    unittest.main()
