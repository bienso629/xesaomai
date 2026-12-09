import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:app_tai_xe/screens/customers_screen.dart';
import 'package:app_tai_xe/screens/zalo_oa_config_screen.dart';
import 'package:app_tai_xe/services/app_state.dart';
import 'package:app_tai_xe/widgets/zalo_oa_group_chat_dialog.dart';

AppState _makeState({
  required String username,
  required List<String> roles,
}) {
  final state = AppState();
  state.currentUsername = username;
  state.currentFullName = 'Test $username';
  state.userRoles = roles;
  return state;
}

Map<String, dynamic> _mockStatusResponse({
  required bool enabled,
  bool connected = true,
  int groupCount = 4,
  int linkedCustomerCount = 12,
}) {
  return {
    'ok': true,
    'status': 200,
    'data': {
      'configured': true,
      'enabled': enabled,
      'connected': connected,
      'oa_id': '581594731516060183',
      'authorized_by': 'admin',
      'enabled_updated_by': 'admin',
      'enabled_updated_at': '2026-11-24T09:00:00+00:00',
      'group_count': groupCount,
      'linked_customer_count': linkedCustomerCount,
      'order_auto_push_enabled': false,
    },
    'message': '',
  };
}

void main() {
  group('ZaloOaConfigScreen role access & switch behavior', () {
    for (final role in const ['admin', 'manager', 'dispatcher']) {
      testWidgets('Cho phép vai trò $role truy cập và bật/tắt công tắc Zalo OA',
          (WidgetTester tester) async {
        bool serverEnabled = false;
        int refreshCount = 0;

        final state = _makeState(username: 'user_$role', roles: [role]);

        await tester.pumpWidget(
          ChangeNotifierProvider<AppState>.value(
            value: state,
            child: MaterialApp(
              home: Scaffold(
                body: ZaloOaConfigScreen(
                  fetchStatus: () async =>
                      _mockStatusResponse(enabled: serverEnabled),
                  updateConfig: ({required bool enabled}) async {
                    serverEnabled = enabled;
                    return _mockStatusResponse(enabled: serverEnabled);
                  },
                  refreshGroups: () async {
                    refreshCount++;
                    return {
                      'ok': true,
                      'status': 200,
                      'data': {
                        'success': true,
                        'oa_id': '581594731516060183',
                        'oa_name': 'Xi Măng Sao Mai',
                        'stats': {'groups': 5, 'linked_customers': 14},
                      },
                      'message': '',
                    };
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final switchFinder = find.byKey(const ValueKey('zalo_oa_connection_switch'));
        expect(switchFinder, findsOneWidget);
        expect(find.text('Đang tắt'), findsOneWidget);
        expect(find.text('Đã ngắt kết nối (đã lưu phiên OA)'), findsOneWidget);
        expect(find.text('Đang khóa (tắt kết nối Zalo OA)'), findsOneWidget);
        expect(find.text('Đã kết nối'), findsNothing);

        // Bật công tắc -> gọi PUT config(enabled: true) và đồng bộ nhóm
        await tester.tap(switchFinder);
        await tester.pumpAndSettle();

        expect(serverEnabled, isTrue);
        expect(refreshCount, 1);
        expect(find.text('Đang bật - Đã kết nối'), findsOneWidget);
        expect(find.text('5 nhóm'), findsOneWidget);

        // Tắt công tắc -> gọi PUT config(enabled: false) và khóa gửi tin nhắn nhóm
        await tester.tap(switchFinder);
        await tester.pumpAndSettle();

        expect(serverEnabled, isFalse);
        expect(find.text('Đang tắt'), findsOneWidget);
        expect(find.text('Đang khóa (tắt kết nối Zalo OA)'), findsOneWidget);
      });
    }

    for (final deniedRole in const ['driver', 'mechanic']) {
      testWidgets('Từ chối vai trò $deniedRole truy cập Cấu hình Zalo OA',
          (WidgetTester tester) async {
        final state = _makeState(
          username: 'user_$deniedRole',
          roles: [deniedRole],
        );

        await tester.pumpWidget(
          ChangeNotifierProvider<AppState>.value(
            value: state,
            child: MaterialApp(
              home: Scaffold(
                body: ZaloOaConfigScreen(
                  fetchStatus: () async => _mockStatusResponse(enabled: false),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('Từ Chối Quyền Truy Cập'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('zalo_oa_connection_switch')),
          findsNothing,
        );
      });
    }

    testWidgets('Màn hình Khách hàng không còn nút Nhóm Zalo OA trên thanh công cụ',
        (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: CustomersScreen(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.text('Thêm khách hàng'), findsOneWidget);
      expect(find.text('Import Excel'), findsOneWidget);
      expect(find.text('Nhóm Zalo OA'), findsNothing);
    });

    testWidgets(
      'Bấm Nhóm Zalo OA đã lưu mở dialog theo dõi chat, ưu tiên nhóm TEST GỬI ẢNH và chuyển nhóm mượt',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 820));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final state = _makeState(username: 'admin', roles: ['admin']);
        final requestedGroupIds = <String>[];

        Future<Map<String, dynamic>> mockFetchGroups() async => {
          'ok': true,
          'status': 200,
          'data': {
            'connected': true,
            'test_group_id': '614a90dc56b3bfede6a2',
            'total_messages': 3,
            'groups': [
              {
                'group_id': '614a90dc56b3bfede6a2',
                'name': 'TEST GỬI ẢNH',
                'member_count': 3,
                'customer_count': 1,
                'customers': [
                  {'id': 1, 'code': 'KH-TEST', 'name': 'Khách Test'},
                ],
                'is_test_group': true,
                'message_count': 2,
                'last_message_text': 'B4. Giao hàng xong',
                'last_message_sender': 'Zalo OA Sao Mai',
                'last_message_at_vn': '17:27 04/12/2026',
              },
              {
                'group_id': '80aaa968c90720597916',
                'name': 'ĐẠI LỘC PHÁT-SAO MAI',
                'member_count': 17,
                'customer_count': 2,
                'customers': [],
                'is_test_group': false,
                'message_count': 1,
                'last_message_text': 'Cho 2 xe tro bay',
                'last_message_sender': 'Tú Võ',
                'last_message_at_vn': '17:32 04/12/2026',
              },
            ],
          },
          'message': '',
        };

        Future<Map<String, dynamic>> mockFetchMessages(
          String groupId, {
          int limit = 50,
          int? beforeId,
          int? afterId,
          String? search,
        }) async {
          requestedGroupIds.add(groupId);
          if (groupId == '614a90dc56b3bfede6a2') {
            return {
              'ok': true,
              'status': 200,
              'data': {
                'group': {'group_id': groupId, 'name': 'TEST GỬI ẢNH'},
                'has_more': false,
                'total': 2,
                'messages': [
                  {
                    'id': 1,
                    'group_id': groupId,
                    'direction': 'incoming',
                    'sender_name': 'Kieu Oanh',
                    'msg_type': 'text',
                    'text_content': 'Test nhận tin nhắn trên nhóm TEST GỬI ẢNH',
                    'attachments': [],
                    'sent_at_vn': '17:26 04/12/2026',
                  },
                  {
                    'id': 2,
                    'group_id': groupId,
                    'direction': 'outgoing',
                    'sender_name': 'Zalo OA Sao Mai',
                    'msg_type': 'text',
                    'text_content': 'B4. Giao hàng xong - Mã lệnh 1333',
                    'attachments': [],
                    'sent_at_vn': '17:27 04/12/2026',
                  },
                ],
              },
              'message': '',
            };
          }
          return {
            'ok': true,
            'status': 200,
            'data': {
              'group': {'group_id': groupId, 'name': 'ĐẠI LỘC PHÁT-SAO MAI'},
              'has_more': false,
              'total': 1,
              'messages': [
                {
                  'id': 3,
                  'group_id': groupId,
                  'direction': 'incoming',
                  'sender_name': 'Tú Võ',
                  'msg_type': 'text',
                  'text_content': 'Cho 2 xe tro bay sáng mai nhé',
                  'attachments': [],
                  'sent_at_vn': '17:32 04/12/2026',
                },
              ],
            },
            'message': '',
          };
        }

        await tester.pumpWidget(
          ChangeNotifierProvider<AppState>.value(
            value: state,
            child: MaterialApp(
              // Giữ nguyên DialogTheme của main.dart (maxWidth: 480) để xác nhận
              // dialog chat nhóm vẫn mở rộng toàn màn hình với 2 cột trái/phải.
              theme: ThemeData(
                dialogTheme: const DialogThemeData(
                  constraints: BoxConstraints(minWidth: 320, maxWidth: 480),
                ),
              ),
              home: Scaffold(
                body: ZaloOaConfigScreen(
                  fetchStatus: () async => _mockStatusResponse(
                    enabled: true,
                    groupCount: 2,
                  ),
                  fetchChatGroups: mockFetchGroups,
                  fetchGroupMessages: mockFetchMessages,
                  chatAutoPollInterval: null,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        final savedGroupsBtn = find.byKey(
          const ValueKey('zalo_oa_saved_groups_button'),
        );
        expect(savedGroupsBtn, findsOneWidget);

        await tester.tap(savedGroupsBtn);
        await tester.pumpAndSettle();

        final dialogFinder = find.byKey(
          const ValueKey('zalo_oa_group_chat_dialog'),
        );
        expect(dialogFinder, findsOneWidget);

        // Kiểm tra dialog vượt qua ngưỡng 480px của theme và hiển thị đúng 2 cột trái/phải
        final dialogRect = tester.getRect(dialogFinder);
        expect(dialogRect.width, greaterThanOrEqualTo(1000));

        final groupsPaneRect = tester.getRect(
          find.byKey(const ValueKey('zalo_chat_groups_pane')),
        );
        final chatPaneRect = tester.getRect(
          find.byKey(const ValueKey('zalo_chat_detail_pane')),
        );
        expect(groupsPaneRect.right, lessThanOrEqualTo(chatPaneRect.left + 2));
        expect(chatPaneRect.width, greaterThan(groupsPaneRect.width));

        expect(find.text('Theo Dõi Tin Nhắn Nhóm Zalo OA'), findsOneWidget);
        expect(find.text('Nhóm test theo dõi'), findsOneWidget);
        expect(
          find.text('Test nhận tin nhắn trên nhóm TEST GỬI ẢNH'),
          findsOneWidget,
        );
        expect(find.text('B4. Giao hàng xong - Mã lệnh 1333'), findsOneWidget);
        expect(requestedGroupIds, ['614a90dc56b3bfede6a2']);

        // Chuyển sang nhóm khác trong danh sách bên trái
        await tester.tap(
          find.byKey(const ValueKey('zalo_group_item_80aaa968c90720597916')),
        );
        await tester.pumpAndSettle();

        expect(find.text('Cho 2 xe tro bay sáng mai nhé'), findsOneWidget);
        expect(requestedGroupIds, [
          '614a90dc56b3bfede6a2',
          '80aaa968c90720597916',
        ]);
      },
    );

    testWidgets(
      'Nút Đồng bộ tin cũ xử lý lỗi thiếu quyền -212 (HTTP 424) và đồng bộ thành công nạp tin cũ vào khung chat',
      (WidgetTester tester) async {
        await tester.binding.setSurfaceSize(const Size(1280, 820));
        addTearDown(() => tester.binding.setSurfaceSize(null));

        final state = _makeState(username: 'admin', roles: ['admin']);
        bool syncedOk = false;
        int syncCalls = 0;

        Future<Map<String, dynamic>> mockFetchGroups() async => {
          'ok': true,
          'status': 200,
          'data': {
            'connected': true,
            'test_group_id': '614a90dc56b3bfede6a2',
            'total_messages': syncedOk ? 2 : 1,
            'groups': [
              {
                'group_id': '614a90dc56b3bfede6a2',
                'name': 'TEST GỬI ẢNH',
                'member_count': 3,
                'customer_count': 0,
                'customers': [],
                'is_test_group': true,
                'message_count': syncedOk ? 2 : 1,
                'last_message_text': 'Tin hiện tại',
                'last_message_sender': 'Kieu Oanh',
                'last_message_at_vn': '17:48 04/12/2026',
              },
            ],
          },
          'message': '',
        };

        Future<Map<String, dynamic>> mockFetchMessages(
          String groupId, {
          int limit = 50,
          int? beforeId,
          int? afterId,
          String? search,
        }) async {
          final list = <Map<String, dynamic>>[
            if (syncedOk)
              {
                'id': 1,
                'group_id': groupId,
                'direction': 'incoming',
                'sender_name': 'Kieu Oanh',
                'msg_type': 'text',
                'text_content': 'Tin nhắn cũ vừa kéo từ Zalo OA',
                'attachments': [],
                'sent_at_vn': '09:05 03/12/2026',
              },
            {
              'id': 2,
              'group_id': groupId,
              'direction': 'incoming',
              'sender_name': 'Kieu Oanh',
              'msg_type': 'text',
              'text_content': 'Tin hiện tại',
              'attachments': [],
              'sent_at_vn': '17:48 04/12/2026',
            },
          ];
          return {
            'ok': true,
            'status': 200,
            'data': {
              'group': {'group_id': groupId, 'name': 'TEST GỬI ẢNH'},
              'has_more': false,
              'total': list.length,
              'messages': list,
            },
            'message': '',
          };
        }

        Future<Map<String, dynamic>> mockSyncHistory(
          String groupId, {
          int maxMessages = 200,
        }) async {
          syncCalls++;
          if (syncCalls == 1) {
            return {
              'ok': false,
              'status': 424,
              'data': null,
              'message':
                  'Zalo chưa cấp quyền API đọc lịch sử tin nhắn nhóm (/v3.0/oa/group/conversation - mã lỗi -212).',
            };
          }
          syncedOk = true;
          return {
            'ok': true,
            'status': 200,
            'data': {
              'success': true,
              'fetched': 1,
              'saved': 1,
              'total': 2,
              'message': 'Đã đồng bộ 1 tin nhắn lịch sử từ Zalo OA.',
            },
            'message': '',
          };
        }

        await tester.pumpWidget(
          ChangeNotifierProvider<AppState>.value(
            value: state,
            child: MaterialApp(
              theme: ThemeData(
                dialogTheme: const DialogThemeData(
                  constraints: BoxConstraints(minWidth: 320, maxWidth: 480),
                ),
              ),
              home: Scaffold(
                body: ZaloOaConfigScreen(
                  fetchStatus: () async =>
                      _mockStatusResponse(enabled: true, groupCount: 1),
                  fetchChatGroups: mockFetchGroups,
                  fetchGroupMessages: mockFetchMessages,
                  syncGroupMessages: mockSyncHistory,
                  chatAutoPollInterval: null,
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        await tester.tap(
          find.byKey(const ValueKey('zalo_oa_saved_groups_button')),
        );
        await tester.pumpAndSettle();

        final syncBtn = find.byKey(
          const ValueKey('zalo_chat_sync_history_button'),
        );
        expect(syncBtn, findsOneWidget);

        // Lần 1: Zalo báo thiếu quyền -212 (HTTP 424) -> hiển thị banner hướng dẫn rõ
        await tester.tap(syncBtn);
        await tester.pumpAndSettle();
        expect(
          find.byKey(const ValueKey('zalo_chat_sync_banner')),
          findsOneWidget,
        );
        expect(find.textContaining('-212'), findsOneWidget);

        // Lần 2: Zalo đã duyệt quyền -> đồng bộ thành công và hiện tin cũ trong khung chat
        await tester.tap(syncBtn);
        await tester.pumpAndSettle();
        expect(find.text('Tin nhắn cũ vừa kéo từ Zalo OA'), findsOneWidget);
        expect(
          find.text('Đã đồng bộ 1 tin nhắn lịch sử từ Zalo OA.'),
          findsOneWidget,
        );
      },
    );

    testWidgets(
      'ZaloOaGroupChatDialog cho phép kiểm tra phiếu ảnh trên nhóm và hiển thị trạng thái Hoàn thành đơn',
      (tester) async {
        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        bool verified = false;
        Future<Map<String, dynamic>> mockGroups() async => {
          'ok': true,
          'status': 200,
          'data': {
            'total_messages': 1,
            'groups': [
              {
                'group_id': '614a90dc56b3bfede6a2',
                'name': 'TEST GỬI ẢNH',
                'member_count': 3,
                'is_test_group': true,
                'message_count': 1,
                'last_message_text': '[Hình ảnh]',
                'last_message_sender': 'Kieu Oanh',
                'last_message_at_vn': '17:25 04/12/2026',
                'customers': [],
              },
            ],
          },
        };

        Future<Map<String, dynamic>> mockMessages(
          String gid, {
          int limit = 50,
          int? beforeId,
          int? afterId,
          String? search,
        }) async => {
          'ok': true,
          'status': 200,
          'data': {
            'total': 1,
            'has_more': false,
            'messages': [
              {
                'id': 1168,
                'group_id': gid,
                'direction': 'incoming',
                'sender_name': 'Kieu Oanh',
                'msg_type': 'image',
                'text_content': '',
                'attachments': [
                  {'type': 'image', 'url': '', 'thumbnail': ''},
                ],
                'sent_at_vn': '17:25 04/12/2026',
                'slip_check_status': verified ? 'completed_order' : null,
                'slip_check_order_id': verified ? 806 : null,
                'slip_check_order_code': verified ? '7201363135' : null,
                'slip_check_summary': verified
                    ? 'Đã xác thực PHIẾU XUẤT KHO hợp lệ -> Chuyển đơn 7201363135 sang Hoàn thành.'
                    : null,
              },
            ],
          },
        };

        // Gắn URL ảnh giả hợp lệ để nút kiểm tra hiển thị (dùng link không tải khi test bị chặn HTTP)
        Future<Map<String, dynamic>> mockMessagesWithUrl(
          String gid, {
          int limit = 50,
          int? beforeId,
          int? afterId,
          String? search,
        }) async {
          final base = await mockMessages(
            gid,
            limit: limit,
            beforeId: beforeId,
            afterId: afterId,
            search: search,
          );
          final msgs = (base['data'] as Map)['messages'] as List;
          ((msgs.first as Map)['attachments'] as List).first['url'] =
              'https://example.test/slip.jpg';
          return base;
        }

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: ZaloOaGroupChatDialog(
                fetchChatGroups: mockGroups,
                fetchGroupMessages: mockMessagesWithUrl,
                verifyMessageSlip: (gid, mid, {force = true}) async {
                  verified = true;
                  return {
                    'ok': true,
                    'status': 200,
                    'data': {
                      'success': true,
                      'slip_check_status': 'completed_order',
                      'order_id': 806,
                      'order_code': '7201363135',
                      'summary':
                          'Đã xác thực PHIẾU XUẤT KHO hợp lệ -> Chuyển đơn 7201363135 sang Hoàn thành.',
                    },
                  };
                },
                autoPollInterval: null,
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('zalo_chat_verify_slips_button')),
          findsOneWidget,
        );
        final verifyBtn = find.byKey(const ValueKey('zalo_verify_msg_btn_1168'));
        expect(verifyBtn, findsOneWidget);

        await tester.tap(verifyBtn);
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('zalo_slip_status_1168')),
          findsOneWidget,
        );
        expect(
          find.textContaining('Đã chuyển đơn 7201363135 sang Hoàn thành'),
          findsOneWidget,
        );
      },
    );
  });
}
