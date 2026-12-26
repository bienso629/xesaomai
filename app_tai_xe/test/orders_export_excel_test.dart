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
      'Nút Xuất Excel mở dialog chọn thời gian bắt đầu/kết thúc và gọi xuất báo cáo đúng khoảng ngày',
      (WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(1440, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    DateTime? capturedStart;
    DateTime? capturedEnd;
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
        'created_at': '2026-12-16T02:00:00Z',
      },
    ];
    DispatchSupervisorScreen.debugExportOrdersExcelHandler =
        (startDate, endDate) async {
      capturedStart = startDate;
      capturedEnd = endDate;
      return '/tmp/Bao_Cao_Giao_Hang_test.xlsx';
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

    // Bấm nút Xuất Excel -> phải mở dialog chọn Từ ngày / Đến ngày
    await tester.tap(exportBtn);
    await tester.pumpAndSettle();

    expect(find.text('Xuất báo cáo giao hàng Excel'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('export_excel_start_date_button')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('export_excel_end_date_button')),
      findsOneWidget,
    );
    expect(find.text('Từ ngày'), findsOneWidget);
    expect(find.text('Đến ngày'), findsOneWidget);

    // Bấm Xuất Excel trong dialog -> truyền đúng khoảng mặc định (ngày 1 tháng hiện tại -> hôm nay)
    await tester.tap(find.byKey(const ValueKey('export_excel_confirm_button')));
    await tester.pumpAndSettle();

    final now = DateTime.now();
    final expectedStart = DateTime(now.year, now.month, 1);
    final expectedEnd = DateTime(now.year, now.month, now.day);
    expect(capturedStart, expectedStart);
    expect(capturedEnd, expectedEnd);
    expect(find.textContaining('Đã xuất báo cáo giao hàng'), findsOneWidget);
  });
}
