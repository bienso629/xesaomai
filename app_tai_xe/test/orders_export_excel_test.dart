import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

import 'package:app_tai_xe/screens/dispatch_supervisor_screen.dart';
import 'package:app_tai_xe/services/app_state.dart';

AppState _makeManagerState({required String role}) {
  final state = AppState();
  state.currentUsername = 'test_$role';
  state.currentFullName = 'Test $role';
  state.userRoles = [role];
  return state;
}

void main() {
  testWidgets(
      'Nút Xuất Excel hiển thị trên màn hình Đơn hàng vận tải và truyền đúng danh sách đơn đang lọc',
      (WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(1440, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    List<int>? capturedOrderIds;
    DispatchSupervisorScreen.debugOrdersDataSource = [
      {
        'id': 462,
        'order_code': '7201358269',
        'customer_code': 'Sonadezi An Bình(Bà Rịa/I.EF',
        'product_name': 'Xi măng rời',
        'cargo_weight_tons': 30.0,
        'pickup_address': 'In_Thị Vải - Tân Thành, Bà Rịa',
        'delivery_address': 'Nghĩa Thành',
        'assigned_vehicle_plate': '60H-104.09',
        'driver_name': 'Nguyễn Văn Thảo',
        'transport_type': 'CUSTOMER_SELF',
        'status': 'assigned',
        'created_at': '2026-11-25T02:00:00Z',
      },
      {
        'id': 459,
        'order_code': '7201358190',
        'customer_code': 'Fecon Raito(NM Hòa Phát LA/I.EF',
        'product_name': 'Xi măng rời',
        'cargo_weight_tons': 28.5,
        'pickup_address': 'In_H.Phước - Hiệp Phước',
        'delivery_address': 'Fecon Hòa Phát',
        'assigned_vehicle_plate': '50H-900.41',
        'driver_name': 'Lê Văn Tùng',
        'transport_type': 'RENTAL',
        'status': 'assigned',
        'created_at': '2026-11-25T01:00:00Z',
      },
    ];
    DispatchSupervisorScreen.debugExportOrdersExcelHandler = (ids) async {
      capturedOrderIds = ids;
      return '/tmp/Don_Hang_Van_Tai_test.xlsx';
    };
    addTearDown(() {
      DispatchSupervisorScreen.debugOrdersDataSource = null;
      DispatchSupervisorScreen.debugExportOrdersExcelHandler = null;
    });

    await tester.pumpWidget(
      ChangeNotifierProvider<AppState>.value(
        value: _makeManagerState(role: 'admin'),
        child: const MaterialApp(
          home: Scaffold(
            body: DispatchSupervisorScreen(activeTab: 1),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final exportBtn = find.byKey(const ValueKey('orders_export_excel_button'));
    expect(exportBtn, findsOneWidget);
    expect(find.text('Xuất Excel'), findsOneWidget);

    // Xuất toàn bộ 2 đơn đang hiển thị
    await tester.tap(exportBtn);
    await tester.pumpAndSettle();
    expect(capturedOrderIds, [462, 459]);
    expect(find.textContaining('Đã xuất 2 đơn hàng'), findsOneWidget);

    // Lọc theo khách hàng "Sonadezi" -> chỉ còn 1 đơn -> Xuất Excel truyền đúng [462]
    final searchField = find.byType(TextField).first;
    await tester.enterText(searchField, 'Sonadezi');
    await tester.pumpAndSettle();

    await tester.tap(exportBtn);
    await tester.pumpAndSettle();
    expect(capturedOrderIds, [462]);
    expect(find.textContaining('Đã xuất 1 đơn hàng'), findsOneWidget);
  });
}
