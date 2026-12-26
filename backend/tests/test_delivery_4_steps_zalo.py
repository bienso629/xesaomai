import json
import sys
import unittest
from datetime import datetime, timedelta, timezone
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

    def test_zalo_order_push_routes_to_customer_group_by_default(self):
        self.assertTrue(backend_main.ZALO_OA_ORDER_PUSH_ENABLED)
        self.assertEqual(backend_main.ZALO_OA_ORDER_TEST_GROUP_ID, "")
        self.assertEqual(backend_main.ZALO_OA_ORDER_TEST_GROUP_NAME, "TEST GỬI ẢNH")
        self.assertEqual(backend_main.ZALO_OA_TEST_GROUP_ID, "614a90dc56b3bfede6a2")
        self.assertEqual(backend_main.ZALO_OA_TEST_GROUP_NAME, "TEST GỬI ẢNH")

        mock_cur = MagicMock()
        order_with_real_group = {
            "id": 1001,
            "customer_code": "KH-REAL",
            "customer_group_id": "grp_real_customer_999",
        }
        # Mặc định (không set override nhóm test) -> gửi đúng nhóm thật của đơn/khách hàng
        with patch.object(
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

        # Khi đơn chưa có customer_group_id -> tự động tra cứu nhóm Zalo OA theo customer_code
        order_without_explicit_group = {
            "id": 1002,
            "customer_code": "KH-REAL",
            "customer_group_id": None,
        }
        with patch.object(
            backend_main,
            "_lookup_customer_zalo_info",
            return_value={
                "group_id": "grp_from_customer_table",
                "group_name": "NHÓM TỪ KHÁCH HÀNG",
                "customer_name": "Công ty Khách Thật",
            },
        ):
            resolved_fallback = backend_main._resolve_order_zalo_group(mock_cur, order_without_explicit_group)
        self.assertEqual(resolved_fallback["group_id"], "grp_from_customer_table")
        self.assertEqual(resolved_fallback["group_name"], "NHÓM TỪ KHÁCH HÀNG")
        self.assertFalse(resolved_fallback.get("is_test_override", False))

        # Khi chủ động bật override nhóm test qua env -> vẫn chuyển hướng về TEST GỬI ẢNH, giữ nguyên tên khách hàng
        with patch.object(backend_main, "ZALO_OA_ORDER_TEST_GROUP_ID", "614a90dc56b3bfede6a2"), \
             patch.object(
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

    def test_submit_order_attachment_pushes_only_step4_delivery_slip_to_customer_group(self):
        self.assertEqual(backend_main.ZALO_OA_AUTO_PUSH_STEP_TYPES, ("delivery_slip",))
        driver = {"id": 57, "username": "taixe_test", "full_name": "Kim Vết", "roles": ["driver"]}
        base_order = {
            "id": 888,
            "order_code": "SM-TEST-888",
            "assigned_vehicle_plate": "50H-449.66",
            "customer_code": "KH-SONADEZI",
            "customer_group_id": "grp_real_customer_sonadezi",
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
                         "group_id": "grp_real_customer_sonadezi",
                         "group_name": "KHÁCH THẬT",
                         "customer_name": "Công ty Sonadezi",
                     },
                 ), \
                 patch.object(backend_main, "_dispatch_order_step_zalo_background") as dispatch_mock, \
                 patch.object(backend_main, "log_driver_activity"):
                backend_main.submit_order_attachment(888, payload, current_user=driver)

            if ptype == "delivery_slip":
                dispatch_mock.assert_called_once()
                kw = dispatch_mock.call_args.kwargs
                self.assertEqual(kw["order_id"], 888)
                self.assertEqual(kw["ptype"], "delivery_slip")
                self.assertEqual(kw["group_id"], "grp_real_customer_sonadezi")
                self.assertEqual(kw["group_name"], "KHÁCH THẬT")
                self.assertTrue(kw["image_url"].endswith(saved_rel))
                self.assertEqual(kw["photo_path"], saved_rel)
                self.assertIn(expected_title, kw["message_text"])
                self.assertIn("Công ty Sonadezi", kw["message_text"])
            else:
                # B1, B2, B3 KHÔNG được tự động gửi lên nhóm Zalo OA
                dispatch_mock.assert_not_called()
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

    def test_delivery_report_excel_matches_16_12_template(self):
        import openpyxl
        from datetime import date

        orders = [
            {
                "id": 101,
                "order_code": "298234-26",
                "customer_code": "VMC(Xuân PĐ/H.40CN",
                "product_name": "Xi măng rời",
                "product_code": "XI_MANG_ROI",
                "pickup_address": "Ht_B.Lức",
                "delivery_address": "Xuân PĐ",
                "assigned_vehicle_plate": "51D-477.61",
                "transport_type": "INTERNAL",
                "carrier_name": None,
                "cargo_weight_tons": 30.0,
                "weigh_slip_tonnage": 34410.0,  # nhập nhầm kg -> tự quy đổi 34.41 tấn
                "delivery_slip_ocr_json": None,
                "weigh_slip_ocr_json": None,
                "note": "Ưu tiên sáng",
                "delivery_slip_note": "Đã ký đủ",
                "created_at": datetime(2026, 12, 16, 2, 0, tzinfo=timezone.utc),
            },
            {
                "id": 102,
                "order_code": "10160",
                "customer_code": "T_Khôi Huy",
                "product_name": "Tro bay",
                "product_code": "TRO_BAY",
                "pickup_address": "Vĩnh Tân",
                "delivery_address": "Tân Nhựt",
                "assigned_vehicle_plate": "50E-477.23",
                "transport_type": "RENTAL",
                "carrier_name": "Huy Hoàng",
                "cargo_weight_tons": 30.0,
                "weigh_slip_tonnage": 35.12,
                "delivery_slip_ocr_json": {"readable": True, "net_weight_tons": 35.24},
                "weigh_slip_ocr_json": None,
                "note": "",
                "delivery_slip_note": "",
                "created_at": datetime(2026, 12, 17, 1, 30, tzinfo=timezone.utc),
            },
            {
                "id": 103,
                "order_code": "99999",
                "customer_code": "",
                "customer_group_id": "grp_self",
                "product_name": "Xi măng rời",
                "product_code": "XI_MANG_ROI",
                "pickup_address": "In_Nhơn Trạch",
                "delivery_address": "Kho khách",
                "assigned_vehicle_plate": "60H-104.09",
                "transport_type": "CUSTOMER_SELF",
                "carrier_name": None,
                "cargo_weight_tons": 31.5,
                "weigh_slip_tonnage": None,
                "created_at": datetime(2026, 12, 17, 4, 0, tzinfo=timezone.utc),
            },
        ]
        customers = [
            {"id": 1, "code": "KH-SELF", "name": "Khách Tự Lấy", "zalo_group_id": "grp_self", "is_active": True},
        ]

        raw = backend_main._build_delivery_report_excel_bytes(
            orders=orders,
            customers=customers,
            start_date=date(2026, 12, 16),
            end_date=date(2026, 12, 18),
        )
        self.assertTrue(raw.startswith(b"PK"))

        wb = openpyxl.load_workbook(BytesIO(raw), data_only=False)
        self.assertEqual(wb.sheetnames, ["Sheet1", "Tổng hợp ngày"])

        ws1 = wb["Sheet1"]
        self.assertIn("BÁO CÁO GIAO HÀNG TỪ", str(ws1["A1"].value))
        self.assertEqual(ws1["B3"].value.date() if hasattr(ws1["B3"].value, "date") else ws1["B3"].value, date(2026, 12, 16))
        self.assertEqual(ws1["B4"].value.date() if hasattr(ws1["B4"].value, "date") else ws1["B4"].value, date(2026, 12, 18))
        self.assertIn("COUNTIFS", str(ws1["B5"].value))
        self.assertIn("SUMIFS", str(ws1["B6"].value))
        self.assertEqual(ws1["E3"].value, "xi măng")
        self.assertEqual(ws1["G3"].value, "tro bay")
        self.assertEqual(ws1["I3"].value, "Tổng cộng")
        self.assertIn("SUM('Tổng hợp ngày'!C4:C6)", str(ws1["E5"].value))

        headers = [ws1.cell(row=9, column=c).value for c in range(1, 12)]
        self.assertEqual(
            headers,
            [
                "Ngày giao",
                "Mảng",
                "Mã KH chi tiết",
                "Nhà máy lấy hàng",
                "Điểm giao",
                "Biển số xe",
                "Nhà xe",
                "Mã lấy hàng NM",
                "Số tấn",
                "Nguồn số tấn",
                "Ghi chú",
            ],
        )

        # Dòng 10: 16/12 xi măng Vintrans, 34410 kg -> 34.41 tấn
        self.assertEqual(ws1.cell(10, 2).value, "xi măng")
        self.assertEqual(ws1.cell(10, 6).value, "51D47761")
        self.assertEqual(ws1.cell(10, 7).value, "Vintrans")
        self.assertEqual(ws1.cell(10, 8).value, "298234-26")
        self.assertAlmostEqual(ws1.cell(10, 9).value, 34.41, places=2)
        self.assertEqual(ws1.cell(10, 10).value, "Phiếu cân (B2)")
        self.assertEqual(ws1.cell(10, 11).value, "Ưu tiên sáng | Đã ký đủ")

        # Dòng 11: 17/12 tro bay Huy Hoàng, ưu tiên OCR B4 (35.24)
        self.assertEqual(ws1.cell(11, 2).value, "tro bay")
        self.assertEqual(ws1.cell(11, 6).value, "50E47723")
        self.assertEqual(ws1.cell(11, 7).value, "Huy Hoàng")
        self.assertAlmostEqual(ws1.cell(11, 9).value, 35.24, places=2)
        self.assertEqual(ws1.cell(11, 10).value, "OCR phiếu giao (B4)")

        # Dòng 12: 17/12 xi măng Khách tự lấy
        self.assertEqual(ws1.cell(12, 3).value, "KH-SELF")
        self.assertEqual(ws1.cell(12, 7).value, "Khách tự lấy")
        self.assertAlmostEqual(ws1.cell(12, 9).value, 31.5, places=2)
        self.assertEqual(ws1.cell(12, 10).value, "Số tấn đặt đơn")

        # Sheet 2: Tổng hợp ngày (3 ngày: 16, 17, 18 + dòng tổng ở dòng 7)
        ws2 = wb["Tổng hợp ngày"]
        self.assertIn("TongHopNgay", ws2.tables)
        self.assertEqual(ws2.tables["TongHopNgay"].ref, "A3:H7")
        self.assertEqual(ws2["A7"].value, "Tổng (đang hiện)")
        self.assertEqual(ws2["C7"].value, "=SUBTOTAL(109,C4:C6)")
        self.assertEqual(ws2["H7"].value, "=SUBTOTAL(109,H4:H6)")

        # Kiểm tra validate khoảng ngày ngược & sai định dạng
        staff = {"username": "admin", "roles": ["admin"]}
        with self.assertRaises(backend_main.HTTPException) as ctx1:
            backend_main._export_orders_excel_response(
                None, staff, start_date_str="2026-12-20", end_date_str="2026-12-16"
            )
        self.assertEqual(ctx1.exception.status_code, 400)
        with self.assertRaises(backend_main.HTTPException) as ctx2:
            backend_main._export_orders_excel_response(
                None, staff, start_date_str="16-12-2026", end_date_str="2026-12-16"
            )
        self.assertEqual(ctx2.exception.status_code, 400)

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
            "customer_group_id": "grp_customer_777",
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
        self.assertEqual(dispatch_mock.call_args.kwargs["group_id"], "grp_customer_777")
        self.assertEqual(dispatch_mock.call_args.kwargs["ptype"], "delivery_slip")
        update_sql = cur.execute.call_args_list[1].args[0]
        self.assertIn("SET delivery_slip_photo_url = %s", update_sql)
        self.assertIn("THEN 'completed'", update_sql)
        self.assertIn("Hoàn thành đơn hàng", log_mock.call_args.kwargs.get("action_detail", ""))

    def test_slip_ocr_normalization_and_zalo_formatting(self):
        import vehicle_ai_module

        # 1. Phiếu cân dạng kg (VD: Nhà máy Vĩnh Tân 1) -> tự quy đổi sang tấn chuẩn
        vt1_norm = vehicle_ai_module.normalize_slip_ocr_payload(
            {
                "readable": True,
                "document_type": "Phiếu cân",
                "slip_number": "2026080100169",
                "slip_date": "01/08/2026",
                "weigh_in_time": "16:07:38",
                "weigh_out_time": "16:34:09",
                "plate_number": "50H88260",
                "sender_name": "NHA MAY NHIET DIEN BOT VINH TAN 1",
                "receiver_name": "CONG TY CPTMXM SAO MAI",
                "product_name": "TRO BAY VTPC1",
                "tare_weight_kg": 18380,
                "gross_weight_kg": 52260,
                "net_weight_kg": 33880,
                "confidence": 0.96,
                "summary": "Phiếu cân tro bay VT1 đủ 33,88 tấn",
            },
            expected_plate="50H-882.60",
        )
        self.assertTrue(vt1_norm["readable"])
        self.assertEqual(vt1_norm["net_weight_kg"], 33880.0)
        self.assertEqual(vt1_norm["net_weight_tons"], 33.88)
        self.assertEqual(vt1_norm["verification_warnings"], [])
        vt1_text = vehicle_ai_module.format_slip_ocr_for_zalo(vt1_norm)
        self.assertIn("--- NỘI DUNG PHIẾU CÂN / GIAO HÀNG (AI ĐỌC ĐỐI CHIẾU) ---", vt1_text)
        self.assertIn("2026080100169", vt1_text)
        self.assertIn("33,88 tấn (33.880 kg)", vt1_text)
        self.assertIn("18,38 tấn (18.380 kg)", vt1_text)
        self.assertIn("52,26 tấn (52.260 kg)", vt1_text)

        # 2. Phiếu xuất kho dạng tấn (VD: INSEE) + cảnh báo khi biển số trên phiếu khác lệnh
        insee_norm = vehicle_ai_module.normalize_slip_ocr_payload(
            {
                "readable": True,
                "document_type": "Phiếu xuất kho",
                "slip_number": "0070181",
                "delivery_order_no": "7201307443",
                "slip_date": "04/08/2026",
                "weigh_out_time": "15:47:00",
                "plate_number": "50H-88260",
                "trailer_number": "50RM-10642",
                "sender_name": "Thi Vai",
                "receiver_name": "CÔNG TY CỔ PHẦN ĐẦU TƯ",
                "product_name": "Xi Măng INSEE Easy Flow",
                "tare_weight_tons": 18.4,
                "gross_weight_tons": 49.34,
                "net_weight_tons": 30.94,
                "seal_numbers": "L0826-1,603346,603347",
                "receiver_signed": True,
                "receiver_signer_name": "Phong",
                "confidence": 0.98,
                "summary": "Phiếu xuất kho INSEE 30,94 tấn",
            },
            expected_plate="50H-449.66",
        )
        self.assertEqual(insee_norm["net_weight_kg"], 30940.0)
        self.assertEqual(insee_norm["net_weight_tons"], 30.94)
        self.assertEqual(len(insee_norm["verification_warnings"]), 1)
        self.assertIn("khác biển số lệnh", insee_norm["verification_warnings"][0])
        insee_text = vehicle_ai_module.format_slip_ocr_for_zalo(insee_norm)
        self.assertIn("0070181 | Mã nhận hàng: 7201307443", insee_text)
        self.assertIn("30,94 tấn (30.940 kg)", insee_text)
        self.assertIn("Đã ký nhận (Phong)", insee_text)
        self.assertIn("Lưu ý đối chiếu:", insee_text)

        # 3. Tự sửa lỗi đơn vị khi AI đưa kg vào ô tấn & đảo gross/tare
        fixed_norm = vehicle_ai_module.normalize_slip_ocr_payload(
            {
                "readable": True,
                "slip_number": "PC-99",
                "gross_weight_tons": 18000,
                "tare_weight_tons": 53080,
                "net_weight_tons": 35080,
                "plate_number": "50H-882.60",
                "product_name": "Tro bay",
            },
            expected_plate="50H-882.60",
        )
        self.assertEqual(fixed_norm["gross_weight_tons"], 53.08)
        self.assertEqual(fixed_norm["tare_weight_tons"], 18.0)
        self.assertEqual(fixed_norm["net_weight_tons"], 35.08)
        self.assertEqual(fixed_norm["net_weight_kg"], 35080.0)

        # 4. Ảnh mờ không đọc được -> thông báo rõ ràng, lịch sự
        blur_norm = vehicle_ai_module.normalize_slip_ocr_payload(
            {"readable": False, "summary": "Ảnh bị nhòe"},
        )
        self.assertFalse(blur_norm["readable"])
        blur_text = vehicle_ai_module.format_slip_ocr_for_zalo(blur_norm)
        self.assertIn("vui lòng đối chiếu trực tiếp trên ảnh phiếu đính kèm", blur_text)

    def test_delivery_slip_background_worker_runs_ai_ocr_and_pushes_to_test_group(self):
        fake_ocr_result = {
            "success": True,
            "readable": True,
            "extracted": {
                "readable": True,
                "slip_number": "0070181",
                "plate_number": "50H-449.66",
                "product_name": "Xi Măng INSEE Easy Flow",
                "tare_weight_kg": 18400.0,
                "tare_weight_tons": 18.4,
                "gross_weight_kg": 49340.0,
                "gross_weight_tons": 49.34,
                "net_weight_kg": 30940.0,
                "net_weight_tons": 30.94,
                "receiver_signed": True,
                "receiver_signer_name": "Phong",
            },
            "zalo_section": (
                "--- NỘI DUNG PHIẾU CÂN / GIAO HÀNG (AI ĐỌC ĐỐI CHIẾU) ---\n"
                "- Số phiếu: 0070181\n"
                "- Biển số trên phiếu: 50H-449.66\n"
                "- Khối lượng hàng (Net): 30,94 tấn (30.940 kg)\n"
                "- Ký nhận khách hàng: Đã ký nhận (Phong)"
            ),
            "summary": "Số phiếu 0070181 | KL hàng 30,94 tấn",
        }

        class _SyncThread:
            def __init__(self, target, daemon=True):
                self._target = target

            def start(self):
                self._target()

        with patch.object(backend_main, "_is_zalo_oa_enabled", return_value=True), \
             patch.object(backend_main.threading, "Thread", _SyncThread), \
             patch.object(backend_main, "run_order_slip_ocr", return_value=fake_ocr_result) as ocr_mock, \
             patch.object(backend_main, "_save_order_slip_ocr_result") as save_ocr_mock, \
             patch.object(
                 backend_main,
                 "_zalo_send_group_photo_message",
                 return_value={"ok": True, "mode": "media"},
             ) as send_mock, \
             patch.object(backend_main, "_update_order_zalo_push_result") as upd_mock:
            backend_main._dispatch_order_step_zalo_background(
                order_id=901,
                ptype="delivery_slip",
                group_id="614a90dc56b3bfede6a2",
                group_name="TEST GỬI ẢNH",
                message_text="[CẬP NHẬT GIAO HÀNG - B4. Giao hàng xong]\n- Mã lệnh: SM-901",
                image_url="https://saomai-api.type.vn/uploads/orders/b4_901.jpg",
                photo_path="/uploads/orders/b4_901.jpg",
                plate_number="50H-449.66",
                order_code="SM-901",
                actor="Nguyễn Văn A",
                is_test_override=True,
            )

        ocr_mock.assert_called_once()
        self.assertEqual(ocr_mock.call_args.kwargs["photo_url"], "/uploads/orders/b4_901.jpg")
        self.assertEqual(ocr_mock.call_args.kwargs["plate_number"], "50H-449.66")
        save_ocr_mock.assert_called_once_with(901, "delivery_slip", fake_ocr_result)
        send_mock.assert_called_once()
        sent_gid, sent_text = send_mock.call_args.args
        self.assertEqual(sent_gid, "614a90dc56b3bfede6a2")
        self.assertIn("[CẬP NHẬT GIAO HÀNG - B4. Giao hàng xong]", sent_text)
        self.assertIn("--- NỘI DUNG PHIẾU CÂN / GIAO HÀNG (AI ĐỌC ĐỐI CHIẾU) ---", sent_text)
        self.assertIn("30,94 tấn (30.940 kg)", sent_text)
        self.assertLessEqual(len(sent_text), 2000)
        self.assertEqual(
            send_mock.call_args.kwargs["image_url"],
            "https://saomai-api.type.vn/uploads/orders/b4_901.jpg",
        )
        upd_mock.assert_called_once()
        self.assertEqual(upd_mock.call_args.args[2], "sent")

    def test_delivery_slip_zalo_push_graceful_fallback_when_ai_ocr_fails(self):
        class _SyncThread:
            def __init__(self, target, daemon=True):
                self._target = target

            def start(self):
                self._target()

        base_msg = "[CẬP NHẬT GIAO HÀNG - B4. Giao hàng xong]\n- Mã lệnh: SM-902"
        with patch.object(backend_main, "_is_zalo_oa_enabled", return_value=True), \
             patch.object(backend_main.threading, "Thread", _SyncThread), \
             patch.object(backend_main, "run_order_slip_ocr", side_effect=RuntimeError("AGY timeout")), \
             patch.object(
                 backend_main,
                 "_zalo_send_group_photo_message",
                 return_value={"ok": True, "mode": "media"},
             ) as send_mock, \
             patch.object(backend_main, "_update_order_zalo_push_result") as upd_mock:
            backend_main._dispatch_order_step_zalo_background(
                order_id=902,
                ptype="delivery_slip",
                group_id="cust_group_902",
                group_name="Nhóm KH 902",
                message_text=base_msg,
                image_url="https://saomai-api.type.vn/uploads/orders/b4_902.jpg",
                photo_path="/uploads/orders/b4_902.jpg",
                plate_number="50H-449.66",
                order_code="SM-902",
                actor="Nguyễn Văn B",
            )

        # Quy tắc an toàn: AI OCR lỗi không xác định được phiếu thuộc đơn nào -> TUYỆT ĐỐI không gửi lên Zalo OA
        send_mock.assert_not_called()
        upd_mock.assert_called_once()
        self.assertEqual(upd_mock.call_args.args[2], "skipped_unverified_slip")

    def test_delivery_slip_blocked_when_unreadable_unidentified_mismatched_or_test_group(self):
        class _SyncThread:
            def __init__(self, target, daemon=True):
                self._target = target

            def start(self):
                self._target()

        cases = [
            (
                "unreadable_blank",
                "cust_group_abc",
                {"success": True, "readable": False, "extracted": {"readable": False, "summary": "Phiếu trắng"}},
                "50H-449.66",
                "skipped_unreadable_slip",
            ),
            (
                "unidentified_fields",
                "cust_group_abc",
                {"success": True, "readable": True, "extracted": {"readable": True, "net_weight_tons": 33.0}},
                "50H-449.66",
                "skipped_unidentified_slip",
            ),
            (
                "plate_mismatch",
                "cust_group_abc",
                {
                    "success": True,
                    "readable": True,
                    "extracted": {"readable": True, "slip_number": "999", "plate_number": "50H-999.99"},
                },
                "50H-449.66",
                "skipped_order_mismatch",
            ),
            (
                "test_group_blocked_without_override",
                backend_main.ZALO_OA_TEST_GROUP_ID,
                {
                    "success": True,
                    "readable": True,
                    "extracted": {"readable": True, "slip_number": "888", "plate_number": "50H-449.66"},
                },
                "50H-449.66",
                "skipped_test_group",
            ),
        ]

        for label, gid, ocr_res, ord_plate, expected_status in cases:
            with self.subTest(case=label):
                with patch.object(backend_main, "_is_zalo_oa_enabled", return_value=True), \
                     patch.object(backend_main.threading, "Thread", _SyncThread), \
                     patch.object(backend_main, "ZALO_OA_ORDER_TEST_GROUP_ID", ""), \
                     patch.object(backend_main, "run_order_slip_ocr", return_value=ocr_res), \
                     patch.object(backend_main, "_save_order_slip_ocr_result"), \
                     patch.object(backend_main, "_zalo_send_group_photo_message") as send_mock, \
                     patch.object(backend_main, "_update_order_zalo_push_result") as upd_mock:
                    backend_main._dispatch_order_step_zalo_background(
                        order_id=910,
                        ptype="delivery_slip",
                        group_id=gid,
                        group_name="Nhóm KH",
                        message_text="msg",
                        image_url="https://example.com/b4.jpg",
                        photo_path="/uploads/orders/b4.jpg",
                        plate_number=ord_plate,
                        order_code="SM-910",
                        actor="Tài xế Test",
                    )
                send_mock.assert_not_called()
                upd_mock.assert_called_once()
                self.assertEqual(upd_mock.call_args.args[2], expected_status)

    def test_zalo_slip_match_duplicate_order_code_returns_ambiguous(self):
        cur = MagicMock()
        cur.fetchall.return_value = [
            {"id": 1, "order_code": "12345", "assigned_vehicle_plate": "50H-111.11", "transport_type": "INTERNAL"},
            {"id": 2, "order_code": "12345", "assigned_vehicle_plate": "50H-222.22", "transport_type": "INTERNAL"},
        ]
        res = backend_main._find_matching_order_for_zalo_slip(
            cur,
            group_id="cust_group_1",
            extracted={"slip_number": "12345", "plate_number": None},
        )
        self.assertEqual(res["status"], "ambiguous")
        self.assertIsNone(res["order"])

    def test_b1_taplo_step_does_not_invoke_slip_ocr(self):
        class _SyncThread:
            def __init__(self, target, daemon=True):
                self._target = target

            def start(self):
                self._target()

        with patch.object(backend_main, "_is_zalo_oa_enabled", return_value=True), \
             patch.object(backend_main.threading, "Thread", _SyncThread), \
             patch.object(backend_main, "run_order_slip_ocr") as ocr_mock, \
             patch.object(
                 backend_main,
                 "_zalo_send_group_photo_message",
                 return_value={"ok": True, "mode": "media"},
             ) as send_mock, \
             patch.object(backend_main, "_update_order_zalo_push_result"):
            backend_main._dispatch_order_step_zalo_background(
                order_id=903,
                ptype="pump_slip_before",
                group_id="614a90dc56b3bfede6a2",
                group_name="TEST GỬI ẢNH",
                message_text="[CẬP NHẬT GIAO HÀNG - B1. Vào nhà máy]",
                image_url="https://saomai-api.type.vn/uploads/orders/b1_903.jpg",
                photo_path="/uploads/orders/b1_903.jpg",
                plate_number="50H-449.66",
            )

        ocr_mock.assert_not_called()
        send_mock.assert_called_once()

    def test_zalo_resend_delivery_slip_reuses_cached_ocr(self):
        staff = {"username": "admin", "full_name": "Quản trị", "roles": ["admin"]}
        cached_ocr = {
            "readable": True,
            "document_type": "Phiếu giao hàng",
            "slip_number": "SM-555",
            "plate_number": "50H-882.60",
            "product_name": "Tro bay Vĩnh Tân",
            "net_weight_kg": 33880.0,
            "net_weight_tons": 33.88,
            "receiver_signed": True,
            "receiver_signer_name": "Trần Văn Sơn",
        }
        ord_row = {
            "id": 904,
            "order_code": "SM-904",
            "assigned_vehicle_plate": "50H-882.60",
            "driver_name": "Lê Văn Tùng",
            "product_name": "Tro bay",
            "delivery_slip_photo_url": "/uploads/orders/b4_904.jpg",
            "delivery_slip_time": datetime(2026, 12, 2, 7, 30, tzinfo=timezone.utc),
            "delivery_slip_note": "Đã giao đủ",
            "delivery_slip_ocr_json": cached_ocr,
        }
        cur = MagicMock()
        cur.fetchone.return_value = ord_row
        conn = MagicMock()
        conn.cursor.return_value = cur

        with patch.object(backend_main, "_is_zalo_oa_enabled", return_value=True), \
             patch.object(backend_main, "get_db", return_value=conn), \
             patch.object(
                 backend_main,
                 "_resolve_order_zalo_group",
                 return_value={
                     "group_id": "cust_group_dic",
                     "group_name": "DIC Phú Mỹ",
                     "customer_name": "DIC Phú Mỹ",
                 },
             ), \
             patch.object(backend_main, "run_order_slip_ocr") as ocr_mock, \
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
        self.assertTrue(resp["slip_ocr_included"])
        ocr_mock.assert_not_called()
        sent_text = send_mock.call_args.args[1]
        self.assertIn("SM-555", sent_text)
        self.assertIn("33,88 tấn (33.880 kg)", sent_text)
        self.assertIn("Đã ký nhận (Trần Văn Sơn)", sent_text)

    def test_weigh_slip_save_ocr_backfills_code_and_tonnage_and_kg_display(self):
        cur = MagicMock()
        conn = MagicMock()
        conn.cursor.return_value = cur

        ocr_res = {
            "success": True,
            "readable": True,
            "summary": "Số phiếu 2026080100169 | KL hàng 33,88 tấn",
            "extracted": {
                "readable": True,
                "slip_number": "2026080100169",
                "net_weight_kg": 33880.0,
                "net_weight_tons": 33.88,
            },
        }
        with patch.object(backend_main, "get_db", return_value=conn):
            backend_main._save_order_slip_ocr_result(905, "weigh_slip", ocr_res)

        sql, params = cur.execute.call_args.args
        self.assertIn("SET weigh_slip_ocr_json = %s::jsonb", sql)
        self.assertIn("weigh_slip_code = COALESCE", sql)
        self.assertIn("weigh_slip_tonnage = COALESCE", sql)
        self.assertEqual(params[2], "2026080100169")
        self.assertEqual(params[3], 33.88)
        conn.commit.assert_called_once()

        # Kiểm tra định dạng khi tài xế gõ nhầm kg (35340) vào ô tấn của B2
        msg_kg = backend_main._format_order_step_zalo_message(
            {"id": 696, "order_code": "00037", "assigned_vehicle_plate": "50H-914.39"},
            "weigh_slip",
            "Tài xế A",
            tonnage=35340.0,
        )
        self.assertIn("35.34 tấn (35.340 kg)", msg_kg)

    def test_step4_zalo_event_time_does_not_double_shift_vn_timezone(self):
        order = {
            "id": 787,
            "order_code": "1333",
            "assigned_vehicle_plate": "50H-449.66",
            "customer_code": "T_SMC (Phú Hữu)",
        }
        tz_vn = timezone(timedelta(hours=7))

        # 1. TIMESTAMPTZ trả về từ PostgreSQL ở múi giờ Asia/Ho_Chi_Minh (+07:00)
        ts_vn_aware = datetime(2026, 12, 4, 11, 18, 51, tzinfo=tz_vn)
        msg_vn = backend_main._format_order_step_zalo_message(
            order, "delivery_slip", "Tài xế A", event_time=ts_vn_aware
        )
        self.assertIn("- Thời gian ghi nhận: 11:18 04/12/2026", msg_vn)
        self.assertNotIn("18:18 04/12/2026", msg_vn)

        # 2. TIMESTAMPTZ trả về ở UTC (+00:00) -> quy đổi đúng sang +07:00
        ts_utc_aware = datetime(2026, 12, 4, 4, 18, 51, tzinfo=timezone.utc)
        msg_utc = backend_main._format_order_step_zalo_message(
            order, "delivery_slip", "Tài xế A", event_time=ts_utc_aware
        )
        self.assertIn("- Thời gian ghi nhận: 11:18 04/12/2026", msg_utc)

        # 3. Naive datetime từ cột TIMESTAMP cũ khi máy chủ chạy Asia/Ho_Chi_Minh (+07:00):
        # tuyệt đối KHÔNG cộng thêm +7 giờ thành 18:18
        ts_naive_vn = datetime(2026, 12, 4, 11, 18, 51)
        with patch.object(backend_main, "_get_local_timezone", return_value=tz_vn):
            msg_naive_vn = backend_main._format_order_step_zalo_message(
                order, "delivery_slip", "Tài xế A", event_time=ts_naive_vn
            )
            excel_naive_vn = backend_main._fmt_excel_dt_vn(ts_naive_vn)
        self.assertIn("- Thời gian ghi nhận: 11:18 04/12/2026", msg_naive_vn)
        self.assertNotIn("18:18 04/12/2026", msg_naive_vn)
        self.assertEqual(excel_naive_vn, "04/12/2026 11:18")

        # 4. Naive datetime khi máy chủ chạy UTC -> quy đổi sang +07:00
        ts_naive_utc = datetime(2026, 12, 4, 4, 18, 51)
        with patch.object(backend_main, "_get_local_timezone", return_value=timezone.utc):
            msg_naive_utc = backend_main._format_order_step_zalo_message(
                order, "delivery_slip", "Tài xế A", event_time=ts_naive_utc
            )
            excel_naive_utc = backend_main._fmt_excel_dt_vn(ts_naive_utc)
        self.assertIn("- Thời gian ghi nhận: 11:18 04/12/2026", msg_naive_utc)
        self.assertEqual(excel_naive_utc, "04/12/2026 11:18")

        # 5. Đảm bảo DDL startup có lệnh nâng cấp cột delivery_slip_time / weigh_slip_time sang TIMESTAMPTZ
        ddl_joined = "\n".join(backend_main.ORDER_ATTACHMENT_DDL)
        self.assertIn("TYPE TIMESTAMP WITH TIME ZONE", ddl_joined)
        self.assertIn("'delivery_slip_time'", ddl_joined)
        self.assertIn("'weigh_slip_time'", ddl_joined)


if __name__ == "__main__":
    unittest.main()
