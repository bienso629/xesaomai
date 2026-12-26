import os
import sys
import unittest
from datetime import datetime, timedelta, timezone
from unittest.mock import MagicMock, patch

BACKEND_DIR = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
if BACKEND_DIR not in sys.path:
    sys.path.insert(0, BACKEND_DIR)

import slip_reconciliation_module as srm
import main as backend_main


class TestSlipOrderReconciliation(unittest.TestCase):
    def test_helpers_skip_own_company_noise_and_normalize_kg_to_tons(self):
        # Tên công ty nội bộ Sao Mai / VinTrans tuyệt đối không được dùng làm receiver_name
        self.assertTrue(srm.is_own_company_name("CÔNG TY CỔ PHẦN THƯƠNG MẠI XI MĂNG SAO MAI"))
        self.assertTrue(srm.is_own_company_name("CONG TY CO PHAN THUONG MAI XI MANG SAO MAI"))
        self.assertTrue(srm.is_own_company_name("Vintrans Logistics"))
        self.assertFalse(srm.is_own_company_name("CÔNG TY TNHH BÊ TÔNG TÂN PHƯỚC ĐỨC LINH"))

        # Khi receiver_name là Sao Mai -> fallback sang receiver_signer_name
        self.assertEqual(
            srm.choose_best_receiver_name({
                "receiver_name": "CÔNG TY CỔ PHẦN THƯƠNG MẠI XI MĂNG SAO MAI",
                "receiver_signer_name": "Nguyễn Minh Hải",
            }),
            "Nguyễn Minh Hải",
        )
        # Khi receiver_name chỉ là mã số "889" -> fallback sang người ký nhận
        self.assertEqual(
            srm.choose_best_receiver_name({
                "receiver_name": "889",
                "receiver_signer_name": "Đặng Văn Nhân",
            }),
            "Đặng Văn Nhân",
        )
        # Khi receiver_name bị cắt cụt vô nghĩa -> fallback sang người ký nhận
        self.assertEqual(
            srm.choose_best_receiver_name({
                "receiver_name": "CÔNG TY CỔ PHẦN ĐẦU TƯ",
                "receiver_signer_name": "Trần Thái Lộc",
            }),
            "Trần Thái Lộc",
        )
        # Khi cả công ty thật và người ký hợp lệ -> gộp gọn
        self.assertEqual(
            srm.choose_best_receiver_name({
                "receiver_name": "CÔNG TY TNHH BÊ TÔNG TÂN PHƯỚC ĐỨC LINH",
                "receiver_signer_name": "M. Huyên",
            }),
            "CÔNG TY TNHH BÊ TÔNG TÂN PHƯỚC ĐỨC LINH (M. Huyên)",
        )
        # Chuẩn hóa KG (> 500) sang tấn
        self.assertEqual(srm.normalize_tonnage_to_tons(34150.0), 34.15)
        self.assertEqual(srm.normalize_tonnage_to_tons(34.32), 34.32)
        self.assertIsNone(srm.normalize_tonnage_to_tons(0))
        self.assertIsNone(srm.normalize_tonnage_to_tons(-5))
        self.assertIsNone(srm.normalize_tonnage_to_tons(250000))

    def test_apply_slip_ocr_fills_missing_normalizes_kg_and_protects_valid_fields(self):
        cur = MagicMock()
        order = {
            "id": 1682,
            "order_code": "7201372835",
            "status": "completed",
            "pickup_address": "In_Thị Vải - Tân Thành, Bà Rịa",
            "delivery_address": "Đức Linh L.Đồng - X. Đức Linh",
            "product_detail": "Easy Flow",
            "receiver_name": None,
            "cargo_weight_tons": 30.0,
            "weigh_slip_tonnage": 34320.0,  # lỗi legacy ghi kg
            "weigh_slip_code": None,
            "assigned_vehicle_plate": "50H-891.21",
            "assigned_driver_id": 24,
            "delivery_slip_note": "Đã giao đủ",
            "delivery_slip_ocr_json": None,
        }
        extracted = {
            "readable": True,
            "document_type": "Phiếu xuất kho",
            "slip_number": "0093043",
            "delivery_order_no": "7201372835",
            "sender_name": "Thi Vai",
            "receiver_name": "CÔNG TY TNHH BÊ TÔNG TÂN PHƯỚC ĐỨC LINH",
            "receiver_signer_name": "M. Huyên",
            "delivery_address": "Bình Thuận, Bình Thuận",
            "product_name": "Xi Măng INSEE Easy Flow",
            "plate_number": "50H-89121",
            "net_weight_kg": 34320.0,
            "net_weight_tons": 34.32,
            "receiver_signed": True,
            "verification_warnings": [],
        }

        res = srm.apply_slip_ocr_to_order(
            cur,
            order,
            extracted,
            doc_kind="delivery_slip",
            ocr_summary="Phiếu xuất kho 0093043 - 34.32 tấn",
            force_overwrite_ocr=True,
        )

        self.assertTrue(res["updated"])
        changes = res["changes"]
        # Điền các trường thiếu & chuẩn hóa KG -> tấn
        self.assertEqual(changes["weigh_slip_code"]["after"], "0093043")
        self.assertEqual(changes["weigh_slip_tonnage"]["after"], 34.32)
        self.assertEqual(
            changes["receiver_name"]["after"],
            "CÔNG TY TNHH BÊ TÔNG TÂN PHƯỚC ĐỨC LINH (M. Huyên)",
        )
        # Tuyệt đối KHÔNG ghi đè địa chỉ thật, tên hàng ngắn gọn
        self.assertNotIn("delivery_address", changes)
        self.assertNotIn("pickup_address", changes)
        self.assertNotIn("product_detail", changes)
        # Cập nhật lại cargo_weight_tons theo số tấn thực giao đọc từ Phiếu giao B4
        self.assertEqual(changes["cargo_weight_tons"]["before"], 30.0)
        self.assertEqual(changes["cargo_weight_tons"]["after"], 34.32)
        self.assertEqual(res["warnings"], [])

    def test_low_confidence_delivery_slip_does_not_overwrite_cargo_weight(self):
        cur = MagicMock()
        order = {
            "id": 1699,
            "order_code": "307999-26",
            "status": "completed",
            "pickup_address": "Ht_P.Hữu - Quận 9",
            "delivery_address": "Công trình A",
            "product_detail": "Xi măng rời",
            "receiver_name": "Khách A",
            "cargo_weight_tons": 30.0,
            "weigh_slip_tonnage": 34.1,
            "weigh_slip_code": "307999-26",
            "assigned_vehicle_plate": "50H-891.21",
            "assigned_driver_id": 24,
            "delivery_slip_note": None,
            "delivery_slip_ocr_json": None,
        }
        extracted = {
            "readable": True,
            "confidence": 0.4,
            "net_weight_tons": 39.9,
            "verification_warnings": [],
        }
        res = srm.apply_slip_ocr_to_order(
            cur,
            order,
            extracted,
            doc_kind="delivery_slip",
            ocr_summary="Ảnh mờ",
            force_overwrite_ocr=True,
        )
        self.assertNotIn("cargo_weight_tons", res["changes"])

    def test_apply_slip_ocr_reconciles_unassigned_waiting_order_placeholders_and_warnings(self):
        cur = MagicMock()
        order = {
            "id": 1706,
            "order_code": "ZLO-2212-R1005-01",
            "status": "waiting",
            "pickup_address": "Chờ cập nhật điểm nhận",
            "delivery_address": "Chờ cập nhật điểm giao",
            "product_detail": None,
            "receiver_name": None,
            "cargo_weight_tons": None,
            "weigh_slip_tonnage": 35.8,
            "weigh_slip_code": None,
            "assigned_vehicle_plate": None,
            "assigned_driver_id": None,
            "delivery_slip_note": None,
        }
        extracted = {
            "readable": True,
            "document_type": "Phiếu giao hàng",
            "slip_number": "998877",
            "sender_name": "Cảng Bourbon Bến Lức",
            "delivery_address": "KCN Công Nghệ Cao Long Thành",
            "receiver_name": "CTY TNHH Taiheiyo",
            "product_name": "Xi măng xỉ PCB40",
            "plate_number": "50H-90875",
            "net_weight_kg": 35440.0,
            "net_weight_tons": 35.44,
            "receiver_signed": False,
            "note": "Ảnh gồm 2 phiếu chênh khối lượng (35630 kg vs 35440 kg).",
            "verification_warnings": [],
        }

        def _fake_find_vehicle(_cur, plate):
            if plate == "50H-90875":
                return {"plate_number": "50H-908.75", "default_driver_id": 88}
            return None

        res = srm.apply_slip_ocr_to_order(
            cur,
            order,
            extracted,
            doc_kind="delivery_slip",
            ocr_summary="Phiếu giao 998877",
            set_completed=True,
            force_overwrite_ocr=True,
            find_vehicle_fn=_fake_find_vehicle,
        )

        changes = res["changes"]
        self.assertEqual(changes["pickup_address"]["after"], "Cảng Bourbon Bến Lức")
        self.assertEqual(changes["delivery_address"]["after"], "KCN Công Nghệ Cao Long Thành")
        self.assertEqual(changes["product_detail"]["after"], "Xi măng xỉ PCB40")
        self.assertEqual(changes["cargo_weight_tons"]["after"], 35.44)
        self.assertEqual(changes["assigned_vehicle_plate"]["after"], "50H-908.75")
        self.assertEqual(changes["assigned_driver_id"]["after"], 88)
        self.assertEqual(changes["status"]["after"], "completed")
        # Không ghi đè weigh_slip_tonnage B2 hợp lệ (35.8) bằng B4 (35.44), thay vào đó ghi cảnh báo
        self.assertNotIn("weigh_slip_tonnage", changes)
        self.assertTrue(any("Chênh lệch KL" in w for w in res["warnings"]))
        self.assertTrue(any("chưa thấy chữ ký" in w for w in res["warnings"]))
        self.assertTrue(any("2 phiếu" in w for w in res["warnings"]))
        self.assertIn("delivery_slip_note", changes)

    def test_apply_slip_ocr_external_plate_uses_savepoint_and_handles_fk_error(self):
        cur = MagicMock()

        def _exec_side_effect(sql, params=None):
            if "SET assigned_vehicle_plate" in sql:
                raise RuntimeError("ForeignKeyViolation")
            return None

        cur.execute.side_effect = _exec_side_effect
        order = {
            "id": 1800,
            "order_code": "EXT-001",
            "status": "waiting",
            "pickup_address": "Vĩnh Tân",
            "delivery_address": "Đức Linh",
            "assigned_vehicle_plate": None,
            "assigned_driver_id": None,
        }
        extracted = {
            "readable": True,
            "slip_number": "EXT-99",
            "plate_number": "60C-999.88",
            "net_weight_tons": 32.0,
        }
        res = srm.apply_slip_ocr_to_order(
            cur,
            order,
            extracted,
            doc_kind="delivery_slip",
            find_vehicle_fn=lambda _c, _p: None,
        )
        sqls = [c.args[0] for c in cur.execute.call_args_list]
        self.assertIn("SAVEPOINT sp_slip_ext_plate", sqls)
        self.assertIn("ROLLBACK TO SAVEPOINT sp_slip_ext_plate", sqls)
        self.assertNotIn("assigned_vehicle_plate", res["changes"])
        self.assertTrue(any("60C-999.88" in w for w in res["warnings"]))

    def test_unreadable_ocr_does_not_modify_business_fields(self):
        cur = MagicMock()
        order = {
            "id": 1801,
            "order_code": "UNR-001",
            "status": "completed",
            "pickup_address": "Chờ cập nhật điểm nhận",
            "delivery_address": "Chờ cập nhật điểm giao",
            "weigh_slip_tonnage": 34000.0,
            "receiver_name": None,
        }
        extracted = {
            "readable": False,
            "summary": "Ảnh mờ không đọc được",
            "receiver_name": "Rác",
            "net_weight_tons": 12.34,
        }
        res = srm.apply_slip_ocr_to_order(
            cur,
            order,
            extracted,
            doc_kind="delivery_slip",
            force_overwrite_ocr=True,
        )
        self.assertEqual(res["updated_fields"], [])
        self.assertEqual(res["warnings"], [])

    def test_save_order_slip_ocr_result_delivery_slip_reconciles_and_emits(self):
        order_row = {
            "id": 1695,
            "order_code": "5337",
            "status": "completed",
            "pickup_address": "Vĩnh Tân",
            "delivery_address": "889",
            "product_detail": "tro bay",
            "receiver_name": None,
            "cargo_weight_tons": 30.0,
            "weigh_slip_tonnage": 34150.0,
            "weigh_slip_code": None,
            "assigned_vehicle_plate": "50E-147.73",
            "assigned_driver_id": 41,
            "delivery_slip_note": None,
            "delivery_slip_ocr_json": None,
        }
        ocr_res = {
            "success": True,
            "readable": True,
            "summary": "Phiếu giao Tro Bay 34.15 tấn",
            "extracted": {
                "readable": True,
                "document_type": "Phiếu giao hàng",
                "slip_number": "PG-5337",
                "plate_number": "50E-14773",
                "receiver_name": "889",
                "receiver_signer_name": "Đặng Văn Nhân",
                "net_weight_kg": 34150.0,
                "net_weight_tons": 34.15,
                "receiver_signed": True,
            },
        }
        cur = MagicMock()
        cur.fetchone.return_value = order_row
        conn = MagicMock()
        conn.cursor.return_value = cur

        with patch.object(backend_main, "get_db", return_value=conn), \
             patch.object(backend_main, "log_driver_activity") as log_mock, \
             patch.object(backend_main, "_emit_event") as emit_mock:
            backend_main._save_order_slip_ocr_result(1695, "delivery_slip", ocr_res)

        conn.commit.assert_called_once()
        log_mock.assert_called_once()
        self.assertEqual(log_mock.call_args.kwargs["action"], "ORDER_SLIP_OCR_RECONCILE")
        emit_mock.assert_called_once()
        payload = emit_mock.call_args.args[1]
        self.assertEqual(payload["source"], "app_step4_slip_ocr")
        self.assertIn("weigh_slip_tonnage", payload["updated_fields"])
        self.assertIn("weigh_slip_code", payload["updated_fields"])
        self.assertIn("receiver_name", payload["updated_fields"])

    def test_zalo_already_completed_branch_supplements_missing_fields_without_status_change(self):
        tz_vn = timezone(timedelta(hours=7))
        msg_row = {
            "id": 2201,
            "group_id": "grp_khach_1",
            "group_name": "Nhóm Đức Linh",
            "direction": "incoming",
            "sender_id": "tx_ngoai_1",
            "sender_name": "Tài xế ngoài A",
            "msg_type": "image",
            "text_content": "",
            "attachments": [{"type": "image", "url": "https://cdn.zalo.me/slip_2201.jpg"}],
            "sent_at": datetime(2026, 12, 22, 9, 10, tzinfo=tz_vn),
            "received_at": datetime(2026, 12, 22, 9, 10, tzinfo=tz_vn),
            "slip_check_status": None,
        }
        completed_order = {
            "id": 1682,
            "order_code": "7201372835",
            "status": "completed",
            "assigned_vehicle_plate": "50H-891.21",
            "pickup_address": "In_Thị Vải",
            "delivery_address": "Đức Linh",
            "product_detail": "Easy Flow",
            "receiver_name": None,
            "weigh_slip_code": None,
            "weigh_slip_tonnage": None,
            "cargo_weight_tons": 30.0,
            "delivery_slip_ocr_json": {"readable": False},
        }
        fake_dl = MagicMock()
        fake_dl.status_code = 200
        fake_dl.content = b"\xff\xd8\xff" + b"0" * 2048
        fake_dl.headers = {"Content-Type": "image/jpeg"}
        ocr_ok = {
            "success": True,
            "readable": True,
            "summary": "Phiếu xuất kho 0093043 - 34.32 tấn",
            "extracted": {
                "readable": True,
                "document_type": "Phiếu xuất kho",
                "slip_number": "0093043",
                "delivery_order_no": "7201372835",
                "plate_number": "50H-89121",
                "receiver_name": "BÊ TÔNG TÂN PHƯỚC ĐỨC LINH",
                "receiver_signer_name": "M. Huyên",
                "net_weight_kg": 34320.0,
                "net_weight_tons": 34.32,
                "receiver_signed": True,
            },
        }
        cur_read = MagicMock()
        cur_read.fetchone.return_value = msg_row
        conn_read = MagicMock()
        conn_read.cursor.return_value = cur_read

        cur_write = MagicMock()
        cur_write.fetchall.return_value = [completed_order]
        conn_write = MagicMock()
        conn_write.cursor.return_value = cur_write

        with patch.object(backend_main, "get_db", side_effect=[conn_read, conn_write]), \
             patch.object(backend_main.requests, "get", return_value=fake_dl), \
             patch.object(backend_main, "run_order_slip_ocr", return_value=ocr_ok), \
             patch.object(backend_main, "_save_zalo_slip_image_to_uploads", return_value="/uploads/orders/z_1682.jpg"), \
             patch.object(backend_main, "log_driver_activity") as log_mock, \
             patch.object(backend_main, "_emit_event") as emit_mock:
            out = backend_main._verify_and_complete_order_from_zalo_message(2201, force=True)

        self.assertEqual(out["slip_check_status"], "already_completed")
        self.assertEqual(out["order_status"], "completed")
        self.assertIn("weigh_slip_code", out["reconciled_fields"])
        self.assertIn("weigh_slip_tonnage", out["reconciled_fields"])
        self.assertIn("receiver_name", out["reconciled_fields"])
        write_sqls = [c.args[0] for c in cur_write.execute.call_args_list]
        self.assertFalse(any("status = 'completed'" in s for s in write_sqls))
        log_mock.assert_called_once()
        self.assertEqual(log_mock.call_args.kwargs["action"], "ORDER_ZALO_SLIP_RECONCILE")
        emit_mock.assert_called_once()

    def test_step4_dispatches_ocr_only_fallback_when_zalo_group_missing(self):
        driver = {"id": 57, "username": "taixe_test", "full_name": "Kim Vết", "roles": ["driver"]}
        existing_order = {
            "id": 910,
            "order_code": "SM-910",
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
        completed_order = {**existing_order, "delivery_slip_photo_url": "/uploads/orders/b4.jpg", "status": "completed"}
        cur = MagicMock()
        cur.fetchone.side_effect = [existing_order, completed_order]
        conn = MagicMock()
        conn.cursor.return_value = cur

        payload = backend_main.OrderAttachmentSubmit(
            photo_type="delivery_slip",
            photo_base64="/uploads/orders/b4.jpg",
            gps_lat=10.7769,
            gps_lng=106.7009,
            gps_accuracy=10.0,
        )
        with patch.object(backend_main, "get_db", return_value=conn), \
             patch.object(backend_main, "_save_order_photo", return_value="/uploads/orders/b4.jpg"), \
             patch.object(backend_main, "ZALO_OA_ORDER_TEST_GROUP_ID", ""), \
             patch.object(backend_main, "_lookup_customer_zalo_info", return_value={"group_id": "", "group_name": ""}), \
             patch.object(backend_main, "_dispatch_order_step_zalo_background") as zalo_mock, \
             patch.object(backend_main, "_dispatch_order_slip_ocr_only_background") as ocr_only_mock, \
             patch.object(backend_main, "log_driver_activity"):
            backend_main.submit_order_attachment(910, payload, current_user=driver)

        zalo_mock.assert_not_called()
        ocr_only_mock.assert_called_once()
        self.assertEqual(ocr_only_mock.call_args.kwargs["order_id"], 910)
        self.assertEqual(ocr_only_mock.call_args.kwargs["ptype"], "delivery_slip")


if __name__ == "__main__":
    unittest.main()
