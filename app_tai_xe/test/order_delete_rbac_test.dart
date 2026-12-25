import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:app_tai_xe/screens/dispatch_supervisor_screen.dart';
import 'package:app_tai_xe/services/app_state.dart';

AppState _makeState({required String username, required List<String> roles}) {
  final state = AppState();
  state.currentUsername = username;
  state.currentFullName = 'Test $username';
  state.userRoles = roles;
  return state;
}

List<Map<String, dynamic>> _sampleOrders() => [
      {
        'id': 501,
        'order_code': 'ZLO-TEST-501',
        'customer_code': 'KH TEST',
        'product_name': 'Xi măng rời',
        'cargo_weight_tons': 30.0,
        'pickup_address': 'In_Thị Vải',
        'delivery_address': 'Công trình A',
        'assigned_vehicle_plate': '50H-449.66',
        'driver_name': 'Kim Vết',
        'transport_type': 'INTERNAL',
        'status': 'waiting',
        'created_at': '2026-12-24T02:00:00Z',
      },
    ];

void main() {
  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    SharedPreferences.setMockInitialValues({});
    DispatchSupervisorScreen.debugOrdersDataSource = _sampleOrders();
  });

  tearDown(() {
    DispatchSupervisorScreen.debugOrdersDataSource = null;
    DispatchSupervisorScreen.debugDeleteOrderHandler = null;
  });

  test('canDeleteOrders chỉ cho phép admin và manager', () {
    expect(
      DispatchSupervisorScreen.canDeleteOrders(
        _makeState(username: 'admin', roles: []),
      ),
      isTrue,
    );
    expect(
      DispatchSupervisorScreen.canDeleteOrders(
        _makeState(username: 'u1', roles: ['admin']),
      ),
      isTrue,
    );
    expect(
      DispatchSupervisorScreen.canDeleteOrders(
        _makeState(username: 'ql1', roles: ['manager']),
      ),
      isTrue,
    );
    expect(
      DispatchSupervisorScreen.canDeleteOrders(
        _makeState(username: 'ql2', roles: ['MANAGER']),
      ),
      isTrue,
    );
    expect(
      DispatchSupervisorScreen.canDeleteOrders(
        _makeState(username: 'dp1', roles: ['dispatcher']),
      ),
      isFalse,
    );
    expect(
      DispatchSupervisorScreen.canDeleteOrders(
        _makeState(username: 'tx1', roles: ['driver']),
      ),
      isFalse,
    );
  });

  testWidgets('Điều phối viên thấy nút Sửa nhưng KHÔNG thấy nút Xóa đơn hàng', (
    WidgetTester tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1440, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: _makeState(username: 'dieuphoi_tan', roles: ['dispatcher']),
        child: const MaterialApp(
          home: Scaffold(body: DispatchSupervisorScreen(activeTab: 1)),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Sửa'), findsOneWidget);
    expect(find.byKey(const ValueKey('order_delete_button_501')), findsNothing);
    expect(find.text('Xóa'), findsNothing);
  });

  testWidgets(
    'Quản lý và Admin thấy nút Xóa, bắt buộc xác nhận trước khi gọi xóa',
    (WidgetTester tester) async {
      await tester.binding.setSurfaceSize(const Size(1440, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final deletedIds = <int>[];
      DispatchSupervisorScreen.debugDeleteOrderHandler = (orderId) async {
        deletedIds.add(orderId);
        return {'success': true, 'message': 'ok'};
      };

      await tester.pumpWidget(
        ChangeNotifierProvider<AppState>.value(
          value: _makeState(username: 'ql_lam', roles: ['manager']),
          child: const MaterialApp(
            home: Scaffold(body: DispatchSupervisorScreen(activeTab: 1)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final deleteBtn = find.byKey(const ValueKey('order_delete_button_501'));
      expect(deleteBtn, findsOneWidget);

      // Bấm Xóa -> mở dialog xác nhận, chưa được gọi API xóa
      await tester.tap(deleteBtn);
      await tester.pumpAndSettle();
      expect(find.text('Xác nhận xóa đơn hàng'), findsOneWidget);
      expect(find.textContaining('ZLO-TEST-501'), findsWidgets);
      expect(deletedIds, isEmpty);

      // Bấm Hủy -> đóng dialog, không xóa
      await tester.tap(find.text('Hủy'));
      await tester.pumpAndSettle();
      expect(find.text('Xác nhận xóa đơn hàng'), findsNothing);
      expect(deletedIds, isEmpty);

      // Bấm lại Xóa -> bấm Xóa đơn hàng trong dialog -> mới gọi xóa
      await tester.tap(deleteBtn);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Xóa đơn hàng'));
      await tester.pumpAndSettle();
      expect(deletedIds, [501]);
    },
  );
}
