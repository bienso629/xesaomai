import sys
import unittest
from datetime import datetime, timedelta, timezone
from pathlib import Path
from unittest.mock import MagicMock, patch

BACKEND_DIR = Path(__file__).resolve().parents[1]
if str(BACKEND_DIR) not in sys.path:
    sys.path.insert(0, str(BACKEND_DIR))

import main as backend_main


class ZaloGroupMessageMonitorTests(unittest.TestCase):
    def test_extract_zalo_group_webhook_text_image_file_oa_and_system(self):
        # 1. Tin nhắn chữ từ thành viên nhóm TEST GỬI ẢNH (timestamp epoch ms)
        # 1796380298504 ms = 2026-12-04 17:31:38+07:00
        ts_ms = int(datetime(2026, 12, 4, 10, 31, 38, tzinfo=timezone.utc).timestamp() * 1000)
        text_payload = {
            "event_name": "user_send_group_text",
            "app_id": "12345",
            "oa_id": "581594731516060183",
            "sender": {"id": "6718390707777662826", "display_name": "Kieu Oanh"},
            "recipient": {"id": "614a90dc56b3bfede6a2"},
            "message": {
                "msg_id": "msg_test_001",
                "text": "Alo kiểm tra theo dõi tin nhắn nhóm TEST GỬI ẢNH",
            },
            "timestamp": str(ts_ms),
        }
        ext = backend_main._extract_zalo_group_message_from_webhook(text_payload)
        self.assertIsNotNone(ext)
        self.assertEqual(ext["group_id"], "614a90dc56b3bfede6a2")
        self.assertEqual(ext["direction"], "incoming")
        self.assertEqual(ext["sender_id"], "6718390707777662826")
        self.assertEqual(ext["sender_name"], "Kieu Oanh")
        self.assertEqual(ext["msg_type"], "text")
        self.assertEqual(ext["zalo_msg_id"], "msg_test_001")
        self.assertIn("TEST GỬI ẢNH", ext["text_content"])
        self.assertEqual(ext["sent_at"].strftime("%H:%M %d/%m/%Y"), "17:31 04/12/2026")

        # 2. Tin nhắn ảnh đính kèm dạng nested payload
        img_payload = {
            "event_name": "user_send_group_image",
            "sender": {"id": "6718390707777662826"},
            "recipient": {"id": "614a90dc56b3bfede6a2"},
            "message": {
                "msg_id": "msg_img_002",
                "attachments": [
                    {
                        "type": "image",
                        "payload": {
                            "url": "https://cdn.zalo.me/full.jpg",
                            "thumbnail": "https://cdn.zalo.me/thumb.jpg",
                            "description": "Phiếu cân xe 50H-449.66",
                        },
                    }
                ],
            },
            "timestamp": ts_ms,
        }
        ext_img = backend_main._extract_zalo_group_message_from_webhook(img_payload)
        self.assertIsNotNone(ext_img)
        self.assertEqual(ext_img["msg_type"], "image")
        self.assertEqual(ext_img["text_content"], "Phiếu cân xe 50H-449.66")
        self.assertEqual(len(ext_img["attachments"]), 1)
        self.assertEqual(ext_img["attachments"][0]["url"], "https://cdn.zalo.me/full.jpg")
        self.assertEqual(ext_img["attachments"][0]["thumbnail"], "https://cdn.zalo.me/thumb.jpg")

        # 3. Tin nhắn OA gửi ra
        oa_payload = {
            "event_name": "oa_send_group_text",
            "oa_id": "581594731516060183",
            "sender": {"id": "581594731516060183"},
            "recipient": {"id": "614a90dc56b3bfede6a2"},
            "message": {"msg_id": "msg_oa_003", "text": "B4. Giao hàng xong"},
            "timestamp": ts_ms,
        }
        ext_oa = backend_main._extract_zalo_group_message_from_webhook(oa_payload)
        self.assertEqual(ext_oa["direction"], "outgoing")
        self.assertEqual(ext_oa["sender_name"], "Zalo OA Sao Mai")

        # 4. Sự kiện tham gia nhóm (system)
        sys_payload = {
            "event_name": "user_join_group",
            "sender": {"id": "99999"},
            "recipient": {"id": "614a90dc56b3bfede6a2"},
            "timestamp": ts_ms,
        }
        ext_sys = backend_main._extract_zalo_group_message_from_webhook(sys_payload)
        self.assertEqual(ext_sys["direction"], "system")
        self.assertEqual(ext_sys["msg_type"], "system")
        self.assertEqual(ext_sys["text_content"], "Thành viên tham gia nhóm")

        # 5. Sự kiện không phải nhóm (chat 1-1) -> bỏ qua
        non_group = {
            "event_name": "user_send_text",
            "sender": {"id": "111"},
            "recipient": {"id": "581594731516060183"},
            "message": {"text": "Xin chào OA"},
        }
        self.assertIsNone(backend_main._extract_zalo_group_message_from_webhook(non_group))

    def test_webhook_persists_group_message_and_resolves_member_name(self):
        cur = MagicMock()
        conn = MagicMock()
        conn.cursor.return_value = cur

        payload = {
            "event_name": "user_send_group_text",
            "sender": {"id": "6718390707777662826"},
            "recipient": {"id": "614a90dc56b3bfede6a2"},
            "message": {"msg_id": "m_991", "text": "Xe 50H đã tới cổng"},
            "timestamp": "1796380298504",
        }
        with patch.object(backend_main, "get_db", return_value=conn), \
             patch.object(backend_main, "_upsert_chat_group_member", return_value="Kieu Oanh") as up_mem, \
             patch.object(backend_main, "_save_zalo_group_message", return_value=501) as save_msg:
            res = backend_main.zalo_oa_webhook(payload)

        self.assertTrue(res["received"])
        self.assertEqual(res["group_id"], "614a90dc56b3bfede6a2")
        self.assertEqual(res["saved_message_id"], 501)
        up_mem.assert_called_once_with("614a90dc56b3bfede6a2", "6718390707777662826", fallback_name="")
        save_kwargs = save_msg.call_args.kwargs
        self.assertEqual(save_kwargs["group_id"], "614a90dc56b3bfede6a2")
        self.assertEqual(save_kwargs["sender_name"], "Kieu Oanh")
        self.assertEqual(save_kwargs["text_content"], "Xe 50H đã tới cổng")
        self.assertEqual(save_kwargs["zalo_msg_id"], "m_991")
        self.assertTrue(save_kwargs["allow_auto_order"])

    def test_query_saved_chat_groups_pins_test_group_first_and_sorts_latest_messages(self):
        tz_vn = timezone(timedelta(hours=7))
        cur = MagicMock()
        cur.fetchall.side_effect = [
            # 1. zalo_oa_chat_groups
            [
                {
                    "group_id": "grp_alpha",
                    "name": "Alpha Customer",
                    "type": "oa_group",
                    "member_count": 5,
                    "avatar": "",
                    "group_link": "",
                    "description": "",
                    "status": "enabled",
                    "updated_at": datetime(2026, 12, 4, 10, 0, tzinfo=tz_vn),
                },
                {
                    "group_id": "grp_active",
                    "name": "Đại Lộc Phát",
                    "type": "oa_group",
                    "member_count": 17,
                    "avatar": "",
                    "group_link": "",
                    "description": "",
                    "status": "enabled",
                    "updated_at": datetime(2026, 12, 4, 17, 30, tzinfo=tz_vn),
                },
                {
                    "group_id": "614a90dc56b3bfede6a2",
                    "name": "TEST GỬI ẢNH",
                    "type": "oa_group",
                    "member_count": 3,
                    "avatar": "",
                    "group_link": "",
                    "description": "",
                    "status": "enabled",
                    "updated_at": datetime(2026, 12, 4, 17, 26, tzinfo=tz_vn),
                },
            ],
            # 2. customers
            [],
            # 3. message counts
            [
                {"group_id": "grp_active", "cnt": 4},
                {"group_id": "614a90dc56b3bfede6a2", "cnt": 2},
            ],
            # 4. latest messages
            [
                {
                    "group_id": "grp_active",
                    "sender_id": "u1",
                    "sender_name": "Tú Võ",
                    "member_display_name": "Tú Võ",
                    "direction": "incoming",
                    "msg_type": "text",
                    "text_content": "Cho 2 xe tro bay",
                    "attachments": [],
                    "sent_at": datetime(2026, 12, 4, 17, 32, tzinfo=tz_vn),
                },
                {
                    "group_id": "614a90dc56b3bfede6a2",
                    "sender_id": "u2",
                    "sender_name": "Kieu Oanh",
                    "member_display_name": "Kieu Oanh",
                    "direction": "incoming",
                    "msg_type": "image",
                    "text_content": "",
                    "attachments": [{"type": "image", "url": "https://x/a.jpg"}],
                    "sent_at": datetime(2026, 12, 4, 17, 26, tzinfo=tz_vn),
                },
            ],
        ]

        groups = backend_main._zalo_query_saved_chat_groups(cur)
        self.assertEqual([g["group_id"] for g in groups], [
            "614a90dc56b3bfede6a2",
            "grp_active",
            "grp_alpha",
        ])
        self.assertTrue(groups[0]["is_test_group"])
        self.assertEqual(groups[0]["message_count"], 2)
        self.assertEqual(groups[0]["last_message_text"], "[Hình ảnh]")
        self.assertEqual(groups[0]["last_message_sender"], "Kieu Oanh")
        self.assertEqual(groups[1]["message_count"], 4)
        self.assertEqual(groups[1]["last_message_text"], "Cho 2 xe tro bay")
        self.assertEqual(groups[2]["message_count"], 0)

    def test_get_group_messages_returns_chronological_order_and_has_more(self):
        tz_vn = timezone(timedelta(hours=7))
        cur = MagicMock()
        cur.fetchone.side_effect = [
            {
                "group_id": "614a90dc56b3bfede6a2",
                "name": "TEST GỬI ẢNH",
                "type": "oa_group",
                "member_count": 3,
                "avatar": "",
                "group_link": "",
                "description": "",
                "status": "enabled",
                "updated_at": datetime(2026, 12, 4, 17, 26, tzinfo=tz_vn),
            },
            {"cnt": 3},
        ]
        # Query limit=2 fetches limit+1=3 rows in DESC order -> has_more=True, returns 2 rows in ASC order
        cur.fetchall.side_effect = [
            [],  # customers
            [
                {
                    "id": 12,
                    "group_id": "614a90dc56b3bfede6a2",
                    "zalo_msg_id": "m12",
                    "event_name": "oa_send_group_text",
                    "direction": "outgoing",
                    "sender_id": None,
                    "sender_name": "Zalo OA Sao Mai",
                    "member_display_name": None,
                    "sender_avatar": None,
                    "msg_type": "text",
                    "text_content": "Tin mới nhất",
                    "attachments": [],
                    "quote_msg_id": None,
                    "sent_at": datetime(2026, 12, 4, 17, 27, tzinfo=tz_vn),
                    "received_at": datetime(2026, 12, 4, 17, 27, tzinfo=tz_vn),
                },
                {
                    "id": 11,
                    "group_id": "614a90dc56b3bfede6a2",
                    "zalo_msg_id": "m11",
                    "event_name": "user_send_group_text",
                    "direction": "incoming",
                    "sender_id": "u_oanh",
                    "sender_name": None,
                    "member_display_name": "Kieu Oanh",
                    "sender_avatar": None,
                    "msg_type": "text",
                    "text_content": "Tin trước đó",
                    "attachments": [],
                    "quote_msg_id": None,
                    "sent_at": datetime(2026, 12, 4, 17, 26, tzinfo=tz_vn),
                    "received_at": datetime(2026, 12, 4, 17, 26, tzinfo=tz_vn),
                },
                {
                    "id": 10,
                    "group_id": "614a90dc56b3bfede6a2",
                    "zalo_msg_id": "m10",
                    "event_name": "user_send_group_text",
                    "direction": "incoming",
                    "sender_id": "u_oanh",
                    "sender_name": "Kieu Oanh",
                    "member_display_name": "Kieu Oanh",
                    "sender_avatar": None,
                    "msg_type": "text",
                    "text_content": "Tin cũ hơn nữa",
                    "attachments": [],
                    "quote_msg_id": None,
                    "sent_at": datetime(2026, 12, 4, 17, 25, tzinfo=tz_vn),
                    "received_at": datetime(2026, 12, 4, 17, 25, tzinfo=tz_vn),
                },
            ],
        ]
        conn = MagicMock()
        conn.cursor.return_value = cur

        with patch.object(backend_main, "get_db", return_value=conn):
            resp = backend_main.zalo_oa_chat_group_messages(
                "614a90dc56b3bfede6a2",
                limit=2,
                before_id=None,
                after_id=None,
                search=None,
                current_user={"username": "admin", "roles": ["admin"]},
            )

        self.assertTrue(resp["has_more"])
        self.assertEqual(resp["total"], 3)
        self.assertEqual(resp["group"]["name"], "TEST GỬI ẢNH")
        self.assertTrue(resp["group"]["is_test_group"])
        self.assertEqual([m["id"] for m in resp["messages"]], [11, 12])
        # Tự backfill sender_name từ member_display_name khi sender_name bị trống
        self.assertEqual(resp["messages"][0]["sender_name"], "Kieu Oanh")
        self.assertEqual(resp["messages"][0]["sent_at_vn"], "17:26 04/12/2026")
        self.assertEqual(resp["messages"][1]["direction"], "outgoing")

    def test_parse_zalo_conversation_history_item_and_pagination(self):
        ts1_ms = int(datetime(2026, 12, 4, 2, 0, 0, tzinfo=timezone.utc).timestamp() * 1000)  # 09:00 +07
        ts2_ms = int(datetime(2026, 12, 4, 2, 5, 0, tzinfo=timezone.utc).timestamp() * 1000)  # 09:05 +07

        photo_item = {
            "src": 1,
            "time": ts2_ms,
            "type": "photo",
            "thumb": "https://cdn.zalo.me/thumb.jpg",
            "url": "https://cdn.zalo.me/full.jpg",
            "description": "Ảnh phiếu cân cũ",
            "message_id": "hist_msg_02",
            "from_id": "6718390707777662826",
            "from_display_name": "Kieu Oanh",
            "from_avatar": "https://cdn.zalo.me/ava.jpg",
            "group_id": "614a90dc56b3bfede6a2",
        }
        oa_text_item = {
            "src": 0,
            "time": ts1_ms,
            "type": "text",
            "message": "OA thông báo đơn cũ",
            "message_id": "hist_msg_01",
            "from_id": "581594731516060183",
            "from_display_name": "Xi Măng Sao Mai",
            "group_id": "614a90dc56b3bfede6a2",
        }

        parsed_photo = backend_main._parse_zalo_conversation_history_item(photo_item, "614a90dc56b3bfede6a2")
        self.assertEqual(parsed_photo["direction"], "incoming")
        self.assertEqual(parsed_photo["msg_type"], "image")
        self.assertEqual(parsed_photo["sender_name"], "Kieu Oanh")
        self.assertEqual(parsed_photo["text_content"], "Ảnh phiếu cân cũ")
        self.assertEqual(parsed_photo["attachments"][0]["url"], "https://cdn.zalo.me/full.jpg")
        self.assertEqual(parsed_photo["sent_at"].strftime("%H:%M %d/%m/%Y"), "09:05 04/12/2026")

        parsed_oa = backend_main._parse_zalo_conversation_history_item(oa_text_item, "614a90dc56b3bfede6a2")
        self.assertEqual(parsed_oa["direction"], "outgoing")
        self.assertEqual(parsed_oa["msg_type"], "text")
        self.assertEqual(parsed_oa["sender_name"], "Xi Măng Sao Mai")
        self.assertEqual(parsed_oa["sent_at"].strftime("%H:%M %d/%m/%Y"), "09:00 04/12/2026")

        # Kiểm thử phân trang 2 trang (batch_size=1 -> gọi offset=0, offset=1, rồi dừng khi trang 3 rỗng)
        resp_p1 = MagicMock()
        resp_p1.json.return_value = {"error": 0, "message": "Success", "data": [photo_item]}
        resp_p2 = MagicMock()
        resp_p2.json.return_value = {"error": 0, "message": "Success", "data": [oa_text_item]}
        resp_p3 = MagicMock()
        resp_p3.json.return_value = {"error": 0, "message": "Success", "data": []}

        with patch.object(backend_main.requests, "get", side_effect=[resp_p1, resp_p2, resp_p3]) as get_mock, \
             patch.object(backend_main, "_zalo_appsecret_proof", return_value="proof_ok"):
            items = backend_main._zalo_fetch_group_conversation_history(
                "tok_live", "614a90dc56b3bfede6a2", max_messages=10, batch_size=1
            )

        self.assertEqual(len(items), 2)
        self.assertEqual([i["zalo_msg_id"] for i in items], ["hist_msg_02", "hist_msg_01"])
        self.assertEqual(get_mock.call_count, 3)

    def test_sync_group_history_returns_424_on_zalo_minus_212_and_succeeds_when_permitted(self):
        staff = {"username": "admin", "roles": ["admin"]}

        # 1. Zalo trả -212 -> endpoint trả HTTP 424 hướng dẫn cấp quyền rõ ràng
        resp_212 = MagicMock()
        resp_212.json.return_value = {"error": -212, "message": "App has not registed this api"}
        with patch.object(backend_main, "_require_zalo_oa_enabled"), \
             patch.object(backend_main, "_zalo_configured", return_value=True), \
             patch.object(backend_main, "_zalo_get_valid_token_or_http_error", return_value="tok_live"), \
             patch.object(backend_main, "_zalo_appsecret_proof", return_value="proof_ok"), \
             patch.object(backend_main.requests, "get", return_value=resp_212):
            with self.assertRaises(backend_main.HTTPException) as ctx:
                backend_main.zalo_oa_sync_chat_group_messages(
                    "614a90dc56b3bfede6a2",
                    body=backend_main.ZaloGroupHistorySyncIn(max_messages=50),
                    current_user=staff,
                )
        self.assertEqual(ctx.exception.status_code, 424)
        self.assertIn("-212", str(ctx.exception.detail))
        self.assertIn("/v3.0/oa/group/conversation", str(ctx.exception.detail))

        # 2. Khi Zalo đã cấp quyền -> lưu toàn bộ tin nhắn cũ và trả thống kê chuẩn
        ts_ms = int(datetime(2026, 12, 4, 2, 10, 0, tzinfo=timezone.utc).timestamp() * 1000)
        resp_ok = MagicMock()
        resp_ok.json.return_value = {
            "error": 0,
            "message": "Success",
            "data": [
                {
                    "src": 1,
                    "time": ts_ms,
                    "type": "text",
                    "message": "Tin nhắn cũ từ tuần trước",
                    "message_id": "old_001",
                    "from_id": "6718390707777662826",
                    "from_display_name": "Kieu Oanh",
                    "group_id": "614a90dc56b3bfede6a2",
                }
            ],
        }
        cur = MagicMock()
        cur.fetchone.return_value = {"cnt": 5}
        conn = MagicMock()
        conn.cursor.return_value = cur

        with patch.object(backend_main, "_require_zalo_oa_enabled"), \
             patch.object(backend_main, "_zalo_configured", return_value=True), \
             patch.object(backend_main, "_zalo_get_valid_token_or_http_error", return_value="tok_live"), \
             patch.object(backend_main, "_zalo_appsecret_proof", return_value="proof_ok"), \
             patch.object(backend_main.requests, "get", return_value=resp_ok), \
             patch.object(backend_main, "_upsert_chat_group_member", return_value="Kieu Oanh") as up_mem, \
             patch.object(backend_main, "_save_zalo_group_message", return_value=77) as save_msg, \
             patch.object(backend_main, "get_db", return_value=conn):
            out = backend_main.zalo_oa_sync_chat_group_messages(
                "614a90dc56b3bfede6a2",
                body=backend_main.ZaloGroupHistorySyncIn(max_messages=50),
                current_user=staff,
            )

        self.assertTrue(out["success"])
        self.assertEqual(out["fetched"], 1)
        self.assertEqual(out["saved"], 1)
        self.assertEqual(out["total"], 5)
        up_mem.assert_called_once()
        save_msg.assert_called_once()
        self.assertFalse(save_msg.call_args.kwargs["allow_auto_order"])

        # 3. Sync-all dừng ngay tại nhóm đầu tiên khi gặp -212 (không gọi phí quota các nhóm còn lại)
        cur_all = MagicMock()
        conn_all = MagicMock()
        conn_all.cursor.return_value = cur_all
        with patch.object(backend_main, "_require_zalo_oa_enabled"), \
             patch.object(backend_main, "_zalo_configured", return_value=True), \
             patch.object(backend_main, "_zalo_get_valid_token_or_http_error", return_value="tok_live"), \
             patch.object(backend_main, "get_db", return_value=conn_all), \
             patch.object(
                 backend_main,
                 "_zalo_query_saved_chat_groups",
                 return_value=[
                     {"group_id": "614a90dc56b3bfede6a2", "name": "TEST GỬI ẢNH"},
                     {"group_id": "grp_2", "name": "Nhóm 2"},
                 ],
             ), \
             patch.object(backend_main, "_zalo_appsecret_proof", return_value="proof_ok"), \
             patch.object(backend_main.requests, "get", return_value=resp_212) as get_all_mock:
            with self.assertRaises(backend_main.HTTPException) as ctx_all:
                backend_main.zalo_oa_sync_all_chat_groups_messages(current_user=staff)
        self.assertEqual(ctx_all.exception.status_code, 424)
        self.assertEqual(get_all_mock.call_count, 1)

    def test_fetch_conversation_history_recovers_from_zalo_offset_40_bug_with_zero_gaps(self):
        # Mô phỏng đúng lỗi thật từ Zalo OpenAPI: nhóm có 69 tin nhắn, nhưng offset=40, 60 trả error=-1
        base_ts_ms = int(datetime(2026, 12, 4, 10, 0, 0, tzinfo=timezone.utc).timestamp() * 1000)
        all_69 = [
            {
                "src": 1 if i % 2 == 0 else 0,
                "time": base_ts_ms - i * 60_000,
                "type": "voice" if i == 5 else "text",
                "message": f"Tin nhắn số {i}",
                "url": "https://cdn.zalo.me/v5.aac" if i == 5 else "",
                "message_id": f"msg_{i:03d}",
                "from_id": "6718390707777662826",
                "from_display_name": "Kieu Oanh",
                "group_id": "614a90dc56b3bfede6a2",
            }
            for i in range(69)
        ]
        called_offsets = []

        def fake_get(url, headers=None, params=None, timeout=20):
            off = int(params["offset"])
            cnt = int(params["count"])
            called_offsets.append(off)
            resp = MagicMock()
            if off >= 40 and off % 20 == 0:
                resp.json.return_value = {"error": -1, "message": "Error fetching messages: -2"}
            else:
                resp.json.return_value = {
                    "error": 0,
                    "message": "Success",
                    "data": all_69[off : off + cnt],
                }
            return resp

        with patch.object(backend_main.requests, "get", side_effect=fake_get), \
             patch.object(backend_main, "_zalo_appsecret_proof", return_value="proof_ok"):
            items = backend_main._zalo_fetch_group_conversation_history(
                "tok_live", "614a90dc56b3bfede6a2", max_messages=200, batch_size=10
            )

        self.assertEqual(len(items), 69)
        self.assertEqual([it["zalo_msg_id"] for it in items], [f"msg_{i:03d}" for i in range(69)])
        # Tin type='voice' được chuẩn hóa về 'audio'
        self.assertEqual(items[5]["msg_type"], "audio")
        # Đã tự né mốc offset=40 bằng cách lùi về 39 -> 49 -> 59 -> 69
        self.assertIn(40, called_offsets)
        self.assertIn(39, called_offsets)
        self.assertIn(49, called_offsets)
        self.assertIn(59, called_offsets)

    def test_fetch_conversation_history_retries_transient_empty_json_response(self):
        base_ts_ms = int(datetime(2026, 12, 4, 10, 0, 0, tzinfo=timezone.utc).timestamp() * 1000)
        resp_bad = MagicMock()
        resp_bad.json.side_effect = ValueError("Expecting value: line 1 column 1 (char 0)")
        resp_ok = MagicMock()
        resp_ok.json.return_value = {
            "error": 0,
            "message": "Success",
            "data": [
                {
                    "src": 1,
                    "time": base_ts_ms,
                    "type": "text",
                    "message": "Phục hồi sau lỗi rỗng tạm thời",
                    "message_id": "recover_001",
                    "from_id": "u1",
                    "from_display_name": "Kieu Oanh",
                    "group_id": "614a90dc56b3bfede6a2",
                }
            ],
        }
        with patch.object(backend_main.requests, "get", side_effect=[resp_bad, resp_ok]), \
             patch.object(backend_main, "_zalo_appsecret_proof", return_value="proof_ok"), \
             patch.object(backend_main.time, "sleep"):
            items = backend_main._zalo_fetch_group_conversation_history(
                "tok_live", "614a90dc56b3bfede6a2", max_messages=10, batch_size=10
            )
        self.assertEqual(len(items), 1)
        self.assertEqual(items[0]["zalo_msg_id"], "recover_001")

    def test_get_group_messages_uses_composite_sent_at_id_cursor(self):
        cur = MagicMock()
        cur.fetchone.side_effect = [
            {
                "group_id": "614a90dc56b3bfede6a2",
                "name": "TEST GỬI ẢNH",
                "type": "oa_group",
                "member_count": 3,
                "avatar": "",
                "group_link": "",
                "description": "",
                "status": "enabled",
                "updated_at": None,
            },
            {"cnt": 10},
        ]
        cur.fetchall.side_effect = [[], []]
        conn = MagicMock()
        conn.cursor.return_value = cur

        with patch.object(backend_main, "get_db", return_value=conn):
            backend_main.zalo_oa_chat_group_messages(
                "614a90dc56b3bfede6a2",
                limit=20,
                before_id=None,
                after_id=2,
                search=None,
                current_user={"username": "admin", "roles": ["admin"]},
            )

        # Kiểm tra câu SQL truy vấn tin mới dùng khóa kép (m.sent_at, m.id) > (...) thay vì m.id > 2
        executed_sqls = [call.args[0] for call in cur.execute.call_args_list]
        self.assertTrue(
            any("(m.sent_at, m.id) > (SELECT a.sent_at, a.id FROM zalo_oa_group_messages a WHERE a.id = %s)" in sql for sql in executed_sqls)
        )

    def test_zalo_slip_validation_accepts_valid_slips_and_rejects_invalid(self):
        # 1. Phiếu xuất kho / phiếu giao hợp lệ (mẫu thật INSEE đơn 7201363135)
        valid_delivery = {
            "readable": True,
            "document_type": "PHIẾU XUẤT KHO",
            "slip_number": "0305629",
            "delivery_order_no": "7201363135",
            "plate_number": "50E-65665",
            "gross_weight_kg": 52050.0,
            "tare_weight_kg": 17990.0,
            "net_weight_kg": 34060.0,
            "net_weight_tons": 34.06,
            "receiver_signed": True,
        }
        ok, kind, reasons = backend_main._validate_zalo_slip_ocr(valid_delivery)
        self.assertTrue(ok)
        self.assertEqual(kind, "delivery_slip")
        self.assertEqual(reasons, [])

        # 2. Phiếu cân xe hợp lệ (mẫu thật Vicem Hà Tiên đơn 286313-26)
        valid_weigh = {
            "readable": True,
            "document_type": "PHIẾU CÂN XE",
            "slip_number": "286313-26",
            "delivery_order_no": "286313-26",
            "plate_number": "51C 63554",
            "gross_weight_kg": 48380.0,
            "tare_weight_kg": 15890.0,
            "net_weight_kg": 32490.0,
            "net_weight_tons": 32.49,
            "receiver_signed": True,
        }
        ok2, kind2, reasons2 = backend_main._validate_zalo_slip_ocr(valid_weigh)
        self.assertTrue(ok2)
        self.assertEqual(kind2, "weigh_slip")
        self.assertEqual(reasons2, [])

        # 3. Ảnh không đọc được / không phải phiếu -> bị từ chối
        ok3, kind3, reasons3 = backend_main._validate_zalo_slip_ocr({"readable": False, "summary": "Ảnh chụp xe trên đường"})
        self.assertFalse(ok3)
        self.assertIsNone(kind3)
        self.assertTrue(len(reasons3) >= 1)

        # 4. Sai phép cân (Tổng - Bì lệch quá 50 kg so với Net) -> bị từ chối
        bad_math = {
            **valid_weigh,
            "net_weight_kg": 30000.0,
            "net_weight_tons": 30.0,
        }
        ok4, _, reasons4 = backend_main._validate_zalo_slip_ocr(bad_math)
        self.assertFalse(ok4)
        self.assertTrue(any("không khớp" in r for r in reasons4))

    def test_verify_zalo_slip_completes_matching_order_and_blocks_plate_mismatch(self):
        tz_vn = timezone(timedelta(hours=7))
        msg_row = {
            "id": 1168,
            "group_id": "614a90dc56b3bfede6a2",
            "group_name": "TEST GỬI ẢNH",
            "direction": "incoming",
            "sender_id": "6718390707777662826",
            "sender_name": "Kieu Oanh",
            "msg_type": "image",
            "text_content": "",
            "attachments": [{"type": "image", "url": "https://cdn.zalo.me/slip_1168.jpg"}],
            "sent_at": datetime(2026, 12, 4, 17, 25, tzinfo=tz_vn),
            "received_at": datetime(2026, 12, 4, 17, 25, tzinfo=tz_vn),
            "slip_check_status": None,
        }
        order_row = {
            "id": 806,
            "order_code": "7201363135",
            "status": "assigned",
            "assigned_vehicle_plate": "50E-656.65",
            "customer_code": "Hữu Biên",
            "customer_group_id": "",
            "created_at": datetime(2026, 12, 4, 10, 35, tzinfo=tz_vn),
        }

        fake_dl = MagicMock()
        fake_dl.status_code = 200
        fake_dl.content = b"\xff\xd8\xff" + b"0" * 2048
        fake_dl.headers = {"Content-Type": "image/jpeg"}

        # Trường hợp A: Phiếu hợp lệ + khớp mã đơn & biển số -> tự động chuyển status = 'completed'
        ocr_ok = {
            "success": True,
            "readable": True,
            "summary": "Phiếu xuất kho 7201363135 - 34.06 tấn",
            "extracted": {
                "readable": True,
                "document_type": "PHIẾU XUẤT KHO",
                "slip_number": "0305629",
                "delivery_order_no": "7201363135",
                "plate_number": "50E-65665",
                "gross_weight_kg": 52050.0,
                "tare_weight_kg": 17990.0,
                "net_weight_kg": 34060.0,
                "net_weight_tons": 34.06,
                "receiver_signed": True,
            },
        }
        cur_read = MagicMock()
        cur_read.fetchone.return_value = msg_row
        conn_read = MagicMock()
        conn_read.cursor.return_value = cur_read

        cur_write = MagicMock()
        cur_write.fetchall.return_value = [order_row]
        conn_write = MagicMock()
        conn_write.cursor.return_value = cur_write

        with patch.object(backend_main, "get_db", side_effect=[conn_read, conn_write]), \
             patch.object(backend_main.requests, "get", return_value=fake_dl), \
             patch.object(backend_main, "run_order_slip_ocr", return_value=ocr_ok), \
             patch.object(backend_main, "_save_zalo_slip_image_to_uploads", return_value="/uploads/orders/order_806_zalo.jpg"), \
             patch.object(backend_main, "log_driver_activity"), \
             patch.object(backend_main, "_emit_event") as emit_mock:
            out = backend_main._verify_and_complete_order_from_zalo_message(1168, force=True)

        self.assertTrue(out["success"])
        self.assertEqual(out["slip_check_status"], "completed_order")
        self.assertEqual(out["order_id"], 806)
        self.assertEqual(out["order_code"], "7201363135")
        self.assertEqual(out["order_status"], "completed")
        write_sqls = [call.args[0] for call in cur_write.execute.call_args_list]
        self.assertTrue(any("UPDATE orders" in s and "status = 'completed'" in s for s in write_sqls))
        emit_mock.assert_called_once()
        self.assertEqual(emit_mock.call_args.args[0], "order_updated")

        # Trường hợp B: Khớp mã đơn nhưng lệch biển số xe -> KHÔNG chốt Hoàn thành
        ocr_wrong_plate = {
            **ocr_ok,
            "extracted": {**ocr_ok["extracted"], "plate_number": "51C-99999"},
        }
        cur_read_b = MagicMock()
        cur_read_b.fetchone.return_value = msg_row
        conn_read_b = MagicMock()
        conn_read_b.cursor.return_value = cur_read_b

        cur_write_b = MagicMock()
        cur_write_b.fetchall.return_value = [order_row]
        conn_write_b = MagicMock()
        conn_write_b.cursor.return_value = cur_write_b

        with patch.object(backend_main, "get_db", side_effect=[conn_read_b, conn_write_b]), \
             patch.object(backend_main.requests, "get", return_value=fake_dl), \
             patch.object(backend_main, "run_order_slip_ocr", return_value=ocr_wrong_plate), \
             patch.object(backend_main, "_emit_event") as emit_b:
            out_b = backend_main._verify_and_complete_order_from_zalo_message(1168, force=True)

        self.assertEqual(out_b["slip_check_status"], "unmatched")
        self.assertIn("không khớp biển số", out_b["summary"])
        write_sqls_b = [call.args[0] for call in cur_write_b.execute.call_args_list]
        self.assertFalse(any("UPDATE orders" in s for s in write_sqls_b))
        emit_b.assert_not_called()

    def test_webhook_image_message_dispatches_background_slip_verification(self):
        cur = MagicMock()
        conn = MagicMock()
        conn.cursor.return_value = cur
        payload = {
            "event_name": "user_send_group_image",
            "sender": {"id": "6718390707777662826"},
            "recipient": {"id": "614a90dc56b3bfede6a2"},
            "message": {
                "msg_id": "m_img_slip_1",
                "attachments": [{"type": "image", "payload": {"url": "https://cdn.zalo.me/s1.jpg"}}],
            },
            "timestamp": "1796380298504",
        }
        with patch.object(backend_main, "get_db", return_value=conn), \
             patch.object(backend_main, "_upsert_chat_group_member", return_value="Kieu Oanh"), \
             patch.object(backend_main, "_save_zalo_group_message", return_value=909), \
             patch.object(backend_main, "_dispatch_zalo_group_slip_verify_background") as bg_mock:
            res = backend_main.zalo_oa_webhook(payload)

        self.assertTrue(res["received"])
        self.assertTrue(res["slip_verify_dispatched"])
        bg_mock.assert_called_once_with(909)

    def test_save_zalo_group_message_blocks_history_sync_and_previous_days(self):
        tz_vn = timezone(timedelta(hours=7))
        now_vn = datetime.now(tz_vn)
        yesterday_vn = now_vn - timedelta(days=1)

        def _make_conn():
            cur = MagicMock()
            cur.fetchone.return_value = {"id": 888}
            conn = MagicMock()
            conn.cursor.return_value = cur
            return conn

        # 1. allow_auto_order=False (mặc định khi sync lịch sử) -> không gọi ingest dù là tin hôm nay
        with patch.object(backend_main, "get_db", side_effect=_make_conn), \
             patch.object(backend_main, "ingest_zalo_message_for_order_request") as ing_mock:
            backend_main._save_zalo_group_message(
                group_id="g1",
                zalo_msg_id="m_sync_1",
                event_name="group_history_sync",
                direction="incoming",
                text_content="Cho 2 xe xi măng 30 tấn",
                sent_at=now_vn,
            )
        ing_mock.assert_not_called()

        # 2. allow_auto_order=True nhưng tin ngày trước -> không gọi ingest
        with patch.object(backend_main, "get_db", side_effect=_make_conn), \
             patch.object(backend_main, "ingest_zalo_message_for_order_request") as ing_mock:
            backend_main._save_zalo_group_message(
                group_id="g1",
                zalo_msg_id="m_old_1",
                event_name="user_send_group_text",
                direction="incoming",
                text_content="Cho 2 xe xi măng 30 tấn",
                sent_at=yesterday_vn,
                allow_auto_order=True,
            )
        ing_mock.assert_not_called()

        # 3. allow_auto_order=True và tin đúng hôm nay -> gọi ingest với today_vn=now_vn.date()
        with patch.object(backend_main, "get_db", side_effect=_make_conn), \
             patch.object(backend_main, "ingest_zalo_message_for_order_request") as ing_mock:
            backend_main._save_zalo_group_message(
                group_id="g1",
                zalo_msg_id="m_today_1",
                event_name="user_send_group_text",
                direction="incoming",
                text_content="Cho 2 xe xi măng 30 tấn",
                sent_at=now_vn,
                allow_auto_order=True,
            )
        ing_mock.assert_called_once()
        self.assertTrue(ing_mock.call_args.kwargs["auto_create_orders"])
        self.assertEqual(ing_mock.call_args.kwargs["today_vn"], now_vn.date())


if __name__ == "__main__":
    unittest.main()
