import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:app_tai_xe/screens/customers_screen.dart';
import 'package:app_tai_xe/screens/zalo_oa_config_screen.dart';
import 'package:app_tai_xe/services/app_state.dart';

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
  });
}
